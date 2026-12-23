import AppKit
import Quartz

/// Shows an archive's contents when you press Space on it in Finder.
@objc(PreviewController)
final class PreviewController: NSViewController, QLPreviewingController {
    private var browser: Browser?

    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 860, height: 540)) }

    func preparePreviewOfFile(at url: URL, completionHandler done: @escaping (Error?) -> Void) {
        let browser = Browser(url: url, onLoad: done)
        self.browser = browser
        addChild(browser)
        browser.view.frame = view.bounds
        browser.view.autoresizingMask = [.width, .height]
        view.addSubview(browser.view)
        preferredContentSize = NSSize(width: 860, height: 540)
        browser.load()
    }

    /// Stops reading a slow archive once the preview is closed.
    override func viewWillDisappear() {
        super.viewWillDisappear()
        browser?.close()
    }
}
