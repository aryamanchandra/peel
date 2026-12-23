import AppKit

@objc(ArchiveDocument)
final class ArchiveDocument: NSDocument {
    /// The browser reads the archive itself, in the background, so a big one shows a window straight away.
    override func read(from url: URL, ofType _: String) throws { _ = try url.checkResourceIsReachable() }

    override func makeWindowControllers() {
        guard let fileURL else { return }
        delegate.closeWelcome()
        let browser = Browser(url: fileURL)
        let window = NSWindow(contentViewController: browser)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.setContentSize(NSSize(width: 940, height: 600))
        window.contentMinSize = NSSize(width: 560, height: 340)
        let toolbar = NSToolbar(identifier: "browser")
        toolbar.delegate = browser
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.center()
        addWindowController(NSWindowController(window: window))
    }

    override func close() {
        for controller in windowControllers { (controller.contentViewController as? Browser)?.close() }
        super.close()
    }
}

final class DocumentController: NSDocumentController {
    /// An archive opened from inside another is a temporary copy that won't be there next time.
    override func noteNewRecentDocumentURL(_ url: URL) { if !Previews.contains(url) { super.noteNewRecentDocumentURL(url) } }

    override func beginOpenPanel(_ panel: NSOpenPanel, forTypes types: [String]?, completionHandler: @escaping (Int) -> Void) {
        panel.message = "Choose an archive to look inside."
        super.beginOpenPanel(panel, forTypes: types, completionHandler: completionHandler)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var welcome: Welcome?

    /// Starting up, or clicking the Dock icon, with nothing open.
    func applicationOpenUntitledFile(_: NSApplication) -> Bool {
        welcome = welcome ?? Welcome()
        welcome?.showWindow(nil)
        return true
    }
    func closeWelcome() { welcome?.close() }
    @objc func openWebsite(_: Any?) { NSWorkspace.shared.open(URL(string: "https://apps.aryamanchandra.com/peel")!) }
    func applicationSupportsSecureRestorableState(_: NSApplication) -> Bool { true }
    func applicationWillTerminate(_: Notification) { Previews.clear() }
}

func makeMenu() -> NSMenu {
    let bar = NSMenu()
    @discardableResult func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.items = items
        let holder = NSMenuItem()
        holder.submenu = menu
        bar.addItem(holder)
        return menu
    }
    func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }
    let services = item("Services", nil)
    services.submenu = NSMenu()
    NSApp.servicesMenu = services.submenu
    menu("Peel", [
        item("About Peel", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), .separator(),
        services, .separator(),
        item("Hide Peel", #selector(NSApplication.hide), "h"),
        item("Hide Others", #selector(NSApplication.hideOtherApplications), "h", [.command, .option]),
        item("Show All", #selector(NSApplication.unhideAllApplications)), .separator(),
        item("Quit Peel", #selector(NSApplication.terminate), "q"),
    ])
    menu("File", [
        item("Open…", #selector(NSDocumentController.openDocument(_:)), "o"), /* AppKit adds Open Recent here */ .separator(),
        item("Open Selection", #selector(Browser.openSelection), String(UnicodeScalar(NSDownArrowFunctionKey)!)),
        item("Quick Look", #selector(Browser.togglePreview), "y"),
        item("Extract", #selector(Browser.extractSelection), "e"),
        item("Extract To…", #selector(Browser.extractTo), "e", [.command, .shift]), .separator(),
        item("Close", #selector(NSWindow.performClose), "w"),
    ])
    menu("Edit", [
        item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), .separator(),
        item("Cut", #selector(NSText.cut), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
        item("Paste", #selector(NSText.paste), "v"), item("Select All", #selector(NSText.selectAll), "a"), .separator(),
        item("Find", #selector(Browser.find), "f"),
    ])
    menu("View", [
        item("Hide Preview", #selector(Browser.togglePane), "p", [.command, .option]), .separator(),
        item("Enter Full Screen", #selector(NSWindow.toggleFullScreen), "f", [.command, .control])])
    NSApp.windowsMenu = menu("Window", [
        item("Minimize", #selector(NSWindow.performMiniaturize), "m"), item("Zoom", #selector(NSWindow.performZoom)), .separator(),
        item("Bring All to Front", #selector(NSApplication.arrangeInFront)),
    ])
    NSApp.helpMenu = menu("Help", [item("Peel Website", #selector(AppDelegate.openWebsite))])
    return bar
}

setvbuf(stdout, nil, _IOLBF, 0)
if CommandLine.arguments.contains("--selftest") {
    do { try selfTest() } catch { print("FAIL threw \(error)"); exit(1) }
}
let app = NSApplication.shared
_ = DocumentController() // the first one made becomes the shared one
let delegate = AppDelegate()
app.delegate = delegate
app.mainMenu = makeMenu()
app.run()
