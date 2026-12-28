import AppKit
import Foundation
import XCTest

final class Round53HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r53-host")
        SharedPreferenceStore.readOnlySnapshotTimeoutForTesting = nil
        SharedPreferenceStore.readOnlySnapshotReaderForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.secondaryRecoveryObserverForTesting = nil
        DocumentFinderReveal.selectablePathFallbackPresenterForTesting = nil
    }

    override func tearDown() {
        SharedPreferenceStore.readOnlySnapshotTimeoutForTesting = nil
        SharedPreferenceStore.readOnlySnapshotReaderForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.secondaryRecoveryObserverForTesting = nil
        DocumentFinderReveal.selectablePathFallbackPresenterForTesting = nil
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    // MARK: - F-01 (P1): Deferred ReadingJourneyStore avoids main-thread I/O on startup and scroll saves

    func testF01_DeferredReadingJourneyStoreHydratesAndPersistsOffMainThreadWithoutLockContention() throws {
        let suite = "FluxMarkdown.R53H01.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let docA = isolation.rootDirectory.appendingPathComponent("doc-a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("doc-b.md")
        try "# A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: docB, atomically: true, encoding: .utf8)

        let persistedSnap = ReadingSnapshot(id: "sec-1", hash: "abc", index: 1, top: 10, scrollY: 220, zoom: 1.0)
        let encodedInitial = try JSONEncoder().encode([ReadingJourneyStore.Entry(path: docA.path, state: persistedSnap)])

        let releaseLoad = DispatchSemaphore(value: 0)
        defer { releaseLoad.signal() }
        let releaseWrite = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { releaseWrite.signal() } }
        let stateLock = NSLock()
        var loaderOnMain = false
        var writerOnMain = false
        var writtenPayloads: [Data] = []

        let t0 = Date()
        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                if Thread.isMainThread { stateLock.lock(); loaderOnMain = true; stateLock.unlock() }
                _ = releaseLoad.wait(timeout: .now() + 5.0)
                return encodedInitial
            },
            initialLoadTimeoutForTesting: 2.0,
            persistenceWriterForTesting: { data in
                if Thread.isMainThread { stateLock.lock(); writerOnMain = true; stateLock.unlock() }
                _ = releaseWrite.wait(timeout: .now() + 5.0)
                stateLock.lock(); writtenPayloads.append(data); stateLock.unlock()
            }
        )
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.1, "F-01: Deferred ReadingJourneyStore init must not block main thread")
        XCTAssertTrue(store.isInitialLoadPendingForTesting)

        // Rapid local save on docB BEFORE hydration finishes must not block main thread AND must survive hydration!
        let localSnap = ReadingSnapshot(id: "sec-b", hash: "def", index: 2, top: 20, scrollY: 450, zoom: 1.25)
        let saveT0 = Date()
        store.save(localSnap, for: docB, canonicalPath: docB.path)
        XCTAssertLessThan(Date().timeIntervalSince(saveT0), 0.1, "F-01: Deferred save must not block main thread")
        XCTAssertEqual(store.state(canonicalPath: docB.path), localSnap)

        releaseLoad.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isInitialLoadPendingForTesting })
        XCTAssertEqual(store.state(canonicalPath: docA.path), persistedSnap, "F-01: Persisted docA entry must hydrate cleanly")
        XCTAssertEqual(store.state(canonicalPath: docB.path), localSnap, "F-01: Local docB edit before hydration must be preserved")

        // Coalesced off-main write must not hold recordsLock while writer blocks.
        let newerSnap = ReadingSnapshot(id: "sec-b2", hash: "ghi", index: 3, top: 30, scrollY: 600, zoom: 1.5)
        store.save(newerSnap, for: docB, canonicalPath: docB.path)
        // Reading while background persistence is blocked proves recordsLock is NOT held across I/O!
        XCTAssertEqual(store.state(canonicalPath: docB.path), newerSnap)

        for _ in 0..<8 { releaseWrite.signal() }
        XCTAssertTrue(store.waitForPersistenceForTesting(timeout: 2.0))
        stateLock.lock()
        let loadMain = loaderOnMain
        let writeMain = writerOnMain
        let writes = writtenPayloads
        stateLock.unlock()
        XCTAssertFalse(loadMain, "F-01: Initial hydration must run off the main thread")
        XCTAssertFalse(writeMain, "F-01: Persistence write must run off the main thread")
        XCTAssertFalse(writes.isEmpty)
        let lastDecoded = try JSONDecoder().decode([ReadingJourneyStore.Entry].self, from: try XCTUnwrap(writes.last))
        XCTAssertEqual(lastDecoded.first(where: { $0.path == docB.path })?.state, newerSnap)
    }

    // MARK: - F-02 (P1): Bounded read-only CLI language lookup returns deterministic fallback on stalled storage

    func testF02_ReadOnlyUILanguageTimesOutBoundedlyOnStalledStorage() {
        let releaseStall = DispatchSemaphore(value: 0)
        defer { releaseStall.signal() }
        var readerOnMain = false

        SharedPreferenceStore.readOnlySnapshotTimeoutForTesting = 0.06
        SharedPreferenceStore.readOnlySnapshotReaderForTesting = { _ in
            if Thread.isMainThread { readerOnMain = true }
            _ = releaseStall.wait(timeout: .now() + 5.0)
            return ["uiLanguage": "fr"]
        }

        let t0 = Date()
        let lang = AppearancePreference.readOnlyUILanguage(from: isolation.rootDirectory.appendingPathComponent("stalled.plist"))
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertEqual(lang, "system", "F-02: Stalled preference lookup must return deterministic 'system' fallback")
        XCTAssertLessThan(elapsed, 0.5, "F-02: Stalled preference lookup must not hang non-export CLI modes")
        XCTAssertFalse(readerOnMain)

        // When healthy, returns the persisted language immediately.
        SharedPreferenceStore.readOnlySnapshotReaderForTesting = { _ in ["uiLanguage": "de"] }
        XCTAssertEqual(AppearancePreference.readOnlyUILanguage(from: isolation.rootDirectory.appendingPathComponent("ok.plist")), "de")
    }

    // MARK: - F-03 (P2): Window frame persistence coalesces off-main and reports write failures

    func testF03_HostWindowFramePersistsCoalescedOffMainAndSurfacesFailure() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("f03-frame.plist")
        let shared = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: false)
        let suite = "FluxMarkdown.R53H03.\(UUID().uuidString)"
        let localDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { localDefaults.removePersistentDomain(forName: suite) }

        let pref = AppearancePreference(
            sharedStore: shared,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: true
        )
        pref.hostWindowFrameDebounceForTesting = 0.04

        let lock = NSLock()
        var writerCalls: [(frame: CGRect?, onMain: Bool)] = []
        var shouldFailWrite = false
        pref.hostWindowFrameWriterForTesting = { frame in
            lock.lock()
            writerCalls.append((frame, Thread.isMainThread))
            let fail = shouldFailWrite
            lock.unlock()
            return !fail
        }

        // Rapid burst of 5 frame updates must coalesce to 1 off-main write with the final frame!
        let frames = (1...5).map { i in CGRect(x: Double(i * 10), y: 100, width: Double(800 + i * 20), height: 600) }
        for f in frames {
            pref.hostWindowFrame = f
        }
        XCTAssertEqual(pref.hostWindowFrame, frames.last, "F-03: In-memory hostWindowFrame must update immediately")
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            lock.lock(); defer { lock.unlock() }
            return !writerCalls.isEmpty
        })
        lock.lock()
        let coalescedCalls = writerCalls
        writerCalls.removeAll()
        shouldFailWrite = true
        lock.unlock()
        XCTAssertEqual(coalescedCalls.count, 1, "F-03: Rapid frame updates must coalesce into a single debounced write")
        XCTAssertEqual(coalescedCalls.first?.frame, frames.last)
        XCTAssertEqual(coalescedCalls.first?.onMain, false, "F-03: Frame persistence must run off the main thread")

        // Persistence failure publishes a save-failure incident through ErrorFeedback.
        pref.hostWindowFrame = CGRect(x: 50, y: 50, width: 900, height: 700)
        XCTAssertTrue(waitUntil(timeout: 2.0) { pref.lastSaveFailureIncident != nil },
                      "F-03: Failed window-frame persistence must surface an ErrorIncident")
    }

    // MARK: - F-04 (P2): Failed-saves folder reveal failure retains recovery surface and presents retry + copy-path

    @MainActor
    func testF04_RevealFailedSavesFolderFailurePresentsActionableRetryAndCopyPathRecovery() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("round53-failed-saves-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let savedSpillDir = GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting
        let savedFallbackPresenter = DocumentFinderReveal.selectablePathFallbackPresenterForTesting
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = tempDir
        defer {
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = savedSpillDir
            DocumentFinderReveal.selectablePathFallbackPresenterForTesting = savedFallbackPresenter
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var openAttempts = 0
        var shouldSucceedOpen = false
        var shouldSucceedCopy = true
        var copiedURL: URL?
        var fallbackPath: String?

        store.openFailedSavesFolderHandlerForTesting = { _ in
            openAttempts += 1
            return shouldSucceedOpen
        }
        store.copyFailedSavesFolderPathForTesting = { url in
            copiedURL = url
            return shouldSucceedCopy
        }
        DocumentFinderReveal.selectablePathFallbackPresenterForTesting = { _, path, _ in
            fallbackPath = path
        }

        var capturedIncident: ErrorIncident?
        var capturedPrimaryTitle: String?
        var capturedPrimaryAction: (() -> Void)?
        var capturedSecondaryTitle: String?
        var capturedSecondaryAction: (() -> Void)?

        ErrorFeedback.alertPresenterForTesting = { incident, _, recoveryTitle, recovery in
            capturedIncident = incident
            capturedPrimaryTitle = recoveryTitle
            capturedPrimaryAction = recovery
        }
        ErrorFeedback.secondaryRecoveryObserverForTesting = { _, title, action in
            capturedSecondaryTitle = title
            capturedSecondaryAction = action
        }

        store.revealFailedSavesFolder()
        XCTAssertEqual(openAttempts, 1)
        XCTAssertEqual(capturedIncident?.stage, "reveal-failed-saves-folder")
        XCTAssertEqual(capturedPrimaryTitle, "Try Again")
        XCTAssertEqual(capturedSecondaryTitle, "Copy Document Path")
        XCTAssertNotNil(capturedPrimaryAction)
        XCTAssertNotNil(capturedSecondaryAction)

        // Secondary recovery copies the folder path cleanly.
        capturedSecondaryAction?()
        XCTAssertEqual(copiedURL, tempDir)
        XCTAssertNil(fallbackPath)

        // If clipboard copy itself fails, selectable-path fallback is presented instead of silently failing.
        shouldSucceedCopy = false
        capturedSecondaryAction?()
        XCTAssertEqual(fallbackPath, tempDir.path)

        // Primary Retry recovery re-invokes reveal and succeeds once Finder is available.
        shouldSucceedOpen = true
        capturedIncident = nil
        capturedPrimaryAction?()
        XCTAssertEqual(openAttempts, 2)
        XCTAssertNil(capturedIncident, "F-04: Successful retry must not re-present failure")
    }
}
