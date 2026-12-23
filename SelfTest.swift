import Foundation

/// `Peel --selftest`: builds real archives with the system's tools and checks what comes back out of them.
func selfTest() throws {
    var failures = 0
    func expect(_ ok: Bool, _ what: String) { if !ok { failures += 1 }; print(ok ? "ok   \(what)" : "FAIL \(what)") }
    func fails(_ what: String, _ body: () throws -> Void, _ matches: (Error) -> Bool) {
        do { try body(); expect(false, what) } catch { expect(matches(error), "\(what) (\(error.localizedDescription))") }
    }
    let fm = FileManager.default
    let staging = try Staging(near: fm.temporaryDirectory)
    let dir = staging.url
    let src = dir.appendingPathComponent("src")
    @discardableResult func run(_ tool: String, _ args: String...) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = dir
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice // so nothing can wait for an answer
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
    func path(_ name: String) -> URL { dir.appendingPathComponent(name) }
    func find(_ archive: Archive, _ path: String) -> Node? {
        path.split(separator: "/").reduce(archive.root as Node?) { $0?.children[String($1)] }
    }
    func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    func pull(_ archive: Archive, _ paths: String...) throws -> [URL] {
        try archive.extract(paths.map { find(archive, $0)! }, into: staging, progress: Progress())
    }

    try fm.createDirectory(at: src.appendingPathComponent("docs/deep"), withIntermediateDirectories: true)
    try "hello".write(to: src.appendingPathComponent("docs/a.txt"), atomically: true, encoding: .utf8)
    try "deep".write(to: src.appendingPathComponent("docs/deep/b.txt"), atomically: true, encoding: .utf8)
    try "name".write(to: src.appendingPathComponent("docs/café 日本.txt"), atomically: true, encoding: .utf8)
    let big = Data((0..<3_000_000).map { _ in UInt8.random(in: 0...255) })
    try big.write(to: src.appendingPathComponent("big.bin"))
    try fm.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "docs/a.txt")
    try fm.linkItem(at: src.appendingPathComponent("docs/a.txt"), to: src.appendingPathComponent("hard.txt"))
    chmod(src.appendingPathComponent("docs/deep/b.txt").path, 0o755)

    run("/usr/bin/zip", "-qry", "a.zip", "src")
    run("/usr/bin/bsdtar", "-a", "-cf", "a.7z", "src")
    run("/usr/bin/bsdtar", "-czf", "a.tgz", "src")
    let hasRar = ["/opt/homebrew/bin/rar", "/usr/local/bin/rar"].first { fm.isExecutableFile(atPath: $0) }
    if let rar = hasRar {
        run(rar, "a", "-ol", "a.rar", "src")
        run(rar, "a", "-ol", "-s", "solid.rar", "src")
        run(rar, "a", "-ol", "-v1m", "multi.rar", "src")
        // Current rar can't write the old volume names, but the content is the same.
        for (n, ext) in ["rar", "r00", "r01"].enumerated() { try fm.copyItem(at: path("multi.part\(n + 1).rar"), to: path("old.\(ext)")) }
        run(rar, "a", "-m0", "-psecret", "stored.rar", "src")
        run(rar, "a", "-m0", "-psecret", "-v1m", "split.rar", "src")
        run(rar, "a", "-m0", "plain0.rar", "src")
        try "plain".write(to: path("make.txt"), atomically: true, encoding: .utf8)
        run(rar, "a", "mixed.rar", "make.txt")
        run(rar, "a", "-m0", "-psecret", "mixed.rar", "src")
        run(rar, "a", "-psecret", "locked.rar", "src")
        run(rar, "a", "-hpsecret", "hidden.rar", "src")
    } else { print("SKIP rar: no rar tool to make samples with") }

    // Every format gives back the same tree and bytes.
    let rars = hasRar == nil ? [] : ["a.rar", "solid.rar", "multi.part1.rar", "multi.part3.rar", "old.rar"]
    for name in ["a.zip", "a.7z", "a.tgz"] + rars {
        do {
            let archive = try Archive(url: path(name))
            expect(archive.damage == nil && archive.fileCount == 6, "\(name) lists 6 files, got \(archive.fileCount) \(archive.damage ?? "")")
            let out = try pull(archive, "src/docs/deep/b.txt", "src/docs/café 日本.txt", "src/hard.txt", "src/docs/a.txt")
            expect(out.map(text) == ["deep", "name", "hello", "hello"], "\(name) extracts single files")
            expect(fm.isExecutableFile(atPath: out[0].path), "\(name) keeps permissions")
            let made = try out[0].resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
            expect(abs(made.timeIntervalSinceNow) < 120, "\(name) keeps dates")
            let whole = try pull(archive, "src")[0]
            expect(try Data(contentsOf: whole.appendingPathComponent("big.bin")) == big, "\(name) extracts a folder")
            expect((try? fm.destinationOfSymbolicLink(atPath: whole.appendingPathComponent("link").path)) == "docs/a.txt", "\(name) keeps links")
        } catch { expect(false, "\(name): \(error)") }
    }

    // Split files that are plain slices.
    run("/usr/bin/split", "-b", "1000000", "-d", "-a", "3", "a.zip", "slice.zip.")
    for n in (0..<4).reversed() { try? fm.moveItem(at: path("slice.zip.00\(n)"), to: path("slice.zip.00\(n + 1)")) }
    let sliced = try Archive(url: path("slice.zip.002"))
    expect(try Data(contentsOf: pull(sliced, "src/big.bin")[0]) == big, "split zip")

    // One compressed file, not an archive.
    try "just text".write(to: path("notes.txt"), atomically: true, encoding: .utf8)
    for (tool, ext) in [("gzip", "gz"), ("bzip2", "bz2")] {
        run("/usr/bin/" + tool, "-k", "notes.txt")
        let archive = try Archive(url: path("notes.txt." + ext))
        let inside = text(try pull(archive, "notes.txt")[0])
        expect(archive.root.children.keys.sorted() == ["notes.txt"] && inside == "just text", "single .\(ext) file")
    }
    let bases = ["x.zip", "x.tar.gz", "x.part1.rar", "x.zip.001", "x", "v1.2.zip", ".zip"].map { Archive.baseName(of: path($0)) }
    expect(bases == ["x", "x", "x", "x", "x", "v1.2", ".zip"], "folder names \(bases)")

    // Passwords.
    run("/usr/bin/zip", "-qry", "-P", "secret", "locked.zip", "src")
    let locked = try Archive(url: path("locked.zip"))
    expect(find(locked, "src/docs/a.txt")!.isEncrypted, "encrypted entries are marked")
    fails("cancelled password", { _ = try pull(locked, "src/docs/a.txt") }) { $0 is CancellationError }
    var asked: [Bool] = []
    locked.askPassword = { asked.append($0); return $0 ? "secret" : "nope" }
    expect(text(try pull(locked, "src/docs/a.txt")[0]) == "hello" && asked == [false, true], "retries a wrong password")
    expect(text(try pull(locked, "src/docs/deep/b.txt")[0]) == "deep" && asked.count == 2, "remembers the password")
    if hasRar != nil {
        for name in ["locked.rar", "stored.rar", "split.part1.rar"] {
            let archive = try Archive(url: path(name))
            // libarchive returns scrambled bytes for some of these without an error.
            for file in ["src/docs/a.txt", "src/docs/deep/b.txt", "src/big.bin"] {
                fails("\(name) refuses \(file)", { _ = try pull(archive, file) }) {
                    if case ArchiveError.encryptionUnsupported = $0 { return true } else { return false }
                }
            }
        }
        let mixed = try Archive(url: path("mixed.rar"))
        let plain = try pull(mixed, "make.txt")[0]
        expect(find(mixed, "src/docs/a.txt")!.isEncrypted && !find(mixed, "make.txt")!.isEncrypted && text(plain) == "plain", "only the locked files in a rar are refused")
        fails("rar with hidden names", { _ = try Archive(url: path("hidden.rar")) }) {
            if case ArchiveError.encryptionUnsupported = $0 { return true } else { return false }
        }
    }

    // Hostile and odd archives.
    let script = """
    import zipfile, tarfile, io
    z = zipfile.ZipFile('evil.zip', 'w')
    for n in ['../../escape.txt', '/abs.txt', 'x/../../y.txt', 'Read.txt', 'read.txt', 'x' + '/x' * 20000]: z.writestr(n, 'evil')
    z.close()
    t = tarfile.open('evil.tar', 'w')
    l = tarfile.TarInfo('d/out'); l.type = tarfile.SYMTYPE; l.linkname = '../../../../..'; t.addfile(l)
    f = tarfile.TarInfo('d/out/pwned.txt'); f.size = 4; t.addfile(f, io.BytesIO(b'evil'))
    t.close()
    z = zipfile.ZipFile('sjis.zip', 'w')
    class Old(zipfile.ZipInfo):
        def _encodeFilenameFlags(self): return self.filename.encode('shift_jis'), 0
    for n in ['日本語テスト.txt', '新しいフォルダ/資料です.txt']: z.writestr(Old(n), 'x')
    z.close()
    """
    try script.write(to: path("make.py"), atomically: true, encoding: .utf8)
    if run("/usr/bin/python3", "-I", "make.py") {
        let evil = try Archive(url: path("evil.zip"))
        expect(evil.root.children.keys.sorted() == ["Read.txt", "abs.txt", "escape.txt", "read.txt", "x"], "paths can't escape: \(evil.root.children.keys.sorted())")
        let box = path("box")
        try fm.createDirectory(at: box, withIntermediateDirectories: true)
        let out = try evil.extract(Array(evil.root.children.values), near: box, progress: Progress()) { box.appendingPathComponent($0.name) }
        expect(Set(out.map(\.path)).count == 5 && out.allSatisfy { $0.path.hasPrefix(box.path + "/") && fm.fileExists(atPath: $0.path) }, "case clashes both survive")
        let tar = try Archive(url: path("evil.tar"))
        let folder = try pull(tar, "d")[0]
        expect(text(folder.appendingPathComponent("out/pwned.txt")) == "evil"
            && (try? fm.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("out").path)) == nil, "can't write through a link")
        let sjis = try Archive(url: path("sjis.zip"))
        expect(find(sjis, "日本語テスト.txt") != nil, "Shift JIS names: \(sjis.root.children.keys.sorted())")
    } else { expect(false, "python samples") }

    // Damage, wrong files and changes on disk are reported, not silently extracted.
    try big.prefix(5000).write(to: path("junk.zip"))
    fails("not an archive", { _ = try Archive(url: path("junk.zip")) }) { $0 is ArchiveError }
    for name in ["a.zip", "a.7z"] + (hasRar == nil ? [] : ["a.rar", "solid.rar", "plain0.rar"]) {
        var bytes = try Data(contentsOf: path(name))
        for i in 0..<64 { bytes[bytes.count / 2 + i] ^= 0xff }
        try bytes.write(to: path("bad-" + name))
        fails("damage in \(name) is caught", { _ = try pull(Archive(url: path("bad-" + name)), "src/big.bin") }) { $0 is ArchiveError }
    }
    try Data(contentsOf: path("a.tgz")).prefix(2_000_000).write(to: path("cut.tgz"))
    let cut = try? Archive(url: path("cut.tgz"))
    expect(cut?.damage != nil, "cut-off tgz lists what it can: \(cut?.damage ?? "nothing")")
    let swapped = try Archive(url: path("a.zip"))
    try fm.removeItem(at: path("a.zip"))
    run("/usr/bin/zip", "-qr", "a.zip", "make.py", "junk.zip")
    fails("changed on disk", { _ = try pull(swapped, "src/docs/a.txt") }) {
        if case ArchiveError.changedOnDisk = $0 { return true } else { return false }
    }

    // Gatekeeper's mark carries over.
    let mark = "0081;00000000;Test;"
    setxattr(path("a.7z").path, "com.apple.quarantine", mark, mark.utf8.count, 0, 0)
    let marked = try pull(Archive(url: path("a.7z")), "src")[0]
    expect(getxattr(marked.appendingPathComponent("docs/a.txt").path, "com.apple.quarantine", nil, 0, 0, 0) > 0
        && getxattr(marked.path, "com.apple.quarantine", nil, 0, 0, 0) > 0, "quarantine carries over")

    // Cancelling.
    let cancelled = Progress()
    cancelled.cancel()
    let tgz = try Archive(url: path("a.tgz"))
    fails("cancel", { _ = try tgz.extract([find(tgz, "src")!], into: staging, progress: cancelled) }) { $0 is CancellationError }

    print(failures == 0 ? "All passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
}
