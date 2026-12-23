import AppKit

/// Opens archives dropped on it.
final class DropView: NSView {
    private let border = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func files(_ drag: NSDraggingInfo) -> [URL] {
        let found = drag.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return found.filter { !$0.hasDirectoryPath }
    }
    private func highlight(_ on: Bool) {
        border.frame = bounds
        border.path = CGPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), cornerWidth: 14, cornerHeight: 14, transform: nil)
        border.fillColor = nil
        border.lineWidth = 3
        border.strokeColor = NSColor.peel.cgColor
        border.zPosition = 10
        if on { layer?.addSublayer(border) } else { border.removeFromSuperlayer() }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !files(sender).isEmpty else { return [] }
        highlight(true)
        return .generic
    }
    override func draggingExited(_: NSDraggingInfo?) { highlight(false) }
    override func draggingEnded(_: NSDraggingInfo) { highlight(false) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = files(sender)
        DispatchQueue.main.async { urls.forEach(openArchive) } // after the drag ends, so Finder isn't kept waiting
        return !urls.isEmpty
    }
}

func openArchive(_ url: URL) {
    NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
        if let error { NSApp.presentError(error) }
    }
}

/// What Peel shows with nothing open: somewhere to drop an archive, and the last few opened.
final class Welcome: NSWindowController {
    private let recents = NSStackView()

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 440), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Peel"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        super.init(window: window)

        let icon = NSImageView(image: NSApp.applicationIconImage)
        let heading = NSTextField(labelWithString: "Drop an archive here")
        heading.font = .systemFont(ofSize: 20, weight: .semibold)
        let formats = NSTextField(labelWithString: "ZIP, RAR, 7z, TAR and more")
        formats.textColor = .secondaryLabelColor
        let choose = PrimaryButton("Choose File…", target: NSDocumentController.shared, action: #selector(NSDocumentController.openDocument(_:)))
        choose.keyEquivalent = "\r"
        recents.orientation = .vertical
        recents.alignment = .leading
        recents.spacing = 2

        let stack = NSStackView(views: [icon, heading, formats, choose, recents])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.setCustomSpacing(10, after: icon)
        stack.setCustomSpacing(18, after: formats)
        stack.setCustomSpacing(26, after: choose)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = DropView(frame: .zero)
        view.addSubview(stack)
        window.contentView = view
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 96),
            icon.heightAnchor.constraint(equalToConstant: 96),
            recents.widthAnchor.constraint(equalToConstant: 380),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        window.center()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func showWindow(_ sender: Any?) {
        let urls = NSDocumentController.shared.recentDocumentURLs.filter { FileManager.default.fileExists(atPath: $0.path) }.prefix(4)
        recents.setViews(urls.map(RecentButton.init), in: .top)
        recents.arrangedSubviews.forEach { $0.widthAnchor.constraint(equalTo: recents.widthAnchor).isActive = true }
        recents.isHidden = urls.isEmpty
        super.showWindow(sender)
    }
}

/// One recent archive: its icon, name and folder.
private final class RecentButton: NSButton {
    private let url: URL
    init(_ url: URL) {
        self.url = url
        super.init(frame: .zero)
        let text = NSMutableAttributedString(string: "  " + url.lastPathComponent, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        text.append(NSAttributedString(string: "   " + FileManager.default.displayName(atPath: url.deletingLastPathComponent().path),
                                       attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]))
        attributedTitle = text
        toolTip = url.path
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 18, height: 18)
        image = icon
        imagePosition = .imageLeading
        alignment = .left
        lineBreakMode = .byTruncatingTail
        bezelStyle = .accessoryBarAction
        showsBorderOnlyWhileMouseInside = true
        target = self
        action = #selector(openRecent)
        heightAnchor.constraint(equalToConstant: 28).isActive = true
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    @objc private func openRecent() { openArchive(url) }
}

/// The one button that matters most in a window.
final class PrimaryButton: NSButton {
    init(_ title: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        bezelStyle = .push
        controlSize = .large
        bezelColor = .peelButton
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var title: String {
        didSet {
            let center = NSMutableParagraphStyle()
            center.alignment = .center
            attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.white, .paragraphStyle: center, .font: NSFont.systemFont(ofSize: 13, weight: .medium)])
        }
    }
}
