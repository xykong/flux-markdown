import AppKit

/// Gate AppKit Resume before it can reopen any document from the previous session,
/// and route Control-Tab MRU tab cycling ahead of menu and WKWebView dispatch.
@objc(LaunchRestorationApplication)
final class LaunchRestorationApplication: NSApplication {
    override func restoreWindow(
        withIdentifier identifier: NSUserInterfaceItemIdentifier,
        state: NSCoder,
        completionHandler: @escaping (NSWindow?, Error?) -> Void
    ) -> Bool {
        guard LaunchDocumentRestoration.isEnabled(in: .standard) else { return false }
        return super.restoreWindow(withIdentifier: identifier, state: state, completionHandler: completionHandler)
    }

    override func sendEvent(_ event: NSEvent) {
        if TabMRUController.shared.handleEvent(event, in: self) {
            return
        }
        super.sendEvent(event)
    }
}
