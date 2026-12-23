import AppKit
import Quartz
import UniformTypeIdentifiers

/// The window's content: the archive's tree, a status bar, and everything you can do with a selection.
final class Browser: NSViewController {
    private var archive: Archive?
    private let url: URL

    private let outline = Outline()
    private let scroll = NSScrollView()
    private let message = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private lazy var searchItem = NSSearchToolbarItem(itemIdentifier: .search)

    /// Folders' contents as shown, filled in as they're opened. Emptied when the sort order or search changes.
    private var shown: [ObjectIdentifier: [Node]] = [:]
    /// What a search leaves visible; nil when there's no search.
    private var visible: Set<ObjectIdentifier>?

    private var jobs: [(title: String, progress: Progress)] = []
    private var pendingDrag: [DragItem] = []

    private weak var previewPanel: QLPreviewPanel?
    private var previewed: Node?
    private var previewJob: Progress?
    private var previewFiles: [ObjectIdentifier: URL] = [:]

    /// Set in Finder's Quick Look, where the archive can only be looked at: no opening, extracting or dragging.
    private let onLoad: ((Error?) -> Void)?

    init(url: URL, onLoad: ((Error?) -> Void)? = nil) {
        self.url = url
        self.onLoad = onLoad
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: - Layout

    override func loadView() {
        for (id, title, width) in [("name", "Name", 380.0), ("date", "Date Modified", 160), ("size", "Size", 90), ("kind", "Kind", 170)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = 60
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name" || id == "kind")
            if id == "size" { column.headerCell.alignment = .right }
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsMultipleSelection = true
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setDraggingSourceOperationMask([], forLocal: true)
        outline.setAccessibilityLabel("Archive contents")
        if onLoad == nil {
            outline.doubleAction = #selector(openSelection)
            outline.onSpace = { [weak self] in self?.togglePreview(nil) }
            outline.menu = NSMenu()
            outline.menu?.items = [
                NSMenuItem(title: "Open", action: #selector(openSelection), keyEquivalent: ""),
                NSMenuItem(title: "Quick Look", action: #selector(togglePreview), keyEquivalent: ""),
                .separator(),
                NSMenuItem(title: "Extract…", action: #selector(extractSelection), keyEquivalent: ""),
            ]
        }
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true

        message.textColor = .secondaryLabelColor
        message.font = .preferredFont(forTextStyle: .title3)

        status.textColor = .secondaryLabelColor
        status.font = .preferredFont(forTextStyle: .subheadline)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.style = .bar
        bar.controlSize = .small
        bar.widthAnchor.constraint(equalToConstant: 160).isActive = true
        stopButton.controlSize = .small
        stopButton.target = self
        stopButton.action = #selector(stop)
        let footer = NSStackView(views: [status, bar, stopButton])
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        footer.heightAnchor.constraint(equalToConstant: 32).isActive = true

        view = NSView(frame: NSRect(x: 0, y: 0, width: 860, height: 540))
        for part in [scroll, footer, message] {
            part.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(part)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            message.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        updateStatus()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard onLoad == nil else { return }
        view.window?.makeFirstResponder(outline)
        if archive == nil && jobs.isEmpty { load() }
    }

    /// Stops everything when the window closes.
    func close() { jobs.forEach { $0.progress.cancel() } }

    // MARK: - Work in the background

    /// Runs `work` off the main thread with its progress in the status bar, then `done` on the main thread.
    @discardableResult
    private func run<T>(_ title: String, _ work: @escaping (Progress) throws -> T, done: @escaping (Result<T, Error>) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: -1)
        begin(title, progress)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work(progress) }
            DispatchQueue.main.async {
                self.end(progress)
                done(result)
            }
        }
        return progress
    }

    fileprivate func begin(_ title: String, _ progress: Progress) {
        jobs.append((title, progress))
        // Most jobs are over before the status bar would be readable.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.updateStatus() }
    }

    fileprivate func end(_ progress: Progress) {
        jobs.removeAll { $0.progress === progress }
        updateStatus()
    }

    private func updateStatus() {
        bar.isHidden = jobs.isEmpty
        stopButton.isHidden = jobs.isEmpty
        bar.observedProgress = jobs.last?.progress
        if let job = jobs.last {
            bar.startAnimation(nil)
            status.stringValue = job.title
            return
        }
        guard let archive else { status.stringValue = ""; return }
        let selected = selection
        let count = selected.isEmpty ? archive.fileCount : selected.count
        let bytes = selected.isEmpty ? archive.root.size ?? 0 : selected.reduce(0) { $0 + ($1.size ?? 0) }
        var text = "\(count.formatted()) \(count == 1 ? "item" : "items")\(selected.isEmpty ? "" : " selected"), \(bytes.formatted(.byteCount(style: .file)))"
        if onLoad != nil, Archive.volumes(for: url).count > 1 {
            // macOS only lets Quick Look read the one file that was selected.
            text = "This is one part of a split archive. Open it in Peel to see everything."
        } else if archive.damage != nil {
            text = "⚠︎ This archive is damaged. Some files may be missing.  " + text
        }
        status.stringValue = text
        status.toolTip = archive.damage
    }

    @objc private func stop() { jobs.last?.progress.cancel() }

    fileprivate func report(_ error: Error) {
        if error is CancellationError { return }
        guard let window = view.window else { return }
        NSAlert(error: error).beginSheetModal(for: window)
    }

    func load() {
        message.stringValue = "Opening…"
        let url = url
        run("Reading archive…", { try Archive(url: url, progress: $0) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let archive):
                self.archive = archive
                archive.askPassword = { [weak self] wrong in
                    var answer: String?
                    let answered = DispatchSemaphore(value: 0)
                    // Not DispatchQueue.main.sync: that would hold up everything else on the main queue while the alert is open.
                    RunLoop.main.perform(inModes: [.common]) {
                        answer = self?.askPassword(wrong: wrong)
                        answered.signal()
                    }
                    CFRunLoopWakeUp(CFRunLoopGetMain())
                    answered.wait()
                    return answer
                }
                reload()
                // An archive of one folder: show what's in it.
                if let only = contents(of: archive.root).first, contents(of: archive.root).count == 1 { outline.expandItem(only) }
                view.window?.toolbar?.validateVisibleItems()
                onLoad?(nil)
            case .failure(let error):
                if let onLoad { return onLoad(error) }
                guard let window = view.window else { return }
                if error is CancellationError { return window.close() }
                message.stringValue = ""
                NSAlert(error: error).beginSheetModal(for: window) { _ in window.close() }
            }
        }
    }

    private func askPassword(wrong: Bool) -> String? {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
        field.setAccessibilityLabel("Password")
        let alert = NSAlert()
        alert.messageText = wrong ? "That password didn’t work. Try again." : "Enter the password for “\(url.lastPathComponent)”."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    // MARK: - What's shown

    private func contents(of node: Node) -> [Node] {
        if let known = shown[ObjectIdentifier(node)] { return known }
        var nodes = Array(node.children.values)
        if let visible { nodes.removeAll { !visible.contains(ObjectIdentifier($0)) } }
        let sort = outline.sortDescriptors.first
        func byName(_ a: Node, _ b: Node) -> ComparisonResult { a.name.localizedStandardCompare(b.name) }
        func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult { a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame }
        nodes.sort { a, b in
            var order: ComparisonResult
            switch sort?.key {
            case "size": order = compare(a.size ?? -1, b.size ?? -1)
            case "date": order = compare(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case "kind": order = a.kindName.localizedStandardCompare(b.kindName)
            default: order = byName(a, b)
            }
            if order == .orderedSame { return byName(a, b) == .orderedAscending }
            return order == (sort?.ascending ?? true ? .orderedAscending : .orderedDescending)
        }
        shown[ObjectIdentifier(node)] = nodes
        return nodes
    }

    private func reload() {
        let selected = selection
        shown = [:]
        outline.reloadData()
        select(selected)
        message.stringValue = archive.map { contents(of: $0.root).isEmpty ? (visible == nil ? "This archive is empty" : "No Results") : "" } ?? ""
        updateStatus()
    }

    private func select(_ nodes: [Node]) {
        outline.selectRowIndexes(IndexSet(nodes.map { outline.row(forItem: $0) }.filter { $0 >= 0 }), byExtendingSelection: false)
    }

    @objc private func search(_ field: NSSearchField) {
        guard let archive else { return }
        let query = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            visible = nil
            let selected = selection
            reload()
            for node in selected { reveal(node) }
            select(selected)
            return
        }
        var keep: Set<ObjectIdentifier> = [], toOpen: [Node] = [], matches = 0
        /// Keeps matches, the folders that lead to them, and everything in a folder that itself matches.
        func visit(_ node: Node, insideMatch: Bool) -> Bool {
            let matched = node.name.localizedStandardContains(query)
            if matched { matches += 1 }
            var leads = false
            for child in node.children.values where visit(child, insideMatch: insideMatch || matched) { leads = true }
            if leads { toOpen.append(node) }
            if matched || leads || insideMatch { keep.insert(ObjectIdentifier(node)) }
            return matched || leads
        }
        for node in archive.root.children.values { _ = visit(node, insideMatch: false) }
        visible = keep
        reload()
        // Opening thousands of folders is slow, and nobody scrolls that far.
        if matches <= 500 { for node in toOpen.reversed() { outline.expandItem(node) } }
    }

    private func reveal(_ node: Node) {
        var parents: [Node] = []
        while case let parent? = (parents.last ?? node).parent, parent !== archive?.root { parents.append(parent) }
        for parent in parents.reversed() { outline.expandItem(parent) }
    }

    // MARK: - Commands

    private var selection: [Node] { outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? Node } }

    /// Like Finder: a right-click outside the selection acts on the row under the pointer.
    private var targets: [Node] {
        let row = outline.clickedRow
        if row >= 0, !outline.selectedRowIndexes.contains(row), let node = outline.item(atRow: row) as? Node { return [node] }
        return selection
    }

    @objc func openSelection(_ sender: Any?) {
        if sender as? NSOutlineView != nil, outline.clickedRow < 0 { return } // a double-click on a header or empty space
        let nodes = targets
        for node in nodes where node.isFolder {
            if outline.isItemExpanded(node) && nodes.count == 1 { outline.collapseItem(node) } else { outline.expandItem(node) }
        }
        let files = nodes.filter(\.isFile)
        guard !files.isEmpty, let archive else { return }
        run("Opening…", { try archive.extract(files, into: Previews.folder.get(), progress: $0) }) { [weak self] result in
            switch result {
            case .failure(let error): self?.report(error)
            case .success(let urls):
                for (node, url) in zip(files, urls) {
                    if node.isArchive {
                        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                            if let error { self?.report(error) }
                        }
                    } else {
                        // Read-only, so an editor warns instead of saving changes into a copy that's about to be deleted.
                        chmod(url.path, 0o444)
                        if !NSWorkspace.shared.open(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                }
            }
        }
    }

    /// Extracts what's selected, or everything if nothing is.
    @objc func extractSelection(_ sender: Any?) {
        guard let archive, let window = view.window else { return }
        let chosen = targets.filter { node in !targets.contains { $0 !== node && node.isInside($0) } }
        let nodes = chosen.isEmpty ? Array(archive.root.children.values) : chosen
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = url.deletingLastPathComponent()
        panel.prompt = "Extract"
        panel.message = chosen.isEmpty ? "Choose where to extract everything."
            : chosen.count == 1 ? "Choose where to extract “\(chosen[0].name)”." : "Choose where to extract \(chosen.count) items."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let folder = panel.url else { return }
            // Don't spill a whole archive's worth of loose files into the folder.
            let wrapper = chosen.isEmpty && nodes.count > 1 ? url.deletingPathExtension().lastPathComponent : nil
            run("Extracting…", { progress -> [URL] in
                let staging = try Staging(near: folder)
                let extracted = try archive.extract(nodes, into: staging, progress: progress)
                guard let wrapper else {
                    return try zip(nodes, extracted).map { try moveWithoutReplacing($1, to: folder.appendingPathComponent($0.name)) }
                }
                let wrapped = staging.url.appendingPathComponent(wrapper)
                try FileManager.default.createDirectory(at: wrapped, withIntermediateDirectories: false)
                for (node, file) in zip(nodes, extracted) { _ = try moveWithoutReplacing(file, to: wrapped.appendingPathComponent(node.name)) }
                return [try moveWithoutReplacing(wrapped, to: folder.appendingPathComponent(wrapper))]
            }) { [weak self] result in
                switch result {
                case .success(let urls): NSWorkspace.shared.activateFileViewerSelecting(urls)
                case .failure(let error): self?.report(error)
                }
            }
        }
    }

    @objc func find(_ sender: Any?) { searchItem.beginSearchInteraction() }
}

extension Browser: NSMenuItemValidation, NSToolbarItemValidation {
    private func isEnabled(_ action: Selector?) -> Bool {
        switch action {
        case #selector(openSelection): return !targets.isEmpty
        case #selector(togglePreview): return targets.contains(where: \.isFile) || previewPanel != nil
        case #selector(extractSelection), #selector(find): return archive != nil
        default: return true
        }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(extractSelection) { item.title = targets.isEmpty ? "Extract All…" : "Extract…" }
        return isEnabled(item.action)
    }
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool { isEnabled(item.action) }
}

// MARK: - Toolbar

extension Browser: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, .preview, .extract, .search] }
    func toolbarAllowedItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, .space, .preview, .extract, .search] }

    func toolbar(_: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar _: Bool) -> NSToolbarItem? {
        func button(_ label: String, _ symbol: String, _ tip: String, _ action: Selector) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = label
            item.toolTip = tip
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.isBordered = true
            item.target = self
            item.action = action
            return item
        }
        switch id {
        case .preview: return button("Quick Look", "eye", "Preview the selected file", #selector(togglePreview))
        case .extract: return button("Extract", "square.and.arrow.down", "Extract the selection, or everything", #selector(extractSelection))
        case .search:
            searchItem.preferredWidthForSearchField = 220
            searchItem.searchField.target = self
            searchItem.searchField.action = #selector(search)
            return searchItem
        default: return nil
        }
    }
}

private extension NSToolbarItem.Identifier {
    static let preview = Self("preview"), extract = Self("extract"), search = Self("search")
}

// MARK: - Outline

extension Browser: NSOutlineViewDataSource, NSOutlineViewDelegate {
    private func contents(ofItem item: Any?) -> [Node] { (item as? Node ?? archive?.root).map(contents) ?? [] }

    func outlineView(_: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { contents(ofItem: item).count }
    func outlineView(_: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { contents(ofItem: item)[index] }
    func outlineView(_: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as! Node).isFolder }
    func outlineView(_: NSOutlineView, sortDescriptorsDidChange _: [NSSortDescriptor]) { reload() }
    func outlineView(_: NSOutlineView, typeSelectStringFor _: NSTableColumn?, item: Any) -> String? { (item as! Node).name }

    func outlineViewSelectionDidChange(_: Notification) {
        updateStatus()
        view.window?.toolbar?.validateVisibleItems()
        if previewPanel != nil { updatePreview() }
    }

    func outlineView(_: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let id = column?.identifier else { return nil }
        let node = item as! Node
        let cell = outline.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? Self.makeCell(id)
        switch id.rawValue {
        case "name":
            cell.textField?.stringValue = node.name
            cell.imageView?.image = node.icon
        case "size": cell.textField?.stringValue = node.size?.formatted(.byteCount(style: .file)) ?? "--"
        case "date": cell.textField?.stringValue = node.modified?.formatted(date: .abbreviated, time: .shortened) ?? "--"
        default: cell.textField?.stringValue = node.kindName + (node.isEncrypted ? " (locked)" : "")
        }
        cell.toolTip = id.rawValue == "name" ? node.name : nil
        return cell
    }

    private static func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = id.rawValue == "name" ? .byTruncatingMiddle : .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        var leading = cell.leadingAnchor
        if id.rawValue == "name" {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16),
                image.heightAnchor.constraint(equalToConstant: 16),
            ])
            leading = image.trailingAnchor
        } else {
            label.textColor = .secondaryLabelColor
        }
        if id.rawValue == "size" { label.alignment = .right }
        if id.rawValue != "name" && id.rawValue != "kind" {
            label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leading, constant: id.rawValue == "name" ? 6 : 0),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    // MARK: Dragging out

    func outlineView(_: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard onLoad == nil else { return nil }
        let node = item as! Node
        // A selected folder already brings everything in it.
        let selected = selection
        if selected.contains(where: { $0 === node }), selected.contains(where: { node.isInside($0) }) { return nil }
        let promise = DragItem(fileType: (node.isFolder ? UTType.folder : node.type).identifier, delegate: self)
        promise.node = node
        pendingDrag.append(promise)
        return promise
    }

    func outlineView(_: NSOutlineView, draggingSession _: NSDraggingSession, willBeginAt _: NSPoint, forItems items: [Any]) {
        guard let archive else { return }
        let dragged = pendingDrag.filter { promise in items.contains { $0 as? Node === promise.node } }
        let drag = Drag(archive: archive, nodes: dragged.compactMap(\.node), browser: self)
        dragged.forEach { $0.drag = drag }
        pendingDrag = []
    }
}

/// The part of a drag that stands for one item. Finder asks for the file only after it's dropped.
final class DragItem: NSFilePromiseProvider {
    fileprivate var node: Node?
    fileprivate var drag: Drag?
}

/// Everything dragged together. The first file asked for extracts them all in one pass, because reading a solid archive
/// once per file would decompress it from the start each time.
final class Drag {
    private let archive: Archive
    private let nodes: [Node]
    private weak var browser: Browser?
    private let lock = NSLock()
    private var staging: Staging?
    private var extracted: Result<[URL], Error>?
    private var left = 0

    init(archive: Archive, nodes: [Node], browser: Browser) {
        self.archive = archive
        self.nodes = nodes
        self.browser = browser
    }

    func deliver(_ node: Node, to url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        if extracted == nil {
            left = nodes.count
            let progress = Progress(totalUnitCount: -1)
            DispatchQueue.main.async { self.browser?.begin("Extracting…", progress) }
            extracted = Result {
                let staging = try Staging(near: url)
                self.staging = staging
                return try archive.extract(nodes, into: staging, progress: progress)
            }
            DispatchQueue.main.async {
                self.browser?.end(progress)
                if case .failure(let error) = self.extracted { self.browser?.report(error) }
            }
        }
        defer {
            left -= 1
            if left == 0 { (staging, extracted) = (nil, nil) }
        }
        guard let index = nodes.firstIndex(where: { $0 === node }), let files = try extracted?.get() else { return }
        try FileManager.default.moveItem(at: files[index], to: url)
    }
}

extension Browser: NSFilePromiseProviderDelegate {
    private static let queue = OperationQueue()
    func operationQueue(for _: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType _: String) -> String {
        (provider as? DragItem)?.node?.name ?? "Untitled"
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler done: @escaping (Error?) -> Void) {
        guard let item = provider as? DragItem, let node = item.node, let drag = item.drag else { return done(CocoaError(.fileNoSuchFile)) }
        do { try drag.deliver(node, to: url); done(nil) } catch { done(error) }
    }
}

// MARK: - Quick Look

/// Files extracted to be looked at. They stay until Peel quits, since other apps may still have them open.
// ponytail: no size limit, so previewing many huge files in one sitting uses that much disk. Evict oldest if it matters.
enum Previews {
    static let folder = Result { try Staging(near: FileManager.default.temporaryDirectory) }
    static func contains(_ url: URL) -> Bool {
        guard case .success(let staging) = folder else { return false }
        return url.resolvingSymlinksInPath().path.hasPrefix(staging.url.resolvingSymlinksInPath().path + "/")
    }
    static func clear() { if case .success(let staging) = folder { try? FileManager.default.removeItem(at: staging.url) } }
}

extension Browser: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    final class Item: NSObject, QLPreviewItem {
        let previewItemURL: URL!
        let previewItemTitle: String!
        init(_ url: URL?, _ title: String) { (previewItemURL, previewItemTitle) = (url, title) }
    }

    @objc func togglePreview(_ sender: Any?) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible { return panel.orderOut(nil) }
        // A right-click on an unselected row previews that row.
        let nodes = targets
        guard nodes.contains(where: \.isFile) else { return }
        select(nodes)
        view.window?.makeFirstResponder(outline)
        panel.makeKeyAndOrderFront(nil)
    }

    override func acceptsPreviewPanelControl(_: QLPreviewPanel!) -> Bool { archive != nil }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        previewPanel = panel
        panel.dataSource = self
        panel.delegate = self
        updatePreview()
    }
    override func endPreviewPanelControl(_: QLPreviewPanel!) {
        previewPanel = nil
        previewed = nil
        previewJob?.cancel()
    }

    private func updatePreview() {
        let node = selection.first(where: \.isFile)
        guard node !== previewed else { return }
        previewed = node
        previewJob?.cancel()
        if let node, let archive, previewFiles[ObjectIdentifier(node)] == nil {
            // ponytail: reads .tar.gz and solid archives from the start for every preview. Extract neighbours too if that's slow.
            previewJob = run("Loading preview…", { try archive.extract([node], into: Previews.folder.get(), progress: $0)[0] }) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let url): previewFiles[ObjectIdentifier(node)] = url
                case .failure(let error):
                    guard previewed === node else { return } // stopped because the selection moved on
                    previewPanel?.orderOut(nil)
                    return report(error)
                }
                if previewed === node { previewPanel?.reloadData() }
            }
        }
        previewPanel?.reloadData()
    }

    func numberOfPreviewItems(in _: QLPreviewPanel!) -> Int { previewed == nil ? 0 : 1 }
    func previewPanel(_: QLPreviewPanel!, previewItemAt _: Int) -> QLPreviewItem! {
        previewed.map { Item(previewFiles[ObjectIdentifier($0)], $0.name) }
    }

    /// Arrow keys move through the list while the preview is in front.
    func previewPanel(_: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, [123, 124, 125, 126].contains(event.keyCode) else { return false }
        outline.keyDown(with: event)
        return true
    }

    func previewPanel(_: QLPreviewPanel!, sourceFrameOnScreenFor _: QLPreviewItem!) -> NSRect {
        guard let previewed, case let row = outline.row(forItem: previewed), row >= 0,
              let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView,
              let icon = cell.imageView, let window = icon.window else { return .zero }
        return window.convertToScreen(icon.convert(icon.bounds, to: nil))
    }
}

final class Outline: NSOutlineView {
    var onSpace: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if let onSpace, event.charactersIgnoringModifiers == " " { onSpace() } else { super.keyDown(with: event) }
    }
}

// MARK: - How a node looks

private extension Node {
    func isInside(_ folder: Node) -> Bool {
        var node = parent
        while let current = node {
            if current === folder { return true }
            node = current.parent
        }
        return false
    }

    var type: UTType { UTType(filenameExtension: (name as NSString).pathExtension) ?? .data }

    /// Whether opening it should open another Peel window.
    var isArchive: Bool {
        let name = name.lowercased()
        return name.contains(".tar.") || ["zip", "rar", "7z", "tar", "tgz", "tbz", "tbz2", "txz", "jar", "iso", "cab", "lha", "lzh", "cpio", "cbz", "cbr", "xar"]
            .contains((name as NSString).pathExtension)
    }

    private static var looks: [String: (icon: NSImage, name: String)] = [:]
    private var look: (icon: NSImage, name: String) {
        if case .symlink = kind { return (NSWorkspace.shared.icon(for: .symbolicLink), "Alias") }
        let ext = (name as NSString).pathExtension.lowercased()
        let key = isFolder ? "/" + ext : ext
        if let known = Self.looks[key] { return known }
        var type = self.type
        if isFolder {
            type = .folder
            if !ext.isEmpty, let package = UTType(filenameExtension: ext, conformingTo: .package), package.isDeclared { type = package }
        }
        let fallback = ext.isEmpty ? "Document" : "\(ext.uppercased()) file"
        let described = type.isDeclared && type != .data ? type.localizedDescription ?? fallback : fallback
        let look = (NSWorkspace.shared.icon(for: type), described.prefix(1).uppercased() + described.dropFirst()) // macOS says "folder"
        Self.looks[key] = look
        return look
    }
    var icon: NSImage { look.icon }
    var kindName: String { look.name }
}
