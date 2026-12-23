import CArchive
import Foundation

enum ArchiveError: LocalizedError {
    case unreadable(String)
    case passwordNeeded(wrong: Bool)
    case encryptionUnsupported
    case changedOnDisk
    case cannotWrite(String, errno: Int32)

    var errorDescription: String? {
        switch self {
        case .unreadable(let why): return "The archive couldn’t be read. \(why)"
        case .passwordNeeded(let wrong): return wrong ? "The password is incorrect." : "This archive needs a password."
        case .encryptionUnsupported: return "This archive is encrypted. Peel can only unlock encrypted ZIP archives."
        case .changedOnDisk: return "The archive has changed since it was opened. Close it and open it again."
        case .cannotWrite(let name, let code): return "“\(name)” couldn’t be written. \(String(cString: strerror(code)))."
        }
    }
}

/// One file or folder in the archive.
final class Node {
    enum Kind { case file, folder, symlink(String) }

    let name: String
    private(set) weak var parent: Node?
    fileprivate(set) var children: [String: Node] = [:]
    fileprivate(set) var kind = Kind.folder
    /// Position in the archive, or nil for a folder that's only implied by its contents' paths.
    fileprivate(set) var index: Int?
    fileprivate(set) var size: Int64?
    fileprivate(set) var modified: Date?
    fileprivate(set) var isEncrypted = false
    fileprivate var permissions: mode_t = 0
    /// Checked before extracting, so a file changed on disk can't yield the wrong entry.
    fileprivate var pathHash = 0
    /// Only set for RAR 5, where libarchive doesn't check it.
    fileprivate var checksum: UInt32?
    /// Tar stores repeated hard links as empty entries that point at the first copy.
    fileprivate var hardLinkTarget: Node?

    init(name: String, parent: Node?) {
        self.name = name
        self.parent = parent
    }

    var isFolder: Bool { if case .folder = kind { return true } else { return false } }
    var isFile: Bool { if case .file = kind { return true } else { return false } }

    fileprivate func child(_ name: String) -> Node {
        if let existing = children[name] { return existing }
        let new = Node(name: name, parent: self)
        children[name] = new
        return new
    }

    /// A name that also has contents is a folder, whatever its own entry says. Folder sizes are the sum of their contents.
    fileprivate func finish() {
        for child in children.values { child.finish() }
        if !children.isEmpty { kind = .folder }
        if isFolder {
            hardLinkTarget = nil
            size = children.values.reduce(0) { $0 + ($1.size ?? 0) }
        } else if let target = hardLinkTarget {
            size = target.size
        }
    }
}

/// Reads an archive using the libarchive that ships with macOS.
/// Methods block, so call them off the main thread. Each opens its own handle, so they can overlap.
final class Archive {
    let url: URL
    let root = Node(name: "", parent: nil)
    private(set) var fileCount = 0
    /// Whether one file can be read without reading everything before it.
    let canSkip: Bool
    /// Set when the archive is damaged partway: what's listed is what came before the damage.
    private(set) var damage: String?
    /// Asks the user for a password. `wrong` is true after a failed attempt. nil means they cancelled.
    var askPassword: (_ wrong: Bool) -> String? = { _ in nil }

    /// Whether a password that worked is already known.
    var isUnlocked: Bool { passwordLock.withLock { password != nil } }
    private let passwordLock = NSLock()
    private var password: String?

    init(url: URL, progress: Progress = Progress()) throws {
        self.url = url
        setlocale(LC_CTYPE, "UTF-8") // or libarchive can't return non-ASCII names
        let volumes = Self.volumes(for: url)
        let bytes = volumes.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        progress.totalUnitCount = max(bytes, 1)

        struct Raw { var path, link, hardLink: Data?; var node: (Node) -> Void }
        var entries: [Raw] = []
        let single = Self.singleFileName(url)
        let reader = try Reader(volumes: volumes, password: nil, singleFile: single != nil)
        let rar5 = readRar5Headers(volumes)
        do {
            while let entry = try reader.next() {
                if progress.isCancelled { throw CancellationError() }
                if entries.count % 256 == 0 { progress.completedUnitCount = min(reader.bytesRead, bytes) }
                let index = entries.count
                let type = archive_entry_filetype(entry) & S_IFMT
                let size = archive_entry_size_is_set(entry) != 0 ? archive_entry_size(entry) : nil
                let seconds = archive_entry_mtime_is_set(entry) != 0 ? archive_entry_mtime(entry) : 0
                let permissions = archive_entry_perm(entry)
                let encrypted = archive_entry_is_encrypted(entry) == 1 || rar5[index]?.encrypted == true
                let hash = Self.pathHash(entry)
                func data(_ string: UnsafePointer<CChar>?) -> Data? { string.map { Data(bytes: $0, count: strlen($0)) } }
                let isLink = type == S_IFLNK
                entries.append(Raw(
                    path: single.map { Data($0.utf8) } ?? data(archive_entry_pathname(entry) ?? archive_entry_pathname_utf8(entry)),
                    link: isLink ? data(archive_entry_symlink(entry)) : nil,
                    hardLink: data(archive_entry_hardlink(entry))
                ) { node in
                    node.index = index
                    node.kind = type == S_IFDIR ? .folder : .file
                    node.size = size
                    node.modified = seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil
                    node.permissions = permissions & 0o777
                    node.isEncrypted = encrypted
                    node.pathHash = hash
                    node.checksum = rar5[index]?.checksum
                })
            }
        } catch ArchiveError.unreadable(let why) where !entries.isEmpty {
            damage = why
        }
        canSkip = reader.isZip

        let decode = Self.decoder(for: entries.flatMap { [$0.path, $0.link, $0.hardLink].compactMap { $0 } })
        var hardLinks: [(Node, String)] = []
        for raw in entries {
            guard let path = raw.path.map(decode), let node = node(at: path, create: true) else { continue }
            raw.node(node)
            node.hardLinkTarget = nil
            if let link = raw.link { node.kind = .symlink(decode(link)) }
            if let target = raw.hardLink, (node.size ?? 0) == 0 { hardLinks.append((node, decode(target))) }
        }
        for (node, path) in hardLinks {
            guard let target = self.node(at: path, create: false), target !== node, target.hardLinkTarget == nil else { continue }
            node.hardLinkTarget = target
        }
        root.finish()
        func count(_ node: Node) { for c in node.children.values { if c.isFolder { count(c) } else { fileCount += 1 } } }
        count(root)
    }

    /// Finds a path in the tree. Dropping "..", "." and empty parts is what keeps extraction inside its destination.
    private func node(at path: String, create: Bool) -> Node? {
        let parts = path.split(separator: "/").map(String.init).filter { $0 != "." && $0 != ".." }
        // Paths this deep can't exist on disk, and would overflow the stack when walked. __MACOSX is Finder's metadata.
        guard !parts.isEmpty, parts.count <= 512, parts[0] != "__MACOSX" else { return nil }
        var node = root
        for part in parts {
            guard let next = create ? node.child(part) : node.children[part] else { return nil }
            node = next
        }
        return node
    }

    /// Older ZIP files don't say what encoding their names use, so names that aren't UTF-8 are guessed together.
    private static func decoder(for names: [Data]) -> (Data) -> String {
        let legacy = names.filter { String(data: $0, encoding: .utf8) == nil }
        var encoding = String.Encoding.isoLatin1.rawValue
        if !legacy.isEmpty {
            let detected = NSString.stringEncoding(
                for: Data(legacy.prefix(500).joined(separator: [10])),
                encodingOptions: [.allowLossyKey: false], convertedString: nil, usedLossyConversion: nil)
            if detected != 0 { encoding = detected }
        }
        return { data in
            String(data: data, encoding: .utf8) ?? String(data: data, encoding: .init(rawValue: encoding))
                ?? String(decoding: data, as: UTF8.self)
        }
    }

    private static func pathHash(_ entry: OpaquePointer) -> Int {
        guard let path = archive_entry_pathname(entry) ?? archive_entry_pathname_utf8(entry) else { return 0 }
        var hasher = Hasher()
        hasher.combine(bytes: UnsafeRawBufferPointer(start: path, count: strlen(path)))
        return hasher.finalize()
    }

    /// Every file of a split archive, in order, whichever one was opened: x.part1.rar, x.zip.001, or x.rar + x.r00.
    static func volumes(for url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent(), name = url.lastPathComponent
        func run(from first: Int, _ make: (Int) -> String) -> [URL] {
            var found: [URL] = []
            while case let next = folder.appendingPathComponent(make(first + found.count)),
                  FileManager.default.fileExists(atPath: next.path) { found.append(next) }
            return found
        }
        func pad(_ n: Int, _ width: Int) -> String { String(format: "%0\(width)d", n) }

        if let match = name.firstMatch(of: #/^(.*\.part)(\d+)(\.rar)$/#.ignoresCase()) {
            let all = run(from: 1) { "\(match.1)\(pad($0, match.2.count))\(match.3)" }
            if all.contains(where: { $0.lastPathComponent == name }) { return all }
        } else if let match = name.firstMatch(of: #/^(.*\.)(\d{3,})$/#) {
            let all = run(from: 1) { "\(match.1)\(pad($0, match.2.count))" }
            if all.contains(where: { $0.lastPathComponent == name }) { return all }
        } else if let match = name.firstMatch(of: #/^(.*\.)(rar|r\d\d)$/#.ignoresCase()) {
            let first = folder.appendingPathComponent("\(match.1)rar")
            if FileManager.default.fileExists(atPath: first.path) { return [first] + run(from: 0) { "\(match.1)r\(pad($0, 2))" } }
        }
        return [url]
    }

    /// The archive's name without its extensions: "x" for x.zip, x.tar.gz, x.part1.rar and x.zip.001.
    static func baseName(of url: URL) -> String {
        let name = url.lastPathComponent
        let base = name.replacing(#/(\.part\d+\.rar|(\.tar)?\.[^.]+|\.[^.]+\.\d{3,})$/#.ignoresCase(), with: "")
        return base.isEmpty ? name : base
    }

    /// For one compressed file rather than an archive, such as notes.txt.gz, the name of the file inside.
    private static func singleFileName(_ url: URL) -> String? {
        let name = url.deletingPathExtension().lastPathComponent
        guard ["gz", "bz2", "xz", "lzma", "z"].contains(url.pathExtension.lowercased()), !name.lowercased().hasSuffix(".tar") else { return nil }
        return name
    }

    // MARK: - Extracting

    /// Extracts `nodes` in one pass and moves each to where `destination` says. Nothing is moved unless everything extracted.
    /// Work happens in a temporary folder on the volume that holds `near`, so the moves are instant.
    func extract(_ nodes: [Node], near: URL, progress: Progress, destination: (Node) -> URL) throws -> [URL] {
        let staging = try Staging(near: near)
        let extracted = try extract(nodes, into: staging, progress: progress)
        return try zip(nodes, extracted).map { node, from in
            try moveWithoutReplacing(from, to: destination(node))
        }
    }

    /// Extracts `nodes` in one pass into `staging`. Returns where each one is, in the same order.
    func extract(_ nodes: [Node], into staging: Staging, progress: Progress) throws -> [URL] {
        var attempt = passwordLock.withLock { password }
        while true {
            let folder = staging.url.appendingPathComponent(UUID().uuidString)
            do {
                let result = try extractOnce(nodes, into: folder, password: attempt, progress: progress)
                passwordLock.withLock { password = attempt }
                return result
            } catch ArchiveError.passwordNeeded(let wrong) {
                try? FileManager.default.removeItem(at: folder)
                guard let answer = askPassword(wrong), !answer.isEmpty else { throw CancellationError() }
                attempt = answer
            }
        }
    }

    private func extractOnce(_ nodes: [Node], into folder: URL, password: String?, progress: Progress) throws -> [URL] {
        var files: [Int: [(Node, URL)]] = [:]
        var links: [(String, URL)] = []
        var folders: [(Node, URL)] = []
        var total: Int64 = 0
        func plan(_ node: Node, at url: URL) throws {
            switch node.kind {
            case .folder:
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                folders.append((node, url))
                for child in node.children.values { try plan(child, at: url.appendingPathComponent(child.name)) }
            case .symlink(let target):
                links.append((target, url))
            case .file:
                let source = node.hardLinkTarget ?? node
                guard let index = source.index else { return }
                if files[index] == nil { total += source.size ?? 0 }
                files[index, default: []].append((source, url))
            }
        }
        let results = try nodes.enumerated().map { i, node in
            // A folder each, since two selected items can share a name.
            let parent = folder.appendingPathComponent(String(i))
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let url = parent.appendingPathComponent(node.name)
            try plan(node, at: url)
            return url
        }
        progress.completedUnitCount = 0
        progress.totalUnitCount = total > 0 ? total : -1

        let quarantine = Quarantine(of: url)
        if let last = files.keys.max() {
            let reader = try Reader(volumes: Self.volumes(for: url), password: password, singleFile: Self.singleFileName(url) != nil)
            var index = 0
            while index <= last {
                if progress.isCancelled { throw CancellationError() }
                guard let entry = try reader.next() else { throw ArchiveError.changedOnDisk }
                if let wanted = files[index] {
                    guard Self.pathHash(entry) == wanted[0].0.pathHash else { throw ArchiveError.changedOnDisk }
                    if wanted[0].0.isEncrypted, !reader.isZip { throw ArchiveError.encryptionUnsupported }
                    let first = try write(reader, node: wanted[0].0, to: wanted[0].1, quarantine: quarantine, progress: progress)
                    for (_, copy) in wanted.dropFirst() { try FileManager.default.copyItem(at: first, to: copy) }
                }
                index += 1
            }
        }
        // Links go in last, so no file can be written through one to somewhere outside the folder.
        for (target, url) in links where symlink(target, url.path) != 0 {
            throw ArchiveError.cannotWrite(url.lastPathComponent, errno: errno)
        }
        for (node, url) in folders.reversed() {
            quarantine.apply(to: url)
            if node.permissions != 0 { chmod(url.path, node.permissions | 0o700) }
            if let date = node.modified { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path) }
        }
        return results
    }

    private func write(_ reader: Reader, node: Node, to original: URL, quarantine: Quarantine, progress: Progress) throws -> URL {
        var url = original
        var fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        // Two names that differ only by case are one file on most Macs. Keep both.
        var n = 2
        while fd < 0 && errno == EEXIST {
            url = numbered(original, n)
            n += 1
            fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else { throw ArchiveError.cannotWrite(url.lastPathComponent, errno: errno) }
        defer { close(fd) }
        var written: Int64 = 0
        var checksum: UInt = 0
        try reader.readData { buffer in
            if progress.isCancelled { throw CancellationError() }
            var rest = buffer
            while !rest.isEmpty {
                let n = Darwin.write(fd, rest.baseAddress, rest.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ArchiveError.cannotWrite(url.lastPathComponent, errno: errno) }
                rest = UnsafeRawBufferPointer(rebasing: rest[n...])
            }
            written += Int64(buffer.count)
            if node.checksum != nil { checksum = crc32(checksum, buffer.baseAddress, UInt32(buffer.count)) }
            progress.completedUnitCount += Int64(buffer.count)
        }
        if let size = node.size, size != written { throw ArchiveError.unreadable("“\(node.name)” should be \(size) bytes but has \(written).") }
        if let expected = node.checksum, expected != UInt32(checksum) { throw ArchiveError.unreadable("“\(node.name)” is damaged.") }
        quarantine.apply(to: url)
        fchmod(fd, node.permissions == 0 ? 0o644 : node.permissions | 0o600)
        if let date = node.modified {
            let time = timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0)
            _ = futimes(fd, [time, time])
        }
        return url
    }
}

/// A temporary folder that's deleted when nothing uses it any more.
final class Staging {
    let url: URL
    init(near: URL) throws {
        url = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: near, create: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// The "downloaded from the internet" mark. Extracted files must inherit it, or Gatekeeper won't check them.
private struct Quarantine {
    private static let name = "com.apple.quarantine"
    private var value: [UInt8]?

    init(of url: URL) {
        let size = getxattr(url.path, Self.name, nil, 0, 0, 0)
        guard size > 0 else { return }
        var bytes = [UInt8](repeating: 0, count: size)
        if getxattr(url.path, Self.name, &bytes, size, 0, 0) == size { value = bytes }
    }

    func apply(to url: URL) {
        if let value { setxattr(url.path, Self.name, value, value.count, 0, XATTR_NOFOLLOW) }
    }
}

/// "file.txt" → "file 2.txt"
private func numbered(_ url: URL, _ n: Int) -> URL {
    let ext = url.pathExtension, base = url.deletingPathExtension().lastPathComponent
    return url.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
}

func moveWithoutReplacing(_ from: URL, to: URL) throws -> URL {
    var target = to
    for n in 2... {
        do {
            try FileManager.default.moveItem(at: from, to: target)
            return target
        } catch CocoaError.fileWriteFileExists {
            target = numbered(to, n)
        }
    }
    fatalError("unreachable")
}

/// A thin wrapper over one libarchive read handle.
private final class Reader {
    private let handle: OpaquePointer
    private let hasPassword: Bool

    init(volumes: [URL], password: String?, singleFile: Bool) throws {
        handle = archive_read_new()
        hasPassword = password != nil
        // Named one by one because "all" adds mtree, which can pull in local files the archive names, and filters that run other programs.
        for support in [archive_read_support_filter_gzip, archive_read_support_filter_bzip2, archive_read_support_filter_compress,
                        archive_read_support_filter_lzip, archive_read_support_filter_lzma, archive_read_support_filter_xz,
                        archive_read_support_format_zip, archive_read_support_format_rar, archive_read_support_format_rar5,
                        archive_read_support_format_7zip, archive_read_support_format_tar, archive_read_support_format_cpio,
                        archive_read_support_format_iso9660, archive_read_support_format_cab, archive_read_support_format_lha,
                        archive_read_support_format_xar, archive_read_support_format_ar] {
            _ = support(handle)
        }
        if singleFile { archive_read_support_format_raw(handle) }
        if let password { archive_read_add_passphrase(handle, password) }
        var paths: [UnsafePointer<CChar>?] = volumes.map { UnsafePointer(strdup($0.path)) } + [nil]
        defer { paths.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
        try check(archive_read_open_filenames(handle, &paths, 128 * 1024))
    }

    deinit { archive_read_free(handle) }

    var isZip: Bool { archive_format_name(handle).map { String(cString: $0).hasPrefix("ZIP") } ?? false }
    var bytesRead: Int64 { archive_filter_bytes(handle, -1) }

    /// The next entry, or nil at the end. The entry is only valid until the next call.
    func next() throws -> OpaquePointer? {
        var entry: OpaquePointer?
        while true {
            let status = archive_read_next_header(handle, &entry)
            if status == ARCHIVE_EOF { return nil }
            if status == ARCHIVE_RETRY { continue }
            if status != ARCHIVE_WARN { try check(status) }
            return entry
        }
    }

    func readData(_ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let n = archive_read_data(handle, buffer.baseAddress, buffer.count)
            if n == 0 { return }
            if n == Int(ARCHIVE_RETRY) { continue }
            // Includes warnings: that's how a failed checksum is reported.
            if n < 0 { try check(Int32(n)) }
            try body(UnsafeRawBufferPointer(rebasing: buffer[..<n]))
        }
    }

    private func check(_ status: Int32) throws {
        guard status != ARCHIVE_OK else { return }
        let message = archive_error_string(handle).map { String(cString: $0) } ?? "Unknown error"
        if message.localizedCaseInsensitiveContains("passphrase") { throw ArchiveError.passwordNeeded(wrong: hasPassword) }
        if message.localizedCaseInsensitiveContains("crypt") { throw ArchiveError.encryptionUnsupported }
        throw ArchiveError.unreadable(message)
    }
}

/// What libarchive leaves out about each file in a RAR 5 archive, by position; empty for other formats.
/// It returns encrypted files' scrambled bytes, and damaged files, as if nothing were wrong. Apple's bsdtar does the same.
/// Header layout: https://www.rarlab.com/technote.htm
private func readRar5Headers(_ volumes: [URL]) -> [Int: (encrypted: Bool, checksum: UInt32?)] {
    var found: [Int: (encrypted: Bool, checksum: UInt32?)] = [:]
    var index = -1
    for volume in volumes {
        guard let file = try? FileHandle(forReadingFrom: volume) else { return found }
        func read(_ offset: UInt64, _ count: Int) -> [UInt8] {
            guard (try? file.seek(toOffset: offset)) != nil else { return [] }
            return (try? file.read(upToCount: count)).flatMap { $0 }.map(Array.init) ?? []
        }
        guard read(0, 8) == [0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01, 0x00] else { return found }
        var offset: UInt64 = 8
        while true {
            var block = read(offset, 512)
            var at = 4 // past the header's checksum
            /// Seven bits per byte, lowest first; the high bit means more follow.
            func number() -> UInt64? {
                var value: UInt64 = 0
                for shift in stride(from: UInt64(0), to: 63, by: 7) {
                    guard at < block.count else { return nil }
                    defer { at += 1 }
                    value |= UInt64(block[at] & 0x7f) << shift
                    if block[at] & 0x80 == 0 { return value }
                }
                return nil
            }
            guard let length = number(), length > 0, length <= 2 << 20 else { break } // the format's own limit is 2 MB
            let end = at + Int(length)
            if end > block.count { block = read(offset, end) }
            guard block.count >= end, let type = number(), let flags = number(),
                  let extra = flags & 1 != 0 ? number() : 0, let data = flags & 2 != 0 ? number() : 0 else { break }
            if type == 5 { break } // end of this volume
            if type == 2, let fileFlags = number(), number() != nil /* size */, number() != nil /* attributes */ {
                if fileFlags & 2 != 0 { at += 4 } // date
                var checksum: UInt32?
                if fileFlags & 4 != 0, at + 4 <= end { checksum = (0..<4).reduce(0) { $0 | UInt32(block[at + $1]) << (8 * $1) } }
                var encrypted = false
                at = extra <= length ? end - Int(extra) : end
                while at < end, let size = number(), size > 0, at < end, size <= UInt64(end - at) {
                    let next = at + Int(size)
                    if number() == 1 { encrypted = true }
                    at = next
                }
                // A file split across volumes has a header in each. Only the last one's checksum covers the whole file.
                if flags & 8 == 0 { index += 1 }
                found[index] = (encrypted, encrypted ? nil : checksum)
            }
            let (next, overflow) = offset.addingReportingOverflow(UInt64(end) + (data < 1 << 62 ? data : 0))
            if overflow || data >= 1 << 62 { break }
            offset = next
        }
    }
    return found
}
