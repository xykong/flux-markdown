import XCTest

@MainActor
final class WindowSizePersistenceTests: XCTestCase {

    // MARK: - Host App Window Frame Tests

    func testHostWindowFrameParsing_AcceptsIntegerValuesFromDefaultsCli() {
        let frame = AppearancePreference.hostWindowFrame(from: ["x": 180, "y": 162, "w": 1_040, "h": 680])

        XCTAssertEqual(frame, CGRect(x: 180, y: 162, width: 1_040, height: 680))
    }

    func testHostWindowFrameParsing_AcceptsStringValuesFromDefaultsCli() {
        let frame = AppearancePreference.hostWindowFrame(from: ["x": "180.0", "y": "162.0", "w": "1040.0", "h": "680.0"])

        XCTAssertEqual(frame, CGRect(x: 180, y: 162, width: 1_040, height: 680))
    }

    func testHostDefaultFrame_UsesCurrentWidthAndEightyPercentVisibleHeight() {
        let visibleFrame = CGRect(x: 100, y: 50, width: 1440, height: 900)
        let currentFrame = CGRect(x: 0, y: 0, width: 1000, height: 480)

        let defaultFrame = WindowAccessor.defaultDocumentFrame(
            currentFrame: currentFrame,
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(defaultFrame.width, 1000, "Default width should preserve current SwiftUI/window width")
        XCTAssertEqual(defaultFrame.height, 720, "Default height should leave 15% top and 5% bottom margins")
        XCTAssertEqual(defaultFrame.minY, 95, "Default y should leave a 5% bottom margin")
        XCTAssertEqual(defaultFrame.maxY, 815, "Default maxY should leave a 15% top margin")
        XCTAssertEqual(defaultFrame.midX, visibleFrame.midX, "Default frame should stay horizontally centered")
    }

    func testHostDefaultFrame_ClampsCurrentWidthToVisibleFrameWithoutChangingPolicy() {
        let visibleFrame = CGRect(x: -1200, y: 0, width: 900, height: 1000)
        let currentFrame = CGRect(x: 0, y: 0, width: 1200, height: 500)

        let defaultFrame = WindowAccessor.defaultDocumentFrame(
            currentFrame: currentFrame,
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(defaultFrame.width, 900, "Default frame should not exceed the target screen width")
        XCTAssertEqual(defaultFrame.height, 800)
        XCTAssertEqual(defaultFrame.minX, visibleFrame.minX)
        XCTAssertEqual(defaultFrame.minY, 50)
    }

    func testHostFrameValidation_RejectsTinyAndNonFiniteFrames() {
        let invalidFrames = [
            CGRect(x: 0, y: 0, width: 203, height: 269),
            CGRect(x: 0, y: 0, width: 1000, height: 199),
            CGRect(x: 0, y: 0, width: 319, height: 800),
            CGRect(x: 0, y: 0, width: CGFloat.nan, height: 800),
            CGRect.null
        ]

        for frame in invalidFrames {
            XCTAssertFalse(
                WindowAccessor.isFrameValidForRestore(frame),
                "Frame \(frame) should be rejected for host window restore"
            )
        }
    }

    func testHostFrameValidation_AcceptsReasonableFrames() {
        let validFrame = CGRect(x: 120, y: 80, width: 1000, height: 720)

        XCTAssertTrue(WindowAccessor.isFrameValidForRestore(validFrame))
    }

    func testHostFrameRestorable_RejectsFramesOutsideCurrentScreens() {
        let savedFrame = CGRect(x: 2_000, y: 2_000, width: 1_000, height: 720)
        let currentScreens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]

        XCTAssertFalse(
            WindowAccessor.isFrameRestorable(savedFrame, visibleFrames: currentScreens),
            "Saved frames from a disconnected monitor should be ignored and replaced with a default frame"
        )
    }

    func testHostFrameRestorable_RejectsNonIntersectingFramesInsteadOfTreatingNullIntersectionAsUsable() {
        let savedFrame = CGRect(x: 180, y: 162, width: 1_040, height: 680)
        let visibleFrames = [CGRect(x: 0, y: 0, width: 1_512, height: 130)]

        XCTAssertFalse(
            WindowAccessor.isFrameRestorable(savedFrame, visibleFrames: visibleFrames),
            "Null intersections report infinite dimensions on CGRect; they must not make a disconnected frame look restorable"
        )
    }

    func testHostFrameRestorable_AcceptsFramesWithUsableVisibleIntersection() {
        let savedFrame = CGRect(x: 1_100, y: 100, width: 1_000, height: 720)
        let currentScreens = [CGRect(x: 0, y: 0, width: 1_512, height: 949)]

        XCTAssertTrue(
            WindowAccessor.isFrameRestorable(savedFrame, visibleFrames: currentScreens),
            "A saved frame should restore when at least the minimum usable area is visible"
        )
    }

    func testInitialDocumentContentSize_UsesSavedRestorableFrameBeforeWindowAttach() {
        let savedFrame = CGRect(x: 180, y: 162, width: 1_040, height: 680)
        let visibleFrames = [CGRect(x: 0, y: 0, width: 1_512, height: 949)]

        let initialSize = WindowAccessor.initialDocumentContentSize(
            savedFrame: savedFrame,
            visibleFrames: visibleFrames
        )

        XCTAssertEqual(initialSize, WindowAccessor.contentSize(forWindowFrame: savedFrame))
        XCTAssertLessThan(initialSize.height, savedFrame.height)
    }

    func testInitialDocumentContentSize_FallsBackWhenSavedFrameIsOffscreen() {
        let savedFrame = CGRect(x: 3_000, y: 3_000, width: 1_040, height: 680)
        let visibleFrames = [CGRect(x: 0, y: 0, width: 1_512, height: 949)]

        let initialSize = WindowAccessor.initialDocumentContentSize(
            savedFrame: savedFrame,
            visibleFrames: visibleFrames
        )

        XCTAssertEqual(initialSize, CGSize(width: 1_000, height: 800))
    }

    func testHostFrameApplication_ReappliesDefaultWhenLaterWindowSizingOverwritesInitialFrame() {
        let visibleFrame = CGRect(x: 1_512, y: -98, width: 1_920, height: 1_080)
        let initialSwiftUIFrame = CGRect(x: 1_944, y: 397, width: 900, height: 450)
        let expectedDefaultFrame = WindowAccessor.defaultDocumentFrame(
            currentFrame: initialSwiftUIFrame,
            visibleFrame: visibleFrame
        )

        let actions = WindowAccessor.defaultFrameApplications(
            currentFrame: initialSwiftUIFrame,
            targetFrame: expectedDefaultFrame,
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(actions.count, 3, "SwiftUI can overwrite early document frame passes; schedule bounded reapplies")
        XCTAssertEqual(actions[0].delay, 0)
        XCTAssertEqual(actions[0].frame, expectedDefaultFrame)
        XCTAssertEqual(actions[1].delay, 0.20)
        XCTAssertEqual(actions[1].frame, expectedDefaultFrame)
        XCTAssertEqual(actions[2].delay, 0.80)
        XCTAssertEqual(actions[2].frame, expectedDefaultFrame)
    }

    func testHostFrameApplication_DelayedReapplyKeepsTargetWhenStartupFrameDrifts() {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_512, height: 949)
        let initialSwiftUIFrame = CGRect(x: 306, y: 298, width: 900, height: 450)
        let expectedDefaultFrame = WindowAccessor.defaultDocumentFrame(
            currentFrame: initialSwiftUIFrame,
            visibleFrame: visibleFrame
        )

        let actions = WindowAccessor.defaultFrameApplications(
            currentFrame: initialSwiftUIFrame,
            targetFrame: expectedDefaultFrame,
            visibleFrame: visibleFrame
        )

        let delayedActions = actions.dropFirst()
        XCTAssertFalse(delayedActions.isEmpty)
        for action in delayedActions {
            XCTAssertEqual(
                action.frame,
                expectedDefaultFrame,
                "Delayed startup reapplies should keep targeting the chosen startup frame even if SwiftUI applies another transient size"
            )
        }
    }

    func testHostFrameApplication_DoesNotLoopWhenWindowAlreadyMatchesTarget() {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_512, height: 949)
        let targetFrame = CGRect(x: 306, y: 47.45, width: 900, height: 759.2)

        let actions = WindowAccessor.defaultFrameApplications(
            currentFrame: targetFrame,
            targetFrame: targetFrame,
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions[0].delay, 0)
        XCTAssertEqual(actions[0].frame, targetFrame)
    }

    func testHostFrameApplication_CancelsDelayedReapplyAfterWindowEntersFullScreen() {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_512, height: 949)
        let restoredWindowFrame = CGRect(x: 256, y: 120, width: 1_000, height: 720)
        let fullScreenFrame = CGRect(x: 0, y: 0, width: 1_512, height: 982)
        let window = NSWindow(
            contentRect: CGRect(x: 300, y: 180, width: 900, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        var isFullScreenContext = false

        WindowAccessor.applyFrameApplications(
            to: window,
            targetFrame: restoredWindowFrame,
            visibleFrames: [visibleFrame],
            fullScreenContextProvider: { _ in isFullScreenContext }
        )
        XCTAssertEqual(window.frame, restoredWindowFrame)

        isFullScreenContext = true
        window.setFrame(fullScreenFrame, display: false)

        let delayedRestoresFinished = expectation(description: "Both delayed startup frame restores have fired")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95) {
            XCTAssertEqual(
                window.frame,
                fullScreenFrame,
                "A delayed windowed-frame restore must not resize a document after it enters full screen"
            )
            delayedRestoresFinished.fulfill()
        }
        wait(for: [delayedRestoresFinished], timeout: 1.5)
    }

    func testHostWindowFrameSave_IgnoresUntitledAccessoryWindows() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 450), styleMask: [], backing: .buffered, defer: false)

        XCTAssertFalse(
            WindowAccessor.shouldSaveFrame(for: window),
            "Hidden accessory windows created during document launch should not overwrite the persisted document frame"
        )
    }

    func testHostWindowFrameSave_AcceptsDocumentWindows() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 450), styleMask: [], backing: .buffered, defer: false)
        window.representedURL = URL(fileURLWithPath: "/tmp/README.md")

        XCTAssertTrue(WindowAccessor.shouldSaveFrame(for: window))
    }

    func testHostFullScreenContext_DetectsWindowAndTabbedWindowStyleMasks() {
        XCTAssertTrue(
            WindowAccessor.isInFullScreenContext(
                styleMask: [.titled, .fullScreen],
                tabbedWindowStyleMasks: []
            )
        )
        XCTAssertTrue(
            WindowAccessor.isInFullScreenContext(
                styleMask: [.titled],
                tabbedWindowStyleMasks: [[.titled], [.titled, .fullScreen]]
            ),
            "A newly opened tab must inherit the full-screen context before delayed frame restoration runs"
        )
    }

    func testHostFullScreenContext_AcceptsWindowedDocumentGroup() {
        XCTAssertFalse(
            WindowAccessor.isInFullScreenContext(
                styleMask: [.titled, .resizable],
                tabbedWindowStyleMasks: [[.titled, .resizable]]
            )
        )
    }

    func testHostWindowFrameSave_RejectsFullScreenDocumentWindows() {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1_512, height: 949),
            styleMask: [.titled, .resizable, .fullScreen],
            backing: .buffered,
            defer: false
        )
        window.representedURL = URL(fileURLWithPath: "/tmp/README.md")

        XCTAssertFalse(
            WindowAccessor.shouldSaveFrame(for: window),
            "Full-screen geometry must not overwrite the persisted windowed frame"
        )
    }

    func testHostWindowFrameSave_RejectsFullScreenTransitionFrames() {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1_200, height: 800),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.representedURL = URL(fileURLWithPath: "/tmp/README.md")

        XCTAssertFalse(
            WindowAccessor.shouldSaveFrame(
                for: window,
                isFullScreenTransitionInProgress: true
            ),
            "Transient geometry during full-screen entry or exit must not be persisted"
        )
    }

    // MARK: - Size Validation Tests

    func testSizeValidation_RejectsTinySizes() {
        // Sizes that should be rejected as "near-minimum accidental sizes"
        let tinySizes = [
            CGSize(width: 203, height: 269),  // From user log
            CGSize(width: 200, height: 200),  // Current threshold
            CGSize(width: 150, height: 150),  // Below threshold
            CGSize(width: 100, height: 300),  // One dimension below
            CGSize(width: 400, height: 100),  // Other dimension below
        ]

        for size in tinySizes {
            XCTAssertFalse(
                PreviewViewController.isSizeValidForPersistence(size),
                "Size \(size.width)x\(size.height) should be rejected as too small"
            )
        }
    }

    func testSizeValidation_AcceptsReasonableSizes() {
        // Sizes that should be accepted
        let validSizes = [
            CGSize(width: 320, height: 240),  // New minimum threshold
            CGSize(width: 360, height: 300),  // Alternative minimum
            CGSize(width: 800, height: 600),  // Typical size
            CGSize(width: 1200, height: 800), // Large size
        ]

        for size in validSizes {
            XCTAssertTrue(
                PreviewViewController.isSizeValidForPersistence(size),
                "Size \(size.width)x\(size.height) should be accepted as valid"
            )
        }
    }

    func testSizeValidation_ExactlyAtThreshold() {
        // Test boundary conditions
        let threshold = PreviewViewController.minimumPersistedWindowSize

        // At threshold should be valid
        XCTAssertTrue(
            PreviewViewController.isSizeValidForPersistence(threshold),
            "Size exactly at threshold \(threshold.width)x\(threshold.height) should be valid"
        )

        // Just below threshold should be invalid
        let justBelow = CGSize(width: threshold.width - 1, height: threshold.height - 1)
        XCTAssertFalse(
            PreviewViewController.isSizeValidForPersistence(justBelow),
            "Size just below threshold \(justBelow.width)x\(justBelow.height) should be invalid"
        )
    }

    // MARK: - Window Resize Intent Tests (B5-39: drive real PreviewViewController resize notifications)

    private func makeIsolatedPreviewControllerForResize(
        label: String
    ) throws -> (PreviewViewController, AppearancePreference, () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("win-resize-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "com.fluxmarkdown.test.winresize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: dir.appendingPathComponent("prefs.plist")),
            localStore: defaults,
            migrateFromAppGroup: false,
            history: nil
        )
        prefs.applyLocalLanguage = { _ in }
        prefs.applyObservedLanguage = { _ in }
        let prevProvider = PreviewViewController.defaultAppearancePreferencesProvider
        let prevBoot = PreviewViewController.localizationBootstrapper
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        PreviewViewController.localizationBootstrapper = { _ in }
        let controller = PreviewViewController()
        let cleanup = {
            controller.viewWillDisappear()
            PreviewViewController.defaultAppearancePreferencesProvider = prevProvider
            PreviewViewController.localizationBootstrapper = prevBoot
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        return (controller, prefs, cleanup)
    }

    func testWindowResizeIntent_OnlySavesWithMatchingStartAndEnd() throws {
        let (controller, prefs, cleanup) = try makeIsolatedPreviewControllerForResize(label: "match")
        defer { cleanup() }

        let initialSize = prefs.quickLookSize
        let window1 = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 740),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let window2 = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 660),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        defer { window1.orderOut(nil); window2.orderOut(nil) }

        window1.contentView = controller.view
        controller.enableResizeTrackingForTesting()
        controller.view.frame = NSRect(x: 0, y: 0, width: 920, height: 740)
        controller.viewDidLayout()

        // 1. End notification WITHOUT any prior start on window1 must NOT save.
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window1)
        XCTAssertEqual(prefs.quickLookSize, initialSize, "End without start must not persist quickLookSize")

        // 2. Start on foreign window2 followed by end on window1 must NOT save.
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window2)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window1)
        XCTAssertEqual(prefs.quickLookSize, initialSize, "Foreign window start must not arm window1 save")

        // 3. Matching start + end on window1 DOES persist the updated current size!
        controller.view.frame = NSRect(x: 0, y: 0, width: 980, height: 760)
        controller.viewDidLayout()
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window1)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window1)
        XCTAssertEqual(prefs.quickLookSize, CGSize(width: 980, height: 760), "Matching start + end on owned window must persist quickLookSize")
    }

    func testWindowResizeIntent_ResetsAfterMismatch() throws {
        let (controller, prefs, cleanup) = try makeIsolatedPreviewControllerForResize(label: "reset")
        defer { cleanup() }

        let window1 = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 940, height: 720),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let window2 = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 640),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        defer { window1.orderOut(nil); window2.orderOut(nil) }

        window1.contentView = controller.view
        controller.enableResizeTrackingForTesting()
        controller.view.frame = NSRect(x: 0, y: 0, width: 940, height: 720)
        controller.viewDidLayout()

        // Valid paired resize saves 940x720 AND resets sawLiveResizeStartForWindow to nil.
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window1)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window1)
        XCTAssertEqual(prefs.quickLookSize, CGSize(width: 940, height: 720))

        // Foreign window notifications and a subsequent unpaired end after programmatic resize must NOT overwrite 940x720!
        controller.view.frame = NSRect(x: 0, y: 0, width: 1080, height: 820)
        controller.viewDidLayout()
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window2)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window2)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window1)
        XCTAssertEqual(prefs.quickLookSize, CGSize(width: 940, height: 720), "Unpaired end event after reset must not save new size")
    }

    func testWindowResizeTracking_RejectsFullScreenTransition() {
        XCTAssertFalse(
            PreviewViewController.shouldTrackWindowSize(
                styleMask: [.titled, .resizable],
                isFullScreenTransitionInProgress: true
            )
        )
    }

    func testWindowResizeTracking_RejectsFullScreenWindow() {
        XCTAssertFalse(
            PreviewViewController.shouldTrackWindowSize(
                styleMask: [.titled, .resizable, .fullScreen],
                isFullScreenTransitionInProgress: false
            )
        )
    }

    func testWindowResizeTracking_AcceptsWindowedUserResize() {
        XCTAssertTrue(
            PreviewViewController.shouldTrackWindowSize(
                styleMask: [.titled, .resizable],
                isFullScreenTransitionInProgress: false
            )
        )
    }

    func testWindowResizeTracking_RejectsQuickLookRemoteFullScreenFrame() {
        XCTAssertFalse(
            PreviewViewController.shouldTrackWindowSize(
                styleMask: [.titled, .resizable],
                isFullScreenTransitionInProgress: false,
                windowFrame: CGRect(x: 0, y: 0, width: 1_512, height: 950),
                visibleScreenFrame: CGRect(x: 0, y: 0, width: 1_512, height: 949)
            ),
            "Quick Look's remote host does not expose fullScreen in its styleMask"
        )
    }

    func testWindowResizeTracking_AcceptsLargeWindowWithVisibleScreenMargins() {
        XCTAssertTrue(
            PreviewViewController.shouldTrackWindowSize(
                styleMask: [.titled, .resizable],
                isFullScreenTransitionInProgress: false,
                windowFrame: CGRect(x: 63, y: 56, width: 1_386, height: 837),
                visibleScreenFrame: CGRect(x: 0, y: 0, width: 1_512, height: 949)
            )
        )
    }

    // MARK: - Restore Clamp Tests

    func testRestoreClamp_IgnoresTinyPersistedSizes() {
        let tinySizes = [
            CGSize(width: 203, height: 269),
            CGSize(width: 200, height: 200),
            CGSize(width: 150, height: 300),
        ]

        for tinySize in tinySizes {
            let clampedSize = PreviewViewController.clampPersistedSizeForRestore(tinySize)

            // Should return nil to indicate "use default"
            XCTAssertNil(
                clampedSize,
                "Tiny persisted size \(tinySize.width)x\(tinySize.height) should be ignored (return nil)"
            )
        }
    }

    func testRestoreClamp_AcceptsValidPersistedSizes() {
        let validSizes = [
            CGSize(width: 320, height: 240),
            CGSize(width: 800, height: 600),
            CGSize(width: 1200, height: 800),
        ]

        for validSize in validSizes {
            let clampedSize = PreviewViewController.clampPersistedSizeForRestore(validSize)

            XCTAssertNotNil(clampedSize, "Valid size should not be nil")
            XCTAssertEqual(
                clampedSize?.width, validSize.width,
                "Valid size width should be unchanged"
            )
            XCTAssertEqual(
                clampedSize?.height, validSize.height,
                "Valid size height should be unchanged"
            )
        }
    }

    func testRestoreClamp_HandlesNilInput() {
        let result = PreviewViewController.clampPersistedSizeForRestore(nil)
        XCTAssertNil(result, "Nil input should return nil")
    }

    func testAutoClearInvalidPersistedSize_ShouldClearInvalidSize() {
        let invalidSizes = [
            CGSize(width: 203, height: 269),
            CGSize(width: 200, height: 200),
            CGSize(width: 150, height: 300),
        ]

        for invalidSize in invalidSizes {
            let shouldClear = PreviewViewController.shouldClearInvalidPersistedSize(invalidSize)
            XCTAssertTrue(
                shouldClear,
                "Invalid size \(invalidSize.width)x\(invalidSize.height) should be marked for clearing"
            )
        }
    }

    func testAutoClearInvalidPersistedSize_ShouldNotClearValidSize() {
        let validSizes = [
            CGSize(width: 320, height: 240),
            CGSize(width: 800, height: 600),
            CGSize(width: 1200, height: 800),
        ]

        for validSize in validSizes {
            let shouldClear = PreviewViewController.shouldClearInvalidPersistedSize(validSize)
            XCTAssertFalse(
                shouldClear,
                "Valid size \(validSize.width)x\(validSize.height) should NOT be marked for clearing"
            )
        }
    }

    func testAutoClearInvalidPersistedSize_ShouldNotClearNil() {
        let shouldClear = PreviewViewController.shouldClearInvalidPersistedSize(nil)
        XCTAssertFalse(shouldClear, "Nil size should NOT be marked for clearing")
    }

    // MARK: - Auto-Clear Integration Tests

    private func makeIsolatedPreferences() throws -> (AppearancePreference, () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowSizePersistenceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suiteName = "WindowSizePersistenceTests.\(UUID().uuidString)"
        let localDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let sharedStore = SharedPreferenceStore(fileURL: dir.appendingPathComponent("shared.plist"))
        let pref = AppearancePreference(sharedStore: sharedStore, localStore: localDefaults, migrateFromAppGroup: false, history: nil)
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        let previousProvider = PreviewViewController.defaultAppearancePreferencesProvider
        let previousBootstrapper = PreviewViewController.localizationBootstrapper
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
        return (pref, {
            PreviewViewController.defaultAppearancePreferencesProvider = previousProvider
            PreviewViewController.localizationBootstrapper = previousBootstrapper
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        })
    }

    func testAutoClearIntegration_InvalidPersistedSizeClearedOnViewControllerLoad() throws {
        let (preferences, cleanup) = try makeIsolatedPreferences()
        defer { cleanup() }

        let invalidSize = CGSize(width: 203, height: 269)
        preferences.quickLookSize = invalidSize

        XCTAssertEqual(
            preferences.quickLookSize,
            invalidSize,
            "Invalid size should be persisted before controller load"
        )

        let controller = PreviewViewController()
        controller.loadView()

        XCTAssertNil(
            preferences.quickLookSize,
            "Invalid persisted size should be auto-cleared to nil after controller load"
        )
    }

    func testAutoClearIntegration_ValidPersistedSizeNotClearedOnViewControllerLoad() throws {
        let (preferences, cleanup) = try makeIsolatedPreferences()
        defer { cleanup() }

        let validSize = CGSize(width: 800, height: 600)
        preferences.quickLookSize = validSize

        XCTAssertEqual(
            preferences.quickLookSize,
            validSize,
            "Valid size should be persisted before controller load"
        )

        let controller = PreviewViewController()
        controller.loadView()

        XCTAssertEqual(
            preferences.quickLookSize,
            validSize,
            "Valid persisted size should NOT be cleared after controller load"
        )
    }
}

extension WindowSizePersistenceTests {
    func testCrossScreenMoveRestoresPreMoveSizeAndKeepsDraggedOrigin() {
        let before = CGRect(x: 100, y: 100, width: 1200, height: 800)
        let systemAdjusted = CGRect(x: 2100, y: 120, width: 600, height: 400)
        let preserved = WindowAccessor.framePreservingSizeAcrossScreens(
            currentFrame: systemAdjusted,
            frameBeforeMove: before,
            previousScreenID: 1,
            currentScreenID: 2,
            isLiveResize: false,
            isFullScreen: false
        )
        XCTAssertEqual(preserved, CGRect(x: 2100, y: 120, width: 1200, height: 800))
    }

    func testCrossScreenPolicyDoesNotOverrideUserResizeOrSameScreenMove() {
        let before = CGRect(x: 100, y: 100, width: 1200, height: 800)
        XCTAssertNil(WindowAccessor.framePreservingSizeAcrossScreens(
            currentFrame: CGRect(x: 200, y: 100, width: 900, height: 700), frameBeforeMove: before,
            previousScreenID: 1, currentScreenID: 1, isLiveResize: false, isFullScreen: false))
        XCTAssertNil(WindowAccessor.framePreservingSizeAcrossScreens(
            currentFrame: CGRect(x: 200, y: 100, width: 900, height: 700), frameBeforeMove: before,
            previousScreenID: 1, currentScreenID: 2, isLiveResize: true, isFullScreen: false))
        XCTAssertNil(WindowAccessor.framePreservingSizeAcrossScreens(
            currentFrame: CGRect(x: 200, y: 100, width: 900, height: 700), frameBeforeMove: before,
            previousScreenID: 1, currentScreenID: 2, isLiveResize: false, isFullScreen: true))
    }

    func testMultiTabGroupDetectionAndDelayedFrameReapplyCancellation() {
        XCTAssertFalse(WindowAccessor.isInMultiTabGroup(tabbedWindowCount: 0))
        XCTAssertFalse(WindowAccessor.isInMultiTabGroup(tabbedWindowCount: 1))
        XCTAssertTrue(WindowAccessor.isInMultiTabGroup(tabbedWindowCount: 2))
        XCTAssertTrue(WindowAccessor.isInMultiTabGroup(tabbedWindowCount: 5))

        let visibleFrame = CGRect(x: 0, y: 0, width: 1_512, height: 949)
        let restoredFrame = CGRect(x: 256, y: 120, width: 1_000, height: 720)
        let userTabGroupFrame = CGRect(x: 120, y: 80, width: 1_240, height: 820)
        let window = NSWindow(
            contentRect: CGRect(x: 300, y: 180, width: 900, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        var joinedMultiTabGroup = false

        WindowAccessor.applyFrameApplications(
            to: window,
            targetFrame: restoredFrame,
            visibleFrames: [visibleFrame],
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in joinedMultiTabGroup }
        )
        XCTAssertEqual(window.frame, restoredFrame)

        joinedMultiTabGroup = true
        window.setFrame(userTabGroupFrame, display: false)

        let settled = expectation(description: "Delayed startup frame reapplies respect multi-tab group")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95) {
            XCTAssertEqual(
                window.frame,
                userTabGroupFrame,
                "A delayed frame restore must not yank an existing multi-tab window back to an older frame"
            )
            settled.fulfill()
        }
        wait(for: [settled], timeout: 1.5)
    }
}
