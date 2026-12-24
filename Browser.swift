import AppKit
import Quartz
import UniformTypeIdentifiers

/// The window's content: the archive's files, a look at the selected one, and a bar for taking them out.
final class Browser: NSViewController {
    private var archive: Archive?
    private let url: URL

    private let outline = Outline()
    private let scroll = NSScrollView()
    private let message = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private let showButton = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let extractButton = PrimaryButton("Extract All", target: nil, action: #selector(extractSelection))
    private let placeButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private lazy var pane = PreviewPane()
    private let split = NSSplitView()

    /// Where Extract puts things.
    private lazy var place: URL = Self.defaultPlace(for: url) { didSet { placeButton.menu.map(menuNeedsUpdate) } }
    /// What the last Extract made.
    private var extracted: [URL] = []
    /// How many items the last ⌘C copied.
    private var copied = 0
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
    private var previewProblem: String?
    private var previewFiles: [(node: Node, url: URL)] = [] // oldest first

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
        // Finder's Quick Look has no preview beside the list, so the details go in columns there.
        let columns = onLoad == nil ? [("name", "Name", 400.0), ("size", "Size", 90)]
            : [("name", "Name", 380), ("date", "Date Modified", 185), ("size", "Size", 90), ("kind", "Kind", 160)]
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = id == "name" ? 160 : 60
            column.sortDescriptorPrototype = Self.sort(by: id)
            if id == "size" { column.headerCell.alignment = .right }
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.sortDescriptors = [Self.sort(by: "name")]
        outline.allowsMultipleSelection = true
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.rowSizeStyle = .custom
        outline.rowHeight = 30
        outline.indentationPerLevel = 18
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setDraggingSourceOperationMask([], forLocal: true)
        outline.setAccessibilityLabel("Archive contents")
        if onLoad == nil {
            outline.headerView = nil
            outline.doubleAction = #selector(openSelection)
            outline.onSpace = { [weak self] in self?.togglePreview(nil) }
            outline.menu = NSMenu()
            outline.menu?.items = [
                NSMenuItem(title: "Open", action: #selector(openSelection), keyEquivalent: ""),
                NSMenuItem(title: "Quick Look", action: #selector(togglePreview), keyEquivalent: ""),
                .separator(),
                NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: ""),
                NSMenuItem(title: "Extract", action: #selector(extractSelection), keyEquivalent: ""),
                NSMenuItem(title: "Extract To…", action: #selector(extractTo), keyEquivalent: ""),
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
        showButton.controlSize = .small
        showButton.target = self
        showButton.action = #selector(showExtracted)
        extractButton.target = self
        placeButton.isBordered = false
        placeButton.menu?.delegate = self
        placeButton.menu.map(menuNeedsUpdate)
        placeButton.setAccessibilityLabel("Extract to")
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = NSStackView(views: [status, bar, stopButton, showButton, space] + (onLoad == nil ? [placeButton, extractButton] : []))
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        footer.heightAnchor.constraint(equalToConstant: onLoad == nil ? 56 : 32).isActive = true

        view = onLoad == nil ? DropView(frame: NSRect(x: 0, y: 0, width: 940, height: 600)) : NSView(frame: NSRect(x: 0, y: 0, width: 860, height: 540))
        let list = NSView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(list)
        if onLoad == nil {
            // The split view keeps the proportions its parts start with.
            split.frame = view.bounds
            list.frame = NSRect(x: 0, y: 0, width: 510, height: 540)
            pane.frame = NSRect(x: 511, y: 0, width: 429, height: 540)
            split.addArrangedSubview(pane)
            split.setHoldingPriority(.defaultHigh, forSubviewAt: 1) // the list takes up a resize; the preview keeps its width
            pane.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
            pane.onOpen = { [weak self] in self?.openSelection(nil) }
            pane.onButton = { [weak self] in self?.updatePreview(asked: true) }
        }
        list.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        let line = NSBox()
        line.boxType = .separator
        for (part, parent) in [(split, view), (footer, view), (line, view), (scroll, list), (message, list)] as [(NSView, NSView)] {
            part.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(part)
        }
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: view.topAnchor),
            split.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: line.topAnchor),
            line.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: list.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: list.bottomAnchor),
            message.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        updateStatus()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        outline.sizeToFit() // the Name column only follows the window's width if the columns start out filling it
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard onLoad == nil else { return }
        view.window?.makeFirstResponder(outline)
        if archive == nil && jobs.isEmpty { load() }
    }

    /// Stops everything when the window closes.
    func close() {
        jobs.forEach { $0.progress.cancel() }
        previewJob?.cancel()
        if onLoad == nil { pane.close() }
    }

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
        showButton.isHidden = extracted.isEmpty || !jobs.isEmpty
        bar.observedProgress = jobs.last?.progress
        let nodes = selection
        extractButton.title = nodes.isEmpty ? "Extract All" : nodes.count == 1 ? "Extract" : "Extract \(nodes.count) Items"
        extractButton.isEnabled = archive != nil
        if let job = jobs.last {
            bar.startAnimation(nil)
            status.stringValue = job.title
            return
        }
        guard let archive else { status.stringValue = ""; return }
        let total = "\(archive.fileCount.formatted()) \(archive.fileCount == 1 ? "file" : "files"), \((archive.root.size ?? 0).formatted(.byteCount(style: .file)))"
        if onLoad == nil { view.window?.subtitle = total }
        if onLoad != nil, Archive.volumes(for: url).count > 1 {
            // macOS only lets Quick Look read the one file that was selected.
            status.stringValue = "This is one part of a split archive. Open it in Peel to see everything."
        } else if let first = extracted.first {
            status.stringValue = "Extracted to \(Self.name(of: first.deletingLastPathComponent()))"
        } else if copied > 0 {
            status.stringValue = "Copied \(copied) \(copied == 1 ? "item" : "items"). Paste in Finder with ⌘V."
        } else if archive.damage != nil {
            status.stringValue = "⚠︎ This archive is damaged. Some files may be missing."
        } else if nodes.count > 1 {
            status.stringValue = "\(nodes.count) selected, \(nodes.reduce(0) { $0 + ($1.size ?? 0) }.formatted(.byteCount(style: .file)))"
        } else {
            status.stringValue = onLoad == nil ? "" : total
        }
        status.toolTip = archive.damage
    }

    private static func name(of folder: URL) -> String { FileManager.default.displayName(atPath: folder.path) }

    /// Next to the archive, unless that's a temporary folder or can't be written to.
    private static func defaultPlace(for url: URL) -> URL {
        let folder = url.deletingLastPathComponent()
        if !Previews.contains(url), FileManager.default.isWritableFile(atPath: folder.path) { return folder }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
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
        if onLoad == nil { pane.show(NSWorkspace.shared.icon(forFile: url.path), title: url.lastPathComponent, detail: "", canOpen: false, .nothing) }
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
                updatePreview()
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

    /// Biggest and newest first; names and kinds from A.
    private static func sort(by key: String) -> NSSortDescriptor { NSSortDescriptor(key: key, ascending: key == "name" || key == "kind") }

    @objc private func sortChosen(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String else { return }
        outline.sortDescriptors = [Self.sort(by: key)]
    }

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

    /// The targets without anything that's already inside another of them.
    private var chosen: [Node] {
        let all = targets
        return all.filter { node in !all.contains { node.isInside($0) } }
    }

    @objc func copy(_ sender: Any?) {
        let nodes = chosen
        guard !nodes.isEmpty, let archive else { return }
        run("Copying…", { try archive.extract(nodes, into: Previews.folder.get(), progress: $0) }) { [weak self] result in
            switch result {
            case .success(let urls):
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects(urls as [NSURL])
                self?.extracted = []
                self?.copied = urls.count
                self?.updateStatus()
            case .failure(let error): self?.report(error)
            }
        }
    }

    @objc func openSelection(_ sender: Any?) {
        if sender as? NSOutlineView != nil, outline.clickedRow < 0 { return } // a double-click on a header or empty space
        let nodes = targets
        // The first click of a double-click has already opened or closed the folder.
        if sender as? NSOutlineView == nil { nodes.filter(\.isFolder).forEach(toggle) }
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

    /// One click on a folder opens or closes it. The second click of a double-click does nothing more.
    @objc private func clicked(_: Any?) {
        guard NSApp.currentEvent?.clickCount == 1, NSApp.currentEvent?.modifierFlags.intersection([.command, .shift]).isEmpty == true,
              outline.clickedRow >= 0, let node = outline.item(atRow: outline.clickedRow) as? Node, node.isFolder else { return }
        toggle(node)
    }

    private func toggle(_ node: Node) {
        if outline.isItemExpanded(node) { outline.animator().collapseItem(node) } else { outline.animator().expandItem(node) }
    }

    /// Extracts what's selected, or everything if nothing is.
    @objc func extractSelection(_ sender: Any?) { extract(to: place) }

    @objc func extractTo(_ sender: Any?) {
        guard let window = view.window else { return }
        let nodes = chosen
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = place
        panel.prompt = "Extract"
        panel.message = nodes.isEmpty ? "Choose where to extract everything."
            : nodes.count == 1 ? "Choose where to extract “\(nodes[0].name)”." : "Choose where to extract \(nodes.count) items."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let folder = panel.url else { return }
            place = folder
            extract(to: folder, nodes)
        }
    }

    private func extract(to folder: URL, _ picked: [Node]? = nil) {
        guard let archive else { return }
        let chosen = picked ?? chosen
        let nodes = chosen.isEmpty ? Array(archive.root.children.values) : chosen
        // Don't spill a whole archive's worth of loose files into the folder.
        let wrapper = chosen.isEmpty && nodes.count > 1 ? Archive.baseName(of: url) : nil
        extracted = []
        copied = 0
        run("Extracting…", { progress -> [URL] in
            let staging = try Staging(near: folder)
            let files = try archive.extract(nodes, into: staging, progress: progress)
            guard let wrapper else {
                return try zip(nodes, files).map { try moveWithoutReplacing($1, to: folder.appendingPathComponent($0.name)) }
            }
            let wrapped = staging.url.appendingPathComponent(wrapper)
            try FileManager.default.createDirectory(at: wrapped, withIntermediateDirectories: false)
            for (node, file) in zip(nodes, files) { _ = try moveWithoutReplacing(file, to: wrapped.appendingPathComponent(node.name)) }
            return [try moveWithoutReplacing(wrapped, to: folder.appendingPathComponent(wrapper))]
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let urls):
                extracted = urls
                updateStatus()
                NSAccessibility.post(element: status, notification: .announcementRequested, userInfo: [.announcement: status.stringValue])
            case .failure(let error): report(error)
            }
        }
    }

    @objc private func showExtracted() { NSWorkspace.shared.activateFileViewerSelecting(extracted) }

    @objc private func placeChosen(_ item: NSMenuItem) {
        guard let folder = item.representedObject as? URL else { return extractTo(nil) }
        place = folder
    }

    @objc func togglePane(_ sender: Any?) { pane.isHidden.toggle() }

    @objc func find(_ sender: Any?) { searchItem.beginSearchInteraction() }
}

extension Browser: NSMenuItemValidation, NSToolbarItemValidation {
    private func isEnabled(_ action: Selector?) -> Bool {
        switch action {
        case #selector(openSelection), #selector(copy(_:)): return !targets.isEmpty
        case #selector(togglePreview): return targets.contains(where: \.isFile) || previewPanel != nil
        case #selector(extractSelection), #selector(extractTo), #selector(find): return archive != nil
        default: return true
        }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(extractSelection): item.title = targets.isEmpty ? "Extract All" : "Extract"
        case #selector(extractTo): item.title = targets.isEmpty ? "Extract All To…" : "Extract To…"
        case #selector(togglePane): item.title = pane.isHidden ? "Show Preview" : "Hide Preview"
        case #selector(sortChosen): item.state = outline.sortDescriptors.first?.key == item.representedObject as? String ? .on : .off
        default: break
        }
        return isEnabled(item.action)
    }
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool { isEnabled(item.action) }
}

extension Browser: NSMenuDelegate {
    /// The "to Downloads" menu. A pull-down's first item is its label.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let files = FileManager.default
        var folders = [Self.defaultPlace(for: url), files.urls(for: .downloadsDirectory, in: .userDomainMask)[0], files.urls(for: .desktopDirectory, in: .userDomainMask)[0], place]
        folders = folders.enumerated().filter { i, folder in !folders[..<i].contains { $0.standardizedFileURL == folder.standardizedFileURL } }.map(\.element)
        menu.removeAllItems()
        menu.addItem(withTitle: "to \(Self.name(of: place))", action: nil, keyEquivalent: "")
        for folder in folders {
            let item = menu.addItem(withTitle: Self.name(of: folder), action: #selector(placeChosen), keyEquivalent: "")
            item.representedObject = folder
            item.target = self
            item.state = folder.standardizedFileURL == place.standardizedFileURL ? .on : .off
            item.image = NSWorkspace.shared.icon(forFile: folder.path)
            item.image?.size = NSSize(width: 16, height: 16)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Choose Folder…", action: #selector(placeChosen), keyEquivalent: "").target = self
    }
}

// MARK: - Toolbar

extension Browser: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, .sort, .search] }
    func toolbarAllowedItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, .space, .sort, .search] }

    func toolbar(_: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar _: Bool) -> NSToolbarItem? {
        switch id {
        case .sort:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "Sort"
            item.toolTip = "Sort the files"
            item.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: "Sort")
            item.showsIndicator = false
            for (title, key) in [("Name", "name"), ("Size", "size"), ("Date Modified", "date"), ("Kind", "kind")] {
                let choice = item.menu.addItem(withTitle: title, action: #selector(sortChosen), keyEquivalent: "")
                choice.representedObject = key
                choice.target = self
            }
            return item
        case .search:
            searchItem.preferredWidthForSearchField = 220
            searchItem.searchField.placeholderString = "Find a file"
            searchItem.searchField.target = self
            searchItem.searchField.action = #selector(search)
            return searchItem
        default: return nil
        }
    }
}

private extension NSToolbarItem.Identifier {
    static let sort = Self("sort"), search = Self("search")
}

// MARK: - Outline

extension Browser: NSOutlineViewDataSource, NSOutlineViewDelegate {
    private func contents(ofItem item: Any?) -> [Node] { (item as? Node ?? archive?.root).map(contents) ?? [] }

    func outlineView(_: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { contents(ofItem: item).count }
    func outlineView(_: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { contents(ofItem: item)[index] }
    func outlineView(_: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as! Node).isFolder }
    func outlineView(_: NSOutlineView, sortDescriptorsDidChange _: [NSSortDescriptor]) { reload() }
    func outlineView(_: NSOutlineView, typeSelectStringFor _: NSTableColumn?, item: Any) -> String? { (item as! Node).name }

    func outlineView(_: NSOutlineView, rowViewForItem _: Any) -> NSTableRowView? { RowView() }

    func outlineViewSelectionDidChange(_: Notification) {
        extracted = []
        copied = 0
        updateStatus()
        updatePreview()
    }

    func outlineView(_: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let id = column?.identifier else { return nil }
        let node = item as! Node
        let cell = outline.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? Self.makeCell(id)
        switch id.rawValue {
        case "name":
            cell.textField?.stringValue = node.name
            cell.imageView?.image = node.icon
            cell.textField?.textColor = node.isEncrypted && archive?.isUnlocked == false ? .secondaryLabelColor : .labelColor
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
                image.widthAnchor.constraint(equalToConstant: 20),
                image.heightAnchor.constraint(equalToConstant: 20),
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
            label.leadingAnchor.constraint(equalTo: leading, constant: id.rawValue == "name" ? 8 : 0),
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
            let result = Result {
                let staging = try Staging(near: url)
                self.staging = staging
                return try archive.extract(nodes, into: staging, progress: progress)
            }
            extracted = result
            DispatchQueue.main.async {
                self.browser?.end(progress)
                if case .failure(let error) = result { self.browser?.report(error) }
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
        do { try drag.deliver(node, to: url); done(nil) } catch is CancellationError { done(CocoaError(.userCancelled)) } catch { done(error) }
    }
}

// MARK: - Quick Look

/// Files extracted to be looked at, opened or copied. They stay until Peel quits, since other apps may still have them open.
/// Previews are the exception: past `limit`, each window deletes its oldest ones.
enum Previews {
    static let limit: Int64 = 1 << 30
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
        panel.reloadData()
    }
    override func endPreviewPanelControl(_: QLPreviewPanel!) {
        previewPanel = nil
        updatePreview()
    }

    /// Loads what's selected, for the pane and for Quick Look. Big and locked files wait until they're asked for.
    private func updatePreview(asked: Bool = false) {
        guard onLoad == nil, let archive else { return }
        let selected = selection
        let node = selected.count == 1 || previewPanel != nil ? selected.first(where: \.isFile) : nil
        if node !== previewed || asked {
            previewJob?.cancel()
            (previewJob, previewed, previewProblem) = (nil, node, nil)
        }
        defer {
            showPane()
            previewPanel?.reloadData()
        }
        guard let node, previewFile(node) == nil, previewJob == nil, previewProblem == nil else { return }
        let small = (node.size ?? 0) <= 100_000_000
        guard asked || previewPanel != nil || (small && (!node.isEncrypted || archive.isUnlocked)) else { return }

        let nearby = archive.canSkip ? [] : neighbours(of: node)
        let progress = Progress(totalUnitCount: -1)
        previewJob = progress
        if !small { begin("Loading preview…", progress) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () throws -> [(node: Node, url: URL)] in
                let folder = try Previews.folder.get(), nodes = [node] + nearby
                if !nearby.isEmpty, let urls = try? archive.extract(nodes, into: folder, progress: progress) { return Array(zip(nodes, urls)) }
                return [(node, try archive.extract([node], into: folder, progress: progress)[0])]
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !small { end(progress) }
                if case .success(let files) = result { keep(files.reversed()) }
                guard previewJob === progress else { return } // the selection moved on
                previewJob = nil
                if case .failure(let error) = result {
                    previewPanel?.orderOut(nil)
                    if !(error is CancellationError) { previewProblem = error.localizedDescription }
                }
                showPane()
                previewPanel?.reloadData()
            }
        }
    }

    private func showPane() {
        guard let archive else { return }
        let nodes = selection
        func bytes(_ size: Int64?) -> String { (size ?? 0).formatted(.byteCount(style: .file)) }
        guard let node = nodes.first else {
            return pane.show(NSWorkspace.shared.icon(forFile: url.path), title: url.lastPathComponent,
                             detail: "Click a file to see it. Drag it out to save it.", canOpen: false, .nothing)
        }
        if nodes.count > 1 {
            return pane.show(NSImage(named: NSImage.multipleDocumentsName) ?? node.icon, title: "\(nodes.count) items selected",
                             detail: bytes(nodes.reduce(0) { $0 + ($1.size ?? 0) }), canOpen: false, .nothing)
        }
        let count = node.children.count
        var details = [node.isFolder ? "\(count) \(count == 1 ? "item" : "items")" : node.kindName]
        if let size = node.size { details.append(bytes(size)) }
        if let date = node.modified { details.append(date.formatted(date: .abbreviated, time: .shortened)) }
        let content: PreviewPane.Content
        if !node.isFile { content = .nothing }
        else if let file = previewFile(node) { content = .file(file) }
        else if let previewProblem { content = .problem(previewProblem) }
        else if previewJob != nil { content = .loading }
        else { content = .button(node.isEncrypted && !archive.isUnlocked ? "Enter Password…" : "Load Preview") }
        pane.show(node.icon.copy() as! NSImage, title: node.name, detail: details.joined(separator: "  ·  "), canOpen: node.isFile, content)
    }

    private func previewFile(_ node: Node) -> URL? { previewFiles.first { $0.node === node }?.url }

    /// The small files listed after this one. Archives that must be read from the start get these in the same pass,
    /// so moving down the list doesn't read it all again for each file.
    private func neighbours(of node: Node) -> [Node] {
        guard let folder = node.parent, case let files = contents(of: folder), let at = files.firstIndex(where: { $0 === node }) else { return [] }
        var room: Int64 = 50_000_000
        return files[(at + 1)...].prefix(20).filter { file in
            guard file.isFile, !file.isEncrypted, previewFile(file) == nil, let size = file.size, size <= room else { return false }
            room -= size
            return true
        }
    }

    private func keep(_ files: [(node: Node, url: URL)]) {
        previewFiles += files
        var total = previewFiles.reduce(0) { $0 + ($1.node.size ?? 0) }
        while total > Previews.limit, previewFiles.count > 1 {
            let oldest = previewFiles.removeFirst()
            total -= oldest.node.size ?? 0
            try? FileManager.default.removeItem(at: oldest.url)
        }
    }

    func numberOfPreviewItems(in _: QLPreviewPanel!) -> Int { previewed == nil ? 0 : 1 }
    func previewPanel(_: QLPreviewPanel!, previewItemAt _: Int) -> QLPreviewItem! {
        previewed.map { Item(previewFile($0), $0.name) }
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

/// A soft tint for the selection, so names and icons stay readable on it.
final class RowView: NSTableRowView {
    override func drawSelection(in _: NSRect) {
        (isEmphasized ? NSColor.peel.withAlphaComponent(0.16) : NSColor.labelColor.withAlphaComponent(0.08)).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 10, dy: 1), xRadius: 7, yRadius: 7).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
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
