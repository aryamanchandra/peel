import AppKit
import Quartz

extension NSColor {
    /// The orange from the icon.
    static let peel = NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        ? NSColor(srgbRed: 1, green: 0.54, blue: 0.24, alpha: 1) : NSColor(srgbRed: 0.85, green: 0.28, blue: 0.06, alpha: 1) }
    /// Dark enough for white text in either appearance.
    static let peelButton = NSColor(srgbRed: 0.85, green: 0.28, blue: 0.06, alpha: 1)
}

/// The right side of the window: a live look at what's selected, and what it is.
final class PreviewPane: NSView {
    enum Content {
        case nothing
        case loading
        case file(URL)
        case button(String)
        case problem(String)
    }

    var onButton: () -> Void = {}
    var onOpen: () -> Void = {}

    private let well = NSView()
    private let icon = NSImageView()
    private let note = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let open = NSButton(title: "Open", target: nil, action: nil)
    private let quickLook: QLPreviewView = QLPreviewView(frame: .zero, style: .compact)
    private var shown: URL?

    init() {
        super.init(frame: .zero)
        note.alignment = .center
        note.textColor = .secondaryLabelColor
        button.target = self
        button.action = #selector(buttonClicked)
        button.controlSize = .large
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        open.target = self
        open.action = #selector(openClicked)
        open.setContentHuggingPriority(.required, for: .horizontal)
        for label in [title, detail] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        quickLook.shouldCloseWithWindow = false // closed by hand, so a window that's reopened doesn't get a dead view

        let middle = NSStackView(views: [icon, note, button, spinner])
        middle.orientation = .vertical
        middle.spacing = 14
        let words = NSStackView(views: [title, detail])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 3
        let foot = NSStackView(views: [words, open])
        foot.distribution = .fill
        words.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for part in [well, middle, foot, quickLook] { part.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(well)
        well.addSubview(middle)
        well.addSubview(quickLook)
        addSubview(foot)
        NSLayoutConstraint.activate([
            well.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
            well.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            well.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            well.bottomAnchor.constraint(equalTo: foot.topAnchor, constant: -16),
            quickLook.topAnchor.constraint(equalTo: well.topAnchor),
            quickLook.leadingAnchor.constraint(equalTo: well.leadingAnchor),
            quickLook.trailingAnchor.constraint(equalTo: well.trailingAnchor),
            quickLook.bottomAnchor.constraint(equalTo: well.bottomAnchor),
            middle.centerXAnchor.constraint(equalTo: well.centerXAnchor),
            middle.centerYAnchor.constraint(equalTo: well.centerYAnchor),
            middle.widthAnchor.constraint(lessThanOrEqualTo: well.widthAnchor),
            icon.widthAnchor.constraint(equalToConstant: 88),
            icon.heightAnchor.constraint(equalToConstant: 88),
            foot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            foot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            foot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20),
            foot.heightAnchor.constraint(greaterThanOrEqualToConstant: 38),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ image: NSImage, title: String, detail: String, canOpen: Bool, _ content: Content) {
        image.size = NSSize(width: 88, height: 88)
        icon.image = image
        self.title.stringValue = title
        self.title.toolTip = title
        self.detail.stringValue = detail
        open.isHidden = !canOpen
        var url: URL?, text = "", action = "", loading = false
        switch content {
        case .nothing: break
        case .loading: loading = true
        case .file(let file): url = file
        case .button(let label): action = label
        case .problem(let why): text = why
        }
        note.stringValue = text
        note.isHidden = text.isEmpty
        button.title = action
        button.isHidden = action.isEmpty
        loading ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        icon.isHidden = url != nil
        quickLook.isHidden = url == nil
        if url != shown {
            shown = url
            quickLook.previewItem = url as NSURL?
        }
    }

    func close() { quickLook.close() }

    @objc private func buttonClicked() { onButton() }
    @objc private func openClicked() { onOpen() }
}
