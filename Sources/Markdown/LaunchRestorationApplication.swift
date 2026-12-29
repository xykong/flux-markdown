import AppKit

/// Gate AppKit Resume before it can reopen any document from the previous session,
/// and route Control-Tab MRU tab cycling ahead of menu and WKWebView dispatch.
@objc(LaunchRestorationApplication)
final class LaunchRestorationApplication: NSApplication {
    private static let launchRestorationStateLock = NSLock()
    private static var _didDeclineRestoreWindowDuringLaunch = false

    /// Records whether AppKit's launch-time `restoreWindow` gate declined saved-window restoration
    /// (including due to a bounded preference-read timeout) so the host Welcome fallback stays
    /// consistent with the gate instead of leaving zero windows (R58 H-03).
    static var didDeclineRestoreWindowDuringLaunch: Bool {
        get {
            launchRestorationStateLock.lock()
            defer { launchRestorationStateLock.unlock() }
            return _didDeclineRestoreWindowDuringLaunch
        }
        set {
            launchRestorationStateLock.lock()
            _didDeclineRestoreWindowDuringLaunch = newValue
            launchRestorationStateLock.unlock()
        }
    }

    /// R55 Q-03 & R58 H-03: Purely in-memory fast path with bounded off-main fallback so AppKit's
    /// `restoreWindow` callback never performs a synchronous `UserDefaults` read on the main thread
    /// and records when restoration was declined so Welcome fallback can honor the same decision.
    static func evaluateRestoreWindowGate(
        store: UserDefaults = .standard,
        timeout: TimeInterval = 0.25,
        performSuperRestore: @escaping () -> Bool,
        completionHandler: @escaping (NSWindow?, Error?) -> Void
    ) -> Bool {
        if let cached = LaunchDocumentRestoration.cachedEnabled {
            guard cached else {
                didDeclineRestoreWindowDuringLaunch = true
                return false
            }
            return performSuperRestore()
        }
        LaunchDocumentRestoration.readEnabledAsync(
            in: store,
            timeout: timeout,
            fallback: false
        ) { enabled in
            guard enabled else {
                didDeclineRestoreWindowDuringLaunch = true
                completionHandler(nil, nil)
                return
            }
            if !performSuperRestore() {
                completionHandler(nil, nil)
            }
        }
        return true
    }

    private func invokeSuperRestoreWindow(
        withIdentifier identifier: NSUserInterfaceItemIdentifier,
        state: NSCoder,
        completionHandler: @escaping (NSWindow?, Error?) -> Void
    ) -> Bool {
        super.restoreWindow(withIdentifier: identifier, state: state, completionHandler: completionHandler)
    }

    override func restoreWindow(
        withIdentifier identifier: NSUserInterfaceItemIdentifier,
        state: NSCoder,
        completionHandler: @escaping (NSWindow?, Error?) -> Void
    ) -> Bool {
        Self.evaluateRestoreWindowGate(
            store: .standard,
            performSuperRestore: { [weak self] in
                guard let self else { return false }
                return self.invokeSuperRestoreWindow(
                    withIdentifier: identifier,
                    state: state,
                    completionHandler: completionHandler
                )
            },
            completionHandler: completionHandler
        )
    }

    override func sendEvent(_ event: NSEvent) {
        if TabMRUController.shared.handleEvent(event, in: self) {
            return
        }
        super.sendEvent(event)
    }
}
