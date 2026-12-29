import XCTest
import AppKit
final class QuickLookFollowStateTests: XCTestCase {
    func testStopRestoresNormalBudget() {
        var state = QuickLookFollowState(); state.start()
        XCTAssertEqual(state.interval, 0.5)
        state.stop()
        XCTAssertEqual(state.interval, 2)
        state.reset(); XCTAssertFalse(state.enabled)
    }
    func testMetadataAndReadFailureShareBoundedRecovery() {
        var state = QuickLookFollowState(); state.start()
        XCTAssertFalse(state.failedAttempt()); XCTAssertFalse(state.failedAttempt())
        XCTAssertTrue(state.failedAttempt()); XCTAssertFalse(state.enabled)
        XCTAssertTrue(state.suspended); XCTAssertEqual(state.interval, 2)
        XCTAssertFalse(state.failedAttempt())
        state.succeeded(); XCTAssertFalse(state.suspended)
        state.start(); XCTAssertFalse(state.failedAttempt())
    }
    func testDisplayedRevisionRearmsWaitingNoticeForSamePausedSession() {
        var state = QuickLookFollowState()
        state.start()
        state.paused = true
        let session = state.session
        XCTAssertTrue(state.markLinesWaiting(in: session))
        XCTAssertFalse(state.markLinesWaiting(in: session))
        state.previewDidRender()
        XCTAssertTrue(state.paused)
        XCTAssertTrue(state.markLinesWaiting(in: session))
    }

    func testStaleRevisionResultCannotUpdateNewPausedSession() {
        var state = QuickLookFollowState()
        state.start()
        state.paused = true
        let session = state.session
        state.stop()
        state.start()
        state.paused = true
        XCTAssertFalse(state.markLinesWaiting(in: session))
        XCTAssertTrue(state.markLinesWaiting(in: state.session))
    }

    func testClickResumesPausedFollowAndDoubleClickStops() {
        var state = QuickLookFollowState()
        XCTAssertEqual(state.buttonLook, .off)
        XCTAssertEqual(state.buttonClick(clickCount: 1), .start)
        state.start()
        XCTAssertEqual(state.buttonLook, .following)
        XCTAssertEqual(state.buttonClick(clickCount: 1), .stop)
        state.paused = true
        XCTAssertEqual(state.buttonLook, .paused)
        XCTAssertEqual(state.buttonClick(clickCount: 1), .resume)
        XCTAssertEqual(state.buttonClick(clickCount: 2), .stop, "A double click stops a paused Follow")
        XCTAssertTrue(state.markLinesWaiting(in: state.session))
        state.start()
        XCTAssertFalse(state.linesWaiting); XCTAssertFalse(state.paused)
        state.paused = true; XCTAssertTrue(state.markLinesWaiting(in: state.session))
        state.stop()
        XCTAssertEqual(state.buttonLook, .off); XCTAssertFalse(state.linesWaiting)
    }
}

final class QuickLookFollowButtonTests: XCTestCase {
    private var tempDir: URL?
    private var suiteName: String?
    private var previousPrefsProvider: (() -> AppearancePreference)?
    private var previousBootstrapper: ((String) -> Void)?

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-follow-btn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "com.fluxmarkdown.test.qlfollowbtn.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: dir.appendingPathComponent("prefs.plist")),
            localStore: defaults,
            migrateFromAppGroup: false,
            history: nil
        )
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        tempDir = dir
        suiteName = suite
        previousPrefsProvider = PreviewViewController.defaultAppearancePreferencesProvider
        previousBootstrapper = PreviewViewController.localizationBootstrapper
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
    }

    override func tearDownWithError() throws {
        if let prev = previousPrefsProvider { PreviewViewController.defaultAppearancePreferencesProvider = prev }
        if let prevBoot = previousBootstrapper { PreviewViewController.localizationBootstrapper = prevBoot }
        if let suite = suiteName { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        if let dir = tempDir { try? FileManager.default.removeItem(at: dir) }
        try super.tearDownWithError()
    }

    func testFollowButtonStaysPressedAndReleasesWhenStopped() {
        let controller = PreviewViewController()
        controller.currentURL = URL(fileURLWithPath: "/private/tmp/flux-follow-button-test.md")
        controller.loadView()
        controller.viewDidLoad()
        defer { controller.viewWillDisappear() }
        let button = controller.view.subviews.compactMap { $0 as? CircularToolbarButton }
            .first { $0.accessibilityLabel() == "Follow Changes" }
        XCTAssertNotNil(button)
        XCTAssertEqual(button?.state, .off)
        button?.performClick(nil)
        XCTAssertEqual(button?.state, .on)
        button?.performClick(nil)
        XCTAssertEqual(button?.state, .off)
    }
    func testPausedIconHasADistinctSymbolWithoutPaletteSupport() {
        let paused = FollowButtonIcon.systemName(for: .paused)
        XCTAssertNotEqual(paused, FollowButtonIcon.systemName(for: .off))
        XCTAssertNotNil(NSImage(systemSymbolName: paused, accessibilityDescription: nil))
    }

    func testPausedIconDrawsOrangeOnAnOffCircularButton() {
        guard #available(macOS 12.0, *) else { return } // palette symbols need macOS 12
        func orangePixels(_ image: NSImage?) -> Int {
            let button = NSButton(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
            button.setButtonType(.momentaryPushIn); button.bezelStyle = .circular; button.isBordered = true
            button.imagePosition = .imageOnly; button.appearance = NSAppearance(named: .aqua)
            button.image = image; button.contentTintColor = .systemOrange; button.state = .off
            guard let rep = button.bitmapImageRepForCachingDisplay(in: button.bounds) else { return 0 }
            button.cacheDisplay(in: button.bounds, to: rep)
            var count = 0
            for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else { continue }
                if c.redComponent > 0.8, c.greenComponent > 0.35, c.greenComponent < 0.75, c.blueComponent < 0.3 { count += 1 }
            }}
            return count
        }
        let symbol = NSImage(systemSymbolName: "arrow.down.to.line", accessibilityDescription: nil)
        // Pixel counts depend on the screen scale (CI runners draw at 1x), so compare
        // with the same symbol drawn from the tint alone instead of a fixed count.
        XCTAssertGreaterThan(orangePixels(FollowButtonIcon.paused(symbol)), orangePixels(symbol))
    }
}

final class QuickLookEarlyCleanupTests: XCTestCase {
    func testEarlyAndRepeatedDisappearanceWithoutWebViewIsSafe() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-early-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "com.fluxmarkdown.test.qlearly.\(UUID().uuidString)"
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
        let controller = PreviewViewController()
        controller.loadView() // Reproduces the captured test-run crash before renderer creation.
        controller.currentURL = URL(fileURLWithPath: "/private/tmp/early-cleanup.md")
        XCTAssertNil(controller.webView)
        controller.viewWillDisappear()
        controller.viewWillDisappear()
        XCTAssertNil(controller.webView)
    }
}
