import AppKit
import Foundation
import XCTest

final class Round56SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r56-ql-shared")
    }

    override func tearDown() {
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

    // MARK: - P2-01a: Host window frame pending write gates quit flush and flushes immediately

    func testP2_01_HostWindowFramePendingGateAndLifecycleFlush() throws {
        let dir = try XCTUnwrap(isolation).rootDirectory.appendingPathComponent("p2-01-host", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let prefsURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: false)
        let suite = "FluxMarkdown.R56HostFrame.\(UUID().uuidString)"
        let localDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { localDefaults.removePersistentDomain(forName: suite) }

        let pref = AppearancePreference(
            sharedStore: store,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            deferLocalStoreIO: true
        )
        pref.hostWindowFrameDebounceForTesting = 5.0
        var localSyncCount = 0
        let syncLock = NSLock()
        pref.localStoreSynchronizeForTesting = {
            syncLock.lock()
            localSyncCount += 1
            syncLock.unlock()
            return true
        }

        XCTAssertFalse(pref.hasPendingLocalPreferenceWrites)
        XCTAssertFalse(pref.hasPendingSharedPreferenceWrites)

        let targetFrame = CGRect(x: 120, y: 140, width: 900, height: 700)
        pref.hostWindowFrame = targetFrame

        XCTAssertTrue(pref.hasPendingLocalPreferenceWrites, "P2-01: Debounced hostWindowFrame must report pending local writes")
        XCTAssertTrue(pref.hasPendingSharedPreferenceWrites, "P2-01: Host quit gate must detect pending debounced hostWindowFrame")
        XCTAssertNil(localDefaults.dictionary(forKey: "hostWindowFrame"), "Debounce (5s) must not have fired yet")

        let t0 = ProcessInfo.processInfo.systemUptime
        var flushResult: AppearancePreference.SharedPreferenceFlushResult?
        pref.flushSharedPreferencesDetailedAsync(timeout: 2.0) { result in
            flushResult = result
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { flushResult != nil })
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        XCTAssertLessThan(elapsed, 1.5, "Lifecycle flush must coalesce and write immediately instead of waiting for 5s debounce")
        XCTAssertEqual(flushResult?.preferencesSaved, true)
        XCTAssertFalse(pref.hasPendingLocalPreferenceWrites)
        XCTAssertFalse(pref.hasPendingSharedPreferenceWrites)

        syncLock.lock()
        let syncs = localSyncCount
        syncLock.unlock()
        XCTAssertEqual(syncs, 1, "Lifecycle flush must synchronize local UserDefaults after persisting frame")

        let persisted = try XCTUnwrap(localDefaults.dictionary(forKey: "hostWindowFrame"))
        XCTAssertEqual(AppearancePreference.hostWindowFrame(from: persisted), targetFrame)

        // When custom writer fails, flush reports preferencesSaved=false and keeps pending flag set for retry.
        pref.hostWindowFrameWriterForTesting = { _ in false }
        pref.hostWindowFrame = CGRect(x: 10, y: 20, width: 800, height: 600)
        XCTAssertTrue(pref.hasPendingLocalPreferenceWrites)
        flushResult = nil
        pref.flushSharedPreferencesDetailedAsync(timeout: 2.0) { result in
            flushResult = result
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { flushResult != nil })
        XCTAssertEqual(flushResult?.preferencesSaved, false)
        XCTAssertTrue(pref.hasPendingLocalPreferenceWrites, "Failed local frame write must remain pending for subsequent retry")
    }

    // MARK: - P2-01b: Quick Look deferred local writes (size/zoom/scroll) flush immediately on lifecycle close

    func testP2_01_QuickLookDeferredLocalPrefsFlushImmediately() throws {
        let dir = try XCTUnwrap(isolation).rootDirectory.appendingPathComponent("p2-01-ql", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let prefsURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: false)
        let suite = "FluxMarkdown.R56QLLocal.\(UUID().uuidString)"
        let localDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { localDefaults.removePersistentDomain(forName: suite) }

        let pref = AppearancePreference(
            sharedStore: store,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            deferLocalStoreIO: true
        )
        pref.localPrefsDebounceForTesting = 5.0
        var localSyncCount = 0
        let syncLock = NSLock()
        pref.localStoreSynchronizeForTesting = {
            syncLock.lock()
            localSyncCount += 1
            syncLock.unlock()
            return true
        }

        pref.quickLookSize = CGSize(width: 960, height: 720)
        pref.zoomLevel = 1.35
        pref.setScrollPosition(for: "/tmp/r56-doc.md", value: 420.0)

        XCTAssertTrue(pref.hasPendingLocalPreferenceWrites)
        XCTAssertTrue(pref.hasPendingSharedPreferenceWrites)
        XCTAssertNil(localDefaults.dictionary(forKey: "quickLookWindowSize"))
        XCTAssertEqual(localDefaults.double(forKey: "markdownZoomLevel"), 0.0)
        XCTAssertNil(localDefaults.array(forKey: "markdownScrollPositions"))

        let t0 = ProcessInfo.processInfo.systemUptime
        var flushed: Bool?
        pref.flushLocalPreferencesAsync(timeout: 2.0) { ok in
            flushed = ok
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { flushed != nil })
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - t0, 1.5)
        XCTAssertEqual(flushed, true)
        XCTAssertFalse(pref.hasPendingLocalPreferenceWrites)

        syncLock.lock()
        let syncs = localSyncCount
        syncLock.unlock()
        XCTAssertEqual(syncs, 1)

        let sizeDict = try XCTUnwrap(localDefaults.dictionary(forKey: "quickLookWindowSize"))
        XCTAssertEqual(sizeDict["w"] as? Double, 960)
        XCTAssertEqual(sizeDict["h"] as? Double, 720)
        XCTAssertEqual(localDefaults.double(forKey: "markdownZoomLevel"), 1.35, accuracy: 0.001)
        let savedScrolls = try XCTUnwrap(localDefaults.array(forKey: "markdownScrollPositions") as? [[String: Any]])
        XCTAssertEqual(savedScrolls.first?["path"] as? String, "/tmp/r56-doc.md")
        XCTAssertEqual(savedScrolls.first?["scrollY"] as? Double, 420.0)
    }

    // MARK: - P2-02: Pending update marker restoration synchronizes durably on syncFailed and timeout

    func testP2_02_PendingUpdateMarkerRestorationSynchronizesOnSyncFailedAndTimeout() throws {
        let dir = try XCTUnwrap(isolation).rootDirectory.appendingPathComponent("p2-02-update", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docURL = dir.appendingPathComponent("note.md")
        try "# Note".write(to: docURL, atomically: true, encoding: .utf8)

        let suite = "FluxMarkdown.R56UpdateRestore.\(UUID().uuidString)"
        let localDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { localDefaults.removePersistentDomain(forName: suite) }

        let manager = UpdateRestorationManager(store: localDefaults)
        manager.saveLastOpenedFile(url: docURL)
        manager.markUpdatePending()
        XCTAssertTrue(manager.waitForPendingPersistenceForTesting(timeout: 2.0))

        final class MockOpener: DocumentOpening {
            var opened: [URL] = []
            func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
                opened.append(url)
                completionHandler(nil, false, nil)
            }
            func openDocument(_ sender: Any?) {}
        }
        let opener = MockOpener()

        // Case 1: Post-removal sync fails -> marker is restored AND restore-sync runs BEFORE .syncFailed settles.
        let stateLock = NSLock()
        var restoreSyncCalls = 0
        var markerWasTrueDuringRestoreSync = false
        var restoreSyncRanBeforeOutcome = false
        var outcomes: [UpdateRestorationManager.PendingConsumptionOutcome] = []

        manager.pendingSynchronizeForTesting = { true }
        manager.pendingPostRemovalSynchronizeForTesting = { false }
        manager.pendingRestoreSynchronizeForTesting = {
            stateLock.lock()
            restoreSyncCalls += 1
            markerWasTrueDuringRestoreSync = localDefaults.bool(forKey: "pendingUpdate")
            restoreSyncRanBeforeOutcome = outcomes.isEmpty
            stateLock.unlock()
            return true
        }
        manager.pendingConsumptionOutcomeForTesting = { outcome in
            stateLock.lock()
            outcomes.append(outcome)
            stateLock.unlock()
        }

        manager.restoreLastOpenedFile(controller: opener, delay: 0.01)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            stateLock.lock()
            defer { stateLock.unlock() }
            return outcomes == [.syncFailed]
        })
        stateLock.lock()
        XCTAssertEqual(restoreSyncCalls, 1, "P2-02: Restoration after .syncFailed must invoke durable synchronize")
        XCTAssertTrue(markerWasTrueDuringRestoreSync, "P2-02: Marker must already be restored to true before synchronize runs")
        XCTAssertTrue(restoreSyncRanBeforeOutcome, "P2-02: Restoration synchronize must complete before reporting .syncFailed")
        stateLock.unlock()
        XCTAssertTrue(manager.isUpdatePending())
        XCTAssertTrue(opener.opened.isEmpty)

        // Case 2: Post-removal sync stalls past timeout -> .timedOut fires boundedly, and once sync unblocks,
        // marker is restored to true AND durably synchronized!
        let unblockPostSync = DispatchSemaphore(value: 0)
        stateLock.lock()
        outcomes.removeAll()
        restoreSyncCalls = 0
        markerWasTrueDuringRestoreSync = false
        stateLock.unlock()

        manager.pendingConsumptionTimeoutForTesting = 0.08
        manager.pendingPostRemovalSynchronizeForTesting = {
            _ = unblockPostSync.wait(timeout: .now() + 2.0)
            return true
        }
        manager.pendingRestoreSynchronizeForTesting = {
            stateLock.lock()
            restoreSyncCalls += 1
            markerWasTrueDuringRestoreSync = localDefaults.bool(forKey: "pendingUpdate")
            stateLock.unlock()
            return true
        }

        manager.restoreLastOpenedFile(controller: opener, delay: 0.01)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            stateLock.lock()
            defer { stateLock.unlock() }
            return outcomes == [.timedOut]
        })
        unblockPostSync.signal()

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            stateLock.lock()
            defer { stateLock.unlock() }
            return restoreSyncCalls == 1
        }, "P2-02: Unblocked post-timeout restoration must invoke durable synchronize")
        stateLock.lock()
        XCTAssertTrue(markerWasTrueDuringRestoreSync, "P2-02: Marker must be restored to true before timeout restore synchronize")
        stateLock.unlock()
        XCTAssertTrue(manager.isUpdatePending())
        XCTAssertTrue(opener.opened.isEmpty)
    }
}
