import AppKit
import Foundation
import XCTest

final class Round55SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r55-ql-shared")
        LaunchDocumentRestoration.enabledReaderForTesting = nil
        LaunchDocumentRestoration.resetCacheForTesting()
        LocalizationManager.appleLanguagesReaderForTesting = nil
    }

    override func tearDown() {
        LaunchDocumentRestoration.enabledReaderForTesting = nil
        LaunchDocumentRestoration.resetCacheForTesting()
        LocalizationManager.appleLanguagesReaderForTesting = nil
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

    // MARK: - F-01 (P2): Healthy reserve reload completion does not leak reserveStalled slot

    func testF01_HealthyReserveReloadReleaseDoesNotConsumeStalledReserveSlot() throws {
        let tracker = PreviewViewController.PhysicalReloadSlotTracker(
            maxTotalSlots: 2,
            maxPerPathSlots: 1,
            maxStalledTotal: 4
        )
        var stalledTokens: [PreviewViewController.PhysicalReloadSlotTracker.SlotToken] = []
        for i in 0..<4 {
            let tok = try XCTUnwrap(tracker.tryAcquireToken(pathKey: "/r55/hung-\(i).md"))
            tracker.markTimedOut(tok)
            stalledTokens.append(tok)
        }
        XCTAssertEqual(tracker.countsForTesting.stalled, 4)

        // First healthy unrelated path acquires the reserve lane and completes NORMALLY!
        let healthy1 = try XCTUnwrap(tracker.tryAcquireToken(pathKey: "/r55/healthy-1.md"))
        tracker.release(healthy1)
        XCTAssertEqual(tracker.countsForTesting.stalled, 4, "F-01: Normal reserve release must not consume reserveStalled")

        // Second AND third healthy unrelated paths MUST continue acquiring the reserve lane cleanly!
        let healthy2 = try XCTUnwrap(tracker.tryAcquireToken(pathKey: "/r55/healthy-2.md"),
                                     "F-01: Subsequent healthy reload must not be starved after healthy reserve completed")
        tracker.release(healthy2)
        let healthy3 = try XCTUnwrap(tracker.tryAcquireToken(pathKey: "/r55/healthy-3.md"))
        // Now actually time out a reserve -> reserveStalled hits 1 and rejects further overflow until released!
        tracker.markTimedOut(healthy3)
        XCTAssertEqual(tracker.countsForTesting.stalled, 5)
        XCTAssertNil(tracker.tryAcquireToken(pathKey: "/r55/overflow.md"))

        tracker.release(healthy3)
        for tok in stalledTokens { tracker.release(tok) }
        XCTAssertEqual(tracker.countsForTesting.stalled, 0)
    }

    // MARK: - F-02 (P1) / Host F-01 (P2): Cold deferred hostWindowFrame hydrates off-main without blocking main

    @MainActor
    func testF02_ColdDeferredHostWindowFrameNeverReadsSynchronouslyOnMainAndPreservesDirtyWrite() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let suiteName = "Round55.F02.\(UUID().uuidString)"
        let localDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { localDefaults.removePersistentDomain(forName: suiteName) }

        let persistedRect = CGRect(x: 120, y: 140, width: 980, height: 760)
        localDefaults.set(["x": 120.0, "y": 140.0, "w": 980.0, "h": 760.0], forKey: "hostWindowFrame")

        let readGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { readGate.signal() } }
        let readLock = NSLock()
        var sawMainThreadDictRead = false
        var dictReadCalls = 0

        let sharedStore = SharedPreferenceStore(
            fileURL: rootDir.appendingPathComponent("f02-shared.plist"),
            alwaysReload: false,
            deferInitialDiskLoad: true
        )
        let pref = AppearancePreference(
            sharedStore: sharedStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false,
            deferLocalStoreIO: true
        )
        pref.localStoreDictionaryReaderForTesting = { key in
            readLock.lock()
            dictReadCalls += 1
            if Thread.isMainThread { sawMainThreadDictRead = true }
            readLock.unlock()
            if key == "hostWindowFrame" {
                _ = readGate.wait(timeout: .now() + 2.0)
            }
            return localDefaults.dictionary(forKey: key)
        }

        // Cold read before hydration finishes MUST NOT block the main thread or call localStore on main!
        let start = CFAbsoluteTimeGetCurrent()
        _ = pref.hostWindowFrame
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 0.05)

        // Trigger explicit bounded hydration against our stalling test reader -> must settle & hydrate off-main!
        var hydrated = false
        pref.hydrateLocalPreferencesAsync(timeout: 0.06) { hydrated = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { hydrated })

        // Unblock background reader -> late valid hydration populates cached hostWindowFrame off-main!
        readGate.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { pref.hostWindowFrame == persistedRect },
                      "F-02: Background hydration must populate cached hostWindowFrame")
        readLock.lock()
        let hadMainRead = sawMainThreadDictRead
        readLock.unlock()
        XCTAssertFalse(hadMainRead, "F-02: hostWindowFrame must never read UserDefaults synchronously on main thread")

        // Dirty-write precedence: user resize during hydration must NOT be clobbered by stale background load!
        let suite2 = "Round55.F02.dirty.\(UUID().uuidString)"
        let localDefaults2 = try XCTUnwrap(UserDefaults(suiteName: suite2))
        defer { localDefaults2.removePersistentDomain(forName: suite2) }
        localDefaults2.set(["x": 10.0, "y": 20.0, "w": 640.0, "h": 480.0], forKey: "hostWindowFrame")
        let gate2 = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { gate2.signal() } }
        let pref2 = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("f02-shared2.plist"), alwaysReload: false, deferInitialDiskLoad: true),
            localStore: localDefaults2,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false,
            deferLocalStoreIO: true
        )
        pref2.hostWindowFrameDebounceForTesting = 0.02
        pref2.hostWindowFrameWriterForTesting = { _ in true }
        pref2.localStoreDictionaryReaderForTesting = { key in
            if key == "hostWindowFrame" { _ = gate2.wait(timeout: .now() + 2.0) }
            return localDefaults2.dictionary(forKey: key)
        }
        var hydrated2 = false
        pref2.hydrateLocalPreferencesAsync(timeout: 0.5) { hydrated2 = true }
        let userRect = CGRect(x: 200, y: 220, width: 1100, height: 820)
        pref2.hostWindowFrame = userRect
        gate2.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { hydrated2 })
        XCTAssertEqual(pref2.hostWindowFrame, userRect, "F-02: Stale hydration must never overwrite dirty user frame")
    }

    // MARK: - F-03 (P1): LaunchRestorationApplication gate never reads UserDefaults synchronously on main

    @MainActor
    func testF03_LaunchRestorationApplicationGateAvoidsMainThreadUserDefaultsAndBoundsStalls() throws {
        let suiteName = "Round55.F03.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. Cached false -> refuses immediately without calling reader!
        var readerCalls = 0
        LaunchDocumentRestoration.enabledReaderForTesting = { _ in
            readerCalls += 1
            return true
        }
        LaunchDocumentRestoration.setCachedEnabledForTesting(false)
        var superCalled = false
        let resFalse = LaunchRestorationApplication.evaluateRestoreWindowGate(
            store: defaults,
            performSuperRestore: { superCalled = true; return true },
            completionHandler: { _, _ in }
        )
        XCTAssertFalse(resFalse)
        XCTAssertFalse(superCalled)
        XCTAssertEqual(readerCalls, 0)

        // 2. Cached true -> delegates immediately without calling reader!
        LaunchDocumentRestoration.setCachedEnabledForTesting(true)
        let resTrue = LaunchRestorationApplication.evaluateRestoreWindowGate(
            store: defaults,
            performSuperRestore: { superCalled = true; return true },
            completionHandler: { _, _ in }
        )
        XCTAssertTrue(resTrue)
        XCTAssertTrue(superCalled)
        XCTAssertEqual(readerCalls, 0)

        // 3. Unhydrated + stalled UserDefaults -> returns immediately on main, settles completionHandler(nil, nil) on timeout!
        LaunchDocumentRestoration.resetCacheForTesting()
        let stallGate = DispatchSemaphore(value: 0)
        defer { stallGate.signal() }
        let lock = NSLock()
        var sawMainRead = false
        LaunchDocumentRestoration.enabledReaderForTesting = { _ in
            lock.lock()
            if Thread.isMainThread { sawMainRead = true }
            lock.unlock()
            _ = stallGate.wait(timeout: .now() + 2.0)
            return true
        }
        var timeoutCompleted = false
        var superCalledOnTimeout = false
        let start = CFAbsoluteTimeGetCurrent()
        let handledAsync = LaunchRestorationApplication.evaluateRestoreWindowGate(
            store: defaults,
            timeout: 0.05,
            performSuperRestore: { superCalledOnTimeout = true; return true },
            completionHandler: { win, err in
                XCTAssertNil(win)
                XCTAssertNil(err)
                timeoutCompleted = true
            }
        )
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 0.05, "F-03: restoreWindow gate must return immediately on main")
        XCTAssertTrue(handledAsync)
        XCTAssertTrue(waitUntil(timeout: 1.5) { timeoutCompleted }, "F-03: Stalled preference read must time out conservatively")
        XCTAssertFalse(superCalledOnTimeout)
        lock.lock()
        let mainRead = sawMainRead
        lock.unlock()
        XCTAssertFalse(mainRead, "F-03: LaunchDocumentRestoration reader must NEVER run on the main thread")
    }

    // MARK: - F-04 (P1): Cold GUI language bootstrap never reads AppleLanguages synchronously on main

    @MainActor
    func testF04_ColdLanguageBootstrapUsesOffMainBoundedHydrationWithoutBlockingMainThread() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let suiteName = "Round55.F04.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        LocalizationManager.resetForTesting(defaults: defaults)
        let stallGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { stallGate.signal() } }
        let lock = NSLock()
        var sawMainRead = false
        LocalizationManager.appleLanguagesReaderForTesting = { _ in
            lock.lock()
            if Thread.isMainThread { sawMainRead = true }
            lock.unlock()
            _ = stallGate.wait(timeout: .now() + 2.0)
            return ["de"]
        }

        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("f04-shared.plist"), alwaysReload: false, deferInitialDiskLoad: true),
            localStore: defaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false,
            deferLocalStoreIO: true
        )

        // Calling bootstrapUILanguage & LocalizationManager.bootstrap on main MUST return immediately with zero main-thread reads!
        let start = CFAbsoluteTimeGetCurrent()
        let initial = pref.bootstrapUILanguage
        LocalizationManager.bootstrap(initialPreference: initial, preservePersistedOverride: true)
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 0.05)
        XCTAssertEqual(initial, "system")

        // Bounded async hydration settles on timeout without blocking main, then updates cache once daemon responds!
        var timedOutResult: String?
        LocalizationManager.hydratePersistedLaunchPreferenceAsync(defaults: defaults, timeout: 0.05) { lang in
            timedOutResult = lang
        }
        XCTAssertTrue(waitUntil(timeout: 1.5) { timedOutResult != nil })
        XCTAssertEqual(timedOutResult, "system")

        // Unblock stalled daemon -> cache populates to "de" off-main without any main-thread UserDefaults call!
        stallGate.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { LocalizationManager.persistedLaunchPreference() == "de" },
                      "F-04: Off-main hydration must populate cached persisted launch language once available")
        XCTAssertEqual(pref.bootstrapUILanguage, "de")

        lock.lock()
        let hadMainRead = sawMainRead
        lock.unlock()
        XCTAssertFalse(hadMainRead, "F-04: AppleLanguages must NEVER be read synchronously on the main thread")
    }
}
