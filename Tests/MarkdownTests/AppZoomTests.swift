// Tests/MarkdownTests/AppZoomTests.swift
import AppKit
import WebKit
import XCTest

/// Tests real production zoom methods on `NativeMagnifyingWebView` against isolated
/// preferences (P2-03, P3-07) — never duplicated test-side helpers.
@MainActor
final class AppZoomTests: XCTestCase {
    private final class RecordingMagnifyingWebView: NativeMagnifyingWebView {
        var scripts: [String] = []
        var replies: [((Any?, Error?) -> Void)?] = []
        override func evaluateJavaScript(_ javaScriptString: String, completionHandler: ((Any?, Error?) -> Void)? = nil) {
            scripts.append(javaScriptString)
            replies.append(completionHandler)
        }
    }

    private func makeIsolatedPreferences(zoom: CGFloat = 1.0) throws -> (AppearancePreference, () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppZoomTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suiteName = "AppZoomTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: dir.appendingPathComponent("shared.plist")),
            localStore: defaults,
            migrateFromAppGroup: false,
            history: nil
        )
        pref.zoomLevel = zoom
        return (pref, {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        })
    }

    // MARK: - Initial Zoom Policy (Non-default 1.5 distinguishes restore from reset)

    func testInitialReadingZoomRestoresNonDefaultPersistedZoomAndClamps() throws {
        let (pref, cleanup) = try makeIsolatedPreferences(zoom: 1.5)
        defer { cleanup() }

        let restored = NativeMagnifyingWebView.initialReadingZoom(from: pref)
        XCTAssertEqual(restored, 1.5, accuracy: 0.001, "Initial reading zoom must restore saved non-default zoomLevel (1.5)")

        // Confirm MarkdownWebView delegates all five zoom restore sites (including pre-initial-reset
        // initialZoom payload for H14-11 and hydrated global zoom for R62 H-F01) to initialReadingZoom
        let appSource = try String(
            contentsOf: projectRoot().appendingPathComponent("Sources/Markdown/MarkdownWebView.swift"),
            encoding: .utf8
        )
        XCTAssertEqual(appSource.components(separatedBy: "initialReadingZoom(from:").count - 1, 5)
    }

    // MARK: - Step Zoom In / Out / Reset via real NativeMagnifyingWebView

    func testStepReadingZoomAppliesDeltaResetsToDefaultAndPersistsToInjectedPreferences() throws {
        let (pref, cleanup) = try makeIsolatedPreferences(zoom: 1.5)
        defer { cleanup() }

        let webView = RecordingMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 500), configuration: WKWebViewConfiguration())
        webView.appearancePreferences = pref
        webView.adoptReadingZoom(NativeMagnifyingWebView.initialReadingZoom(from: pref))
        XCTAssertEqual(webView.readingZoom, 1.5, accuracy: 0.001)
        webView.scripts.removeAll()
        webView.replies.removeAll()

        // Zoom in (+0.1)
        var completed = false
        webView.stepReadingZoom(0.1) { completed = $0 }
        XCTAssertEqual(webView.scripts.last, "window.stepReadingZoom?.(0.1)")
        webView.replies.last??(NSNumber(value: 1.6), nil)
        XCTAssertTrue(completed)
        XCTAssertEqual(webView.readingZoom, 1.6, accuracy: 0.001)
        XCTAssertEqual(pref.zoomLevel, 1.6, accuracy: 0.001)

        // Zoom out (-0.1)
        completed = false
        webView.stepReadingZoom(-0.1) { completed = $0 }
        XCTAssertEqual(webView.scripts.last, "window.stepReadingZoom?.(-0.1)")
        webView.replies.last??(NSNumber(value: 1.5), nil)
        XCTAssertTrue(completed)
        XCTAssertEqual(webView.readingZoom, 1.5, accuracy: 0.001)
        XCTAssertEqual(pref.zoomLevel, 1.5, accuracy: 0.001)

        // Reset (nil delta -> null) restores 1.0 even from non-default 1.5!
        completed = false
        webView.stepReadingZoom(nil) { completed = $0 }
        XCTAssertEqual(webView.scripts.last, "window.stepReadingZoom?.(null)")
        webView.replies.last??(NSNumber(value: 1.0), nil)
        XCTAssertTrue(completed)
        XCTAssertEqual(webView.readingZoom, 1.0, accuracy: 0.001)
        XCTAssertEqual(pref.zoomLevel, 1.0, accuracy: 0.001)
    }

    func testReadingZoomClampsBoundsAndIgnoresNonFiniteValues() {
        let webView = RecordingMagnifyingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.readingZoom = 3.5
        XCTAssertEqual(webView.readingZoom, 3.0, accuracy: 0.001)
        webView.readingZoom = 0.1
        XCTAssertEqual(webView.readingZoom, 0.5, accuracy: 0.001)
        webView.readingZoom = 1.75
        webView.readingZoom = .nan
        XCTAssertEqual(webView.readingZoom, 1.75, accuracy: 0.001)
        webView.readingZoom = .infinity
        XCTAssertEqual(webView.readingZoom, 1.75, accuracy: 0.001)
        XCTAssertEqual(webView.pageZoom, 1.0, accuracy: 0.001)
        XCTAssertEqual(webView.magnification, 1.0, accuracy: 0.001)
        XCTAssertFalse(webView.allowsMagnification)
    }

    // MARK: - Scroll-Wheel & Pinch Gesture Policies (production NativeMagnifyingWebView methods)

    func testScrollWheelZoomFilterRejectsInertiaCancelledAndUnmodifiedEvents() {
        XCTAssertFalse(NativeMagnifyingWebView.shouldApplyScrollWheelZoom(modifierFlags: [.command], phase: .mayBegin, momentumPhase: []))
        XCTAssertFalse(NativeMagnifyingWebView.shouldApplyScrollWheelZoom(modifierFlags: [.command], phase: .cancelled, momentumPhase: []))
        XCTAssertFalse(NativeMagnifyingWebView.shouldApplyScrollWheelZoom(modifierFlags: [.command], phase: .changed, momentumPhase: .changed))
        XCTAssertFalse(NativeMagnifyingWebView.shouldApplyScrollWheelZoom(modifierFlags: [], phase: .changed, momentumPhase: []))
        XCTAssertTrue(NativeMagnifyingWebView.shouldApplyScrollWheelZoom(modifierFlags: [.command], phase: .changed, momentumPhase: []))
    }

    func testTargetMagnificationScalesAndClampsUsingProductionMethod() {
        XCTAssertEqual(NativeMagnifyingWebView.targetMagnification(current: 1.0, delta: 0.5), 1.5, accuracy: 0.001)
        XCTAssertEqual(NativeMagnifyingWebView.targetMagnification(current: 1.0, delta: -0.3), 0.7, accuracy: 0.001)
        XCTAssertEqual(NativeMagnifyingWebView.targetMagnification(current: 2.5, delta: 1.0), 3.0, accuracy: 0.001)
        XCTAssertEqual(NativeMagnifyingWebView.targetMagnification(current: 0.6, delta: -1.0), 0.5, accuracy: 0.001)
        XCTAssertEqual(NativeMagnifyingWebView.targetMagnification(current: 1.5, delta: 0.0), 1.5, accuracy: 0.001)
        XCTAssertEqual(NativeMagnifyingWebView.targetMagnification(current: 0.5, delta: 1.0), 1.0, accuracy: 0.001)
    }

    // MARK: - Keyboard Equivalent & Notification Wiring

    func testPerformKeyEquivalentRoutesRealZoomShortcuts() throws {
        let webView = RecordingMagnifyingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let zoomIn = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil, characters: "=", charactersIgnoringModifiers: "=", isARepeat: false, keyCode: 24))
        let zoomOut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil, characters: "-", charactersIgnoringModifiers: "-", isARepeat: false, keyCode: 27))
        let reset = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil, characters: "0", charactersIgnoringModifiers: "0", isARepeat: false, keyCode: 29))

        XCTAssertTrue(webView.performKeyEquivalent(with: zoomIn))
        XCTAssertEqual(webView.scripts.last, "window.stepReadingZoom?.(0.1)")
        XCTAssertTrue(webView.performKeyEquivalent(with: zoomOut))
        XCTAssertEqual(webView.scripts.last, "window.stepReadingZoom?.(-0.1)")
        XCTAssertTrue(webView.performKeyEquivalent(with: reset))
        XCTAssertEqual(webView.scripts.last, "window.stepReadingZoom?.(null)")
    }

    private final class AlwaysKeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    func testZoomNotificationNames_allThreeAreDistinct() {
        let names = [
            Notification.Name.zoomIn,
            Notification.Name.zoomOut,
            Notification.Name.resetZoom,
        ]
        XCTAssertEqual(Set(names.map(\.rawValue)).count, 3, "All three zoom notifications must have distinct raw values")
        XCTAssertEqual(Notification.Name.zoomIn.rawValue, "zoomIn")
        XCTAssertEqual(Notification.Name.zoomOut.rawValue, "zoomOut")
        XCTAssertEqual(Notification.Name.resetZoom.rawValue, "resetZoom")
    }

    func testMenuActionShortcutNotificationAndCoordinatorZoomDirectionMatchAsTuples() throws {
        // B8-30: Drive each menu action's shortcut, posted notification, and real MarkdownWebView.Coordinator
        // handler as a coupled tuple so swapping or aliasing any command fails deterministically.
        let (pref, cleanup) = try makeIsolatedPreferences(zoom: 1.5)
        defer { cleanup() }
        let isolation = try TestEnvironmentIsolationGuard(label: "app-zoom-wiring")
        defer { isolation.tearDown() }

        let parent = MarkdownWebView(
            content: "# Zoom",
            fileURL: nil,
            appearanceMode: .light,
            viewMode: .preview
        )
        let coordinator = parent.makeCoordinator()
        let webView = RecordingMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        webView.appearancePreferences = pref
        let window = AlwaysKeyWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = webView
        coordinator.currentWebView = webView
        defer {
            coordinator.currentWebView = nil
            window.contentView = nil
            window.close()
        }

        let cases: [(action: NativeMagnifyingWebView.ZoomKeyAction, shortcut: Character, notification: Notification.Name, expectedScript: String)] = [
            (.reset, "0", .resetZoom, "window.stepReadingZoom?.(null)"),
            (.zoomIn, "=", .zoomIn, "window.stepReadingZoom?.(0.1)"),
            (.zoomOut, "-", .zoomOut, "window.stepReadingZoom?.(-0.1)"),
        ]

        XCTAssertEqual(NativeMagnifyingWebView.ZoomKeyAction.menuOrder, [.reset, .zoomIn, .zoomOut])

        for item in cases {
            XCTAssertEqual(item.action.shortcutCharacter, item.shortcut)
            XCTAssertEqual(item.action.notificationName, item.notification)
            XCTAssertEqual(
                NativeMagnifyingWebView.zoomKeyAction(for: [.command], charactersIgnoringModifiers: String(item.shortcut)),
                item.action,
                "Shortcut '\(item.shortcut)' must map to \(item.action)"
            )

            var observedNames: [Notification.Name] = []
            let token = NotificationCenter.default.addObserver(
                forName: item.notification,
                object: nil,
                queue: nil
            ) { note in
                observedNames.append(note.name)
            }
            defer { NotificationCenter.default.removeObserver(token) }

            webView.scripts.removeAll()
            item.action.postNotification(to: .default)
            XCTAssertEqual(observedNames, [item.notification], "Menu action \(item.action) must post \(item.notification.rawValue)")
            XCTAssertEqual(webView.scripts, [item.expectedScript], "Coordinator must dispatch \(item.expectedScript) for \(item.action)")
        }

        // Confirm MarkdownApp binds its menu directly from ZoomKeyAction.menuOrder with matching shortcut + postNotification().
        let source = try String(
            contentsOf: projectRoot().appendingPathComponent("Sources/Markdown/MarkdownApp.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("ForEach(NativeMagnifyingWebView.ZoomKeyAction.menuOrder"))
        XCTAssertTrue(source.contains("action.postNotification(target: target)"))
        XCTAssertTrue(source.contains(".keyboardShortcut(KeyEquivalent(action.shortcutCharacter), modifiers: .command)"))
    }

    @MainActor
    func testQuickLookKeyEventMonitorIsRemovedOnDeinit() throws {
        // B5-41: Prove behaviorally that PreviewViewController.deinit removes the exact installed
        // keyDown monitor handle even when viewWillDisappear was never called (not a whole-file grep).
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("app-zoom-deinit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "com.fluxmarkdown.test.appzoom.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: dir.appendingPathComponent("prefs.plist")),
            localStore: defaults,
            migrateFromAppGroup: false,
            history: nil
        )
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        let prevPrefs = PreviewViewController.defaultAppearancePreferencesProvider
        let prevBoot = PreviewViewController.localizationBootstrapper
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
        defer {
            PreviewViewController.defaultAppearancePreferencesProvider = prevPrefs
            PreviewViewController.localizationBootstrapper = prevBoot
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        final class FakeMonitorToken {}
        let token = FakeMonitorToken()
        var installCount = 0
        var removedTokens: [ObjectIdentifier] = []

        weak var weakController: PreviewViewController?
        autoreleasepool {
            let controller = PreviewViewController()
            weakController = controller
            controller.eventMonitorInstaller = { _, _ in
                installCount += 1
                return token
            }
            controller.eventMonitorRemover = { handle in
                removedTokens.append(ObjectIdentifier(handle as AnyObject))
            }
            _ = controller.view
            // Deliberately DO NOT call viewWillDisappear(): deinit alone must remove the monitor.
            XCTAssertEqual(installCount, 1)
            XCTAssertTrue(removedTokens.isEmpty)
        }

        let deadline = Date().addingTimeInterval(1.5)
        while weakController != nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNil(weakController, "PreviewViewController should deallocate cleanly")
        XCTAssertEqual(removedTokens, [ObjectIdentifier(token)], "deinit must remove the exact installed monitor handle once")
    }
}

private func projectRoot() -> URL {
    URL(fileURLWithPath: #file)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}
