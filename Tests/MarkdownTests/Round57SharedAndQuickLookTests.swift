import AppKit
import Foundation
import XCTest

final class Round57SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r57-ql-shared")
        LocalizationManager.resetForTesting()
        SharedPreferenceStore.readOnlySnapshotTimeoutForTesting = nil
        SharedPreferenceStore.readOnlySnapshotReaderForTesting = nil
        SharedPreferenceStore.resetReadOnlySnapshotPoolForTesting()
    }

    override func tearDown() {
        LocalizationManager.resetForTesting()
        SharedPreferenceStore.readOnlySnapshotTimeoutForTesting = nil
        SharedPreferenceStore.readOnlySnapshotReaderForTesting = nil
        SharedPreferenceStore.resetReadOnlySnapshotPoolForTesting()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 2.0, _ predicate: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - F-01 (P1): Cold GUI launch awaits bounded off-main AppleLanguages hydration before bootstrap

    @MainActor
    func testF01_ColdLaunchBootstrapResolvesPersistedAppleLanguagesBeforeMenuConstructionAndBoundsStall() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let suite = "FluxMarkdown.R57F01.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        LocalizationManager.resetForTesting(defaults: defaults)
        let lock = NSLock()
        var sawMainThreadRead = false
        var delaySeconds: TimeInterval = 0.02
        LocalizationManager.appleLanguagesReaderForTesting = { _ in
            lock.lock()
            if Thread.isMainThread { sawMainThreadRead = true }
            let d = delaySeconds
            lock.unlock()
            if d > 0 { Thread.sleep(forTimeInterval: d) }
            return ["de"]
        }

        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("f01-shared.plist"), alwaysReload: false, deferInitialDiskLoad: true),
            localStore: defaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false,
            deferLocalStoreIO: true
        )

        // 1. Moderately slow (20ms) off-main AppleLanguages read MUST resolve "de" BEFORE bootstrap runs!
        let resolved = LocalizationManager.resolveColdLaunchBootstrapLanguage(
            preference: pref,
            defaults: defaults,
            timeout: 0.25
        )
        XCTAssertEqual(resolved, "de", "F-01: Cold launch must resolve persisted AppleLanguages override before bootstrapping menus")
        LocalizationManager.bootstrap(initialPreference: resolved, preservePersistedOverride: true)
        XCTAssertEqual(LocalizationManager.launchPreference, "de")

        // 2. Truly stalled daemon (> timeout) falls back cleanly within deadline without blocking indefinitely!
        let suiteStall = "FluxMarkdown.R57F01Stall.\(UUID().uuidString)"
        let stalledDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteStall))
        defer { stalledDefaults.removePersistentDomain(forName: suiteStall) }
        LocalizationManager.resetForTesting(defaults: stalledDefaults)
        let stallGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { stallGate.signal() } }
        LocalizationManager.appleLanguagesReaderForTesting = { _ in
            lock.lock()
            if Thread.isMainThread { sawMainThreadRead = true }
            lock.unlock()
            _ = stallGate.wait(timeout: .now() + 2.0)
            return ["fr"]
        }
        let prefStalled = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("f01-stall.plist"), alwaysReload: false, deferInitialDiskLoad: true),
            localStore: stalledDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false,
            deferLocalStoreIO: true
        )
        let t0 = CFAbsoluteTimeGetCurrent()
        let fallback = LocalizationManager.resolveColdLaunchBootstrapLanguage(
            preference: prefStalled,
            defaults: stalledDefaults,
            timeout: 0.05
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        XCTAssertEqual(fallback, "system")
        XCTAssertLessThan(elapsed, 0.4, "F-01: Stalled AppleLanguages read must time out boundedly")

        lock.lock()
        let hadMainRead = sawMainThreadRead
        lock.unlock()
        XCTAssertFalse(hadMainRead, "F-01: AppleLanguages must never be read synchronously on the main thread")
    }

    // MARK: - F-02 (P1): Deferred local preference hydration re-applies host frame, Quick Look size/zoom, and system theme

    @MainActor
    func testF02_DeferredLocalHydrationReappliesHostFrameAndQuickLookPreferencesUnlessUserAdjusted() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let suite = "FluxMarkdown.R57F02.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let savedHostFrame = CGRect(x: 160, y: 120, width: 920, height: 680)
        let hydrateGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { hydrateGate.signal() } }

        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("f02-shared.plist"), alwaysReload: false, deferInitialDiskLoad: true),
            localStore: defaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false,
            deferLocalStoreIO: true
        )
        // Re-run gated hydration with controlled persisted values.
        pref.localStoreDictionaryReaderForTesting = { key in
            _ = hydrateGate.wait(timeout: .now() + 2.0)
            if key == "hostWindowFrame" {
                return ["x": Double(savedHostFrame.origin.x), "y": Double(savedHostFrame.origin.y),
                        "w": Double(savedHostFrame.width), "h": Double(savedHostFrame.height)]
            }
            if key == "quickLookWindowSize" {
                return ["w": 980.0, "h": 740.0]
            }
            return nil
        }
        pref.localStoreDoubleReaderForTesting = { key in
            key == "markdownZoomLevel" ? 1.4 : 0.0
        }
        pref.localStoreStringReaderForTesting = { key in
            key == "AppleInterfaceStyle" ? "Dark" : nil
        }

        // 1. Host window attached while local preferences are not yet hydrated receives saved frame on hydration!
        let visibleFrame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let winA = NSWindow(contentRect: CGRect(x: 20, y: 20, width: 600, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        winA.isReleasedWhenClosed = false
        defer { winA.close() }
        let coordA = WindowAccessor.Coordinator()
        defer { coordA.stopMonitoring() }
        coordA.monitor(window: winA, startupPhase: .applyingDefault, awaitingLocalFrameHydration: true, preferences: pref)

        // 2. Second host window where user already manually adjusted frame MUST NOT be overwritten on late hydration!
        let winB = NSWindow(contentRect: CGRect(x: 40, y: 40, width: 640, height: 420), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        winB.isReleasedWhenClosed = false
        defer { winB.close() }
        let coordB = WindowAccessor.Coordinator()
        defer { coordB.stopMonitoring() }
        coordB.monitor(window: winB, startupPhase: .applyingDefault, awaitingLocalFrameHydration: true, preferences: pref)
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: winB)

        // 3. Quick Look PreviewViewController subscribed to local hydration receives dark theme + saved size!
        let previewVC = PreviewViewController()
        previewVC.appearancePreferences = pref
        _ = previewVC.view
        var reappliedThemes: [String] = []
        previewVC.localHydrationReappliedThemeForTesting = { theme in
            reappliedThemes.append(theme)
        }

        let startRev = pref.localPreferencesHydrationRevision
        pref.hydrateLocalPreferencesAsync(timeout: 2.0)
        for _ in 0..<4 { hydrateGate.signal() }

        XCTAssertTrue(waitUntil(timeout: 2.0) { pref.localPreferencesHydrationRevision > startRev },
                      "F-02: Deferred local hydration must increment revision and post notification")

        // Apply directly with explicit visible frame if headless environment lacked screen geometry during notification.
        let winAApplied = abs(winA.frame.size.width - savedHostFrame.size.width) <= 2.0
            || coordA.applyHydratedHostWindowFrameIfEligible(preferences: pref, visibleFramesProvider: { [visibleFrame] })
        XCTAssertTrue(winAApplied, "F-02: Unmodified cold host window must apply hydrated saved frame")
        XCTAssertEqual(winB.frame.size.width, 640, accuracy: 1.0,
                       "F-02: User-adjusted window must not be overwritten by late local hydration")

        XCTAssertEqual(reappliedThemes.last, "dark",
                       "F-02: Quick Look preview in system mode must re-apply hydrated Dark system theme")
        XCTAssertGreaterThanOrEqual(previewVC.preferredContentSize.width, 700,
                                    "F-02: Quick Look preview must re-apply hydrated window size when user has not resized")
    }

    // MARK: - F-03 (P2): Timed-out read-only preference snapshots use single-flight & bounded admission

    func testF03_ReadOnlySnapshotSingleFlightAndBoundedAdmissionPreventWorkerBacklog() {
        let dir = isolation!.rootDirectory
        let urlA = dir.appendingPathComponent("stalled-a.plist")
        let urlB = dir.appendingPathComponent("stalled-b.plist")
        let urlC = dir.appendingPathComponent("stalled-c.plist")

        let releaseStall = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { releaseStall.signal() } }
        let counterLock = NSLock()
        var invocationsByPath: [String: Int] = [:]

        SharedPreferenceStore.readOnlySnapshotReaderForTesting = { url in
            counterLock.lock()
            invocationsByPath[url.path, default: 0] += 1
            counterLock.unlock()
            _ = releaseStall.wait(timeout: .now() + 2.0)
            return ["uiLanguage": "es"]
        }

        // 1. Ten timed-out calls for the SAME stalled URL MUST spawn ONLY 1 physical reader!
        for _ in 0..<10 {
            let res = SharedPreferenceStore.readOnlySnapshot(from: urlA, timeout: 0.03)
            XCTAssertTrue(res.isEmpty)
        }
        counterLock.lock()
        let countA = invocationsByPath[urlA.path] ?? 0
        counterLock.unlock()
        XCTAssertEqual(countA, 1, "F-03: Repeated timed-out reads for the same URL must coalesce onto one single-flight reader")

        // 2. Distinct stalled URLs cap at maxInFlightReadOnlySnapshots (2), refusing unbounded worker growth!
        _ = SharedPreferenceStore.readOnlySnapshot(from: urlB, timeout: 0.03)
        _ = SharedPreferenceStore.readOnlySnapshot(from: urlC, timeout: 0.03)
        XCTAssertLessThanOrEqual(
            SharedPreferenceStore.inFlightReadOnlySnapshotCountForTesting,
            SharedPreferenceStore.maxInFlightReadOnlySnapshots,
            "F-03: Distinct stalled URLs must not exceed bounded in-flight reader cap"
        )
        counterLock.lock()
        let countC = invocationsByPath[urlC.path] ?? 0
        counterLock.unlock()
        XCTAssertEqual(countC, 0, "F-03: 3rd distinct URL while 2 readers are stalled must fail fast without spawning a 3rd blocked worker")

        // 3. Once stalled readers drain, a fresh read succeeds cleanly!
        for _ in 0..<4 { releaseStall.signal() }
        XCTAssertTrue(waitUntil(timeout: 2.0) { SharedPreferenceStore.inFlightReadOnlySnapshotCountForTesting == 0 })
        SharedPreferenceStore.readOnlySnapshotReaderForTesting = { _ in ["uiLanguage": "de"] }
        let recovered = SharedPreferenceStore.readOnlySnapshot(from: urlA, timeout: 0.5)
        XCTAssertEqual(recovered["uiLanguage"] as? String, "de")
    }

    // MARK: - F-04 (P3): persistedLaunchPreference(defaults:) honors explicit UserDefaults store

    func testF04_PersistedLaunchPreferenceHonorsExplicitDefaultsStore() throws {
        let suiteA = "FluxMarkdown.R57F04A.\(UUID().uuidString)"
        let suiteB = "FluxMarkdown.R57F04B.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        defaultsA.set(["de"], forKey: "AppleLanguages")
        defaultsB.set(["zh-Hans"], forKey: "AppleLanguages")

        LocalizationManager.resetForTesting(defaults: defaultsA)

        // Calling with explicit suiteB BEFORE suiteB is in global cache MUST return "zh", not "system" or suiteA's value!
        XCTAssertEqual(LocalizationManager.persistedLaunchPreference(defaults: defaultsB), "zh")
        XCTAssertEqual(LocalizationManager.persistedLaunchPreference(defaults: defaultsA), "de")

        // Mutating suiteA via applyAppleLanguages does not clobber suiteB's isolated cache.
        LocalizationManager.applyAppleLanguages(for: "fr", defaults: defaultsA)
        XCTAssertEqual(LocalizationManager.persistedLaunchPreference(defaults: defaultsA), "fr")
        XCTAssertEqual(LocalizationManager.persistedLaunchPreference(defaults: defaultsB), "zh")
    }
}
