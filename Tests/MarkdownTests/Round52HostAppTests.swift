import AppKit
import Foundation
import UniformTypeIdentifiers
import XCTest

final class Round52HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r52-host")
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        RecentDocumentOpenSequencer.shared.resetForTesting()
    }

    override func tearDown() {
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        RecentDocumentOpenSequencer.shared.resetForTesting()
        ErrorFeedback.alertPresenterForTesting = nil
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

    // MARK: - F-01 (P2): Stale deferred StarReminder loader after watchdog deadline must not overwrite local edits

    func testF01_StaleStarReminderHydrationAfterWatchdogDoesNotOverwritePostTimeoutOptOutOrReading() throws {
        let suite = "FluxMarkdown.R52F01.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let nc = NotificationCenter()
        let now = Date(timeIntervalSince1970: 1_700_800_000)

        var stalePersisted = StarReminderState(firstSeen: now.addingTimeInterval(-10 * 86400))
        stalePersisted.recordReading(at: now.addingTimeInterval(-5 * 86400))
        let staleData = try JSONEncoder().encode(stalePersisted)

        let releaseLoader = DispatchSemaphore(value: 0)
        let loaderFinished = DispatchSemaphore(value: 0)
        defer { releaseLoader.signal() }

        let store = StarReminderStore(
            defaults: defaults,
            now: now,
            notificationCenter: nc,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                _ = releaseLoader.wait(timeout: .now() + 5.0)
                defer { loaderFinished.signal() }
                return staleData
            },
            initialLoadTimeoutForTesting: 0.05
        )

        // Wait for the watchdog deadline to settle initial loading.
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isInitialLoadPendingForTesting },
                      "F-01: Watchdog must clear initial-load pending flag at deadline")

        // Post-timeout user disables reminders AND records reading on a new day.
        store.setEnabled(false)
        let postTimeoutReadDate = now.addingTimeInterval(86400)
        store.recordReading(seconds: 40, now: postTimeoutReadDate)
        XCTAssertFalse(store.enabled)
        let expectedStopReason = store.state.stopReason
        let expectedLastReading = store.state.lastReadingDate

        // Now let the delayed loader finish and deliver its stale enabled snapshot.
        releaseLoader.signal()
        XCTAssertEqual(loaderFinished.wait(timeout: .now() + 2.0), .success)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertFalse(store.enabled, "F-01: Late pre-timeout persisted snapshot must never re-enable after user opted out")
        XCTAssertEqual(store.state.stopReason, expectedStopReason)
        XCTAssertEqual(store.state.lastReadingDate, expectedLastReading,
                       "F-01: Late persisted snapshot must not discard post-timeout reading progress")

        // Persisted storage must also retain the post-timeout opt-out rather than the stale loader state.
        let reloaded = StarReminderStore(defaults: defaults, now: now, notificationCenter: nc)
        XCTAssertFalse(reloaded.enabled, "F-01: Stale callback must not overwrite UserDefaults with stale enabled state")
    }

    // MARK: - F-02 (P2): Open Recent enforces arrival sequencing across resolution, opening, history, and failures

    func testF02_OpenRecentSequencingDropsSupersededOpenHistoryAndFailures() throws {
        let dir = isolation.rootDirectory
        let docA = dir.appendingPathComponent("slow-a.md")
        let docB = dir.appendingPathComponent("fast-b.md")
        try "# A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: docB, atomically: true, encoding: .utf8)

        let sequencer = RecentDocumentOpenSequencer()
        var pendingResolveA: ((Result<URL, Error>) -> Void)?
        var pendingResolveB: ((Result<URL, Error>) -> Void)?
        var openedURLs: [URL] = []
        var recordedHistory: [URL] = []
        var presentedFailures: [URL] = []
        var supersededCount = 0

        let resolver: (URL, @escaping (Result<URL, Error>) -> Void) -> Void = { url, cb in
            if url == docA {
                pendingResolveA = cb
            } else {
                pendingResolveB = cb
            }
        }

        // 1. Slow Open Recent A superseded by fast Open Recent B -> late success of A must neither open nor record history.
        RecentDocumentCommands.openURL(
            docA,
            sequencer: sequencer,
            resolve: resolver,
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            recordHistory: { url, _ in recordedHistory.append(url) },
            presentFailure: { _, url in presentedFailures.append(url) },
            onSuperseded: { supersededCount += 1 }
        )
        RecentDocumentCommands.openURL(
            docB,
            sequencer: sequencer,
            resolve: resolver,
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            recordHistory: { url, _ in recordedHistory.append(url) },
            presentFailure: { _, url in presentedFailures.append(url) },
            onSuperseded: { supersededCount += 1 }
        )

        pendingResolveB?(.success(docB))
        XCTAssertTrue(waitUntil(timeout: 2.0) { recordedHistory == [docB] })
        pendingResolveA?(.success(docA))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(openedURLs, [docB], "F-02: Superseded recent item A must not open after B")
        XCTAssertEqual(recordedHistory, [docB], "F-02: Superseded recent item A must not record history over B")
        XCTAssertTrue(presentedFailures.isEmpty)
        XCTAssertEqual(supersededCount, 1)

        // 2. Slow failure capture for an earlier open must never present over a newer selection.
        var pendingCaptureFailureA: ((ErrorIncident) -> Void)?
        RecentDocumentCommands.openURL(
            docA,
            sequencer: sequencer,
            resolve: { _, cb in cb(.failure(CocoaError(.fileReadNoSuchFile))) },
            openDocument: { _, _ in XCTFail("Should not open failed resolution") },
            recordHistory: { _, _ in XCTFail("Should not record failed resolution") },
            captureFailure: { _, _, cb in pendingCaptureFailureA = cb },
            presentFailure: { _, url in presentedFailures.append(url) },
            onSuperseded: { supersededCount += 1 }
        )
        // Newer activation starts while A's failure capture is still in flight.
        RecentDocumentCommands.openURL(
            docB,
            sequencer: sequencer,
            resolve: { url, cb in cb(.success(url)) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            recordHistory: { url, _ in recordedHistory.append(url) },
            presentFailure: { _, url in presentedFailures.append(url) },
            onSuperseded: { supersededCount += 1 }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { recordedHistory.count == 2 })
        pendingCaptureFailureA?(ErrorFeedback.capture(.fileRead, useCachedPreferences: true))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(presentedFailures.isEmpty, "F-02: Superseded recent failure alert must never appear over newer selection")
        XCTAssertEqual(supersededCount, 2)

        // 3. Open-document completion arriving after a newer activation must neither record history nor show errors.
        var pendingOpenA: ((NSDocument?, Bool, Error?) -> Void)?
        RecentDocumentCommands.openURL(
            docA,
            sequencer: sequencer,
            resolve: { url, cb in cb(.success(url)) },
            openDocument: { _, cb in pendingOpenA = cb },
            recordHistory: { url, _ in recordedHistory.append(url) },
            presentFailure: { _, url in presentedFailures.append(url) },
            onSuperseded: { supersededCount += 1 }
        )
        RecentDocumentCommands.openURL(
            docB,
            sequencer: sequencer,
            resolve: { url, cb in cb(.success(url)) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            recordHistory: { url, _ in recordedHistory.append(url) },
            presentFailure: { _, url in presentedFailures.append(url) },
            onSuperseded: { supersededCount += 1 }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { recordedHistory.count == 3 })
        pendingOpenA?(nil, false, CocoaError(.fileReadNoPermission))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(presentedFailures.isEmpty, "F-02: Late openDocument failure must be discarded after newer activation")
        XCTAssertEqual(supersededCount, 3)
    }

    // MARK: - F-03 (P1): Update restoration consumes pending marker off main thread with bounded deadline

    func testF03_UpdateRestorationConsumesPendingMarkerOffMainThreadAndPreservesMarkerOnTimeoutOrSyncFailure() throws {
        let suite = "FluxMarkdown.R52F03.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let doc = isolation.rootDirectory.appendingPathComponent("post-update.md")
        try "# Post Update\n".write(to: doc, atomically: true, encoding: .utf8)

        final class MockOpener: DocumentOpening {
            var openedURLs: [URL] = []
            func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
                openedURLs.append(url)
                completionHandler(nil, false, nil)
            }
            func openDocument(_ sender: Any?) {}
        }

        // 1. Stalled preferences sync must not block main launch thread and must preserve `pendingUpdate`.
        let manager = UpdateRestorationManager(store: defaults)
        manager.saveLastOpenedFile(url: doc)
        manager.markUpdatePending()
        XCTAssertTrue(manager.waitForPendingPersistenceForTesting(timeout: 2.0),
                      "F-03 setup: wait for async marker setup writes before testing bounded consumption")

        let releaseBlockedSync = DispatchSemaphore(value: 0)
        let syncEntered = DispatchSemaphore(value: 0)
        defer { releaseBlockedSync.signal() }
        let stateLock = NSLock()
        var syncCalledOnMain = false
        var outcomes: [UpdateRestorationManager.PendingConsumptionOutcome] = []

        manager.pendingConsumptionTimeoutForTesting = 0.2
        manager.pendingSynchronizeForTesting = {
            if Thread.isMainThread {
                stateLock.lock()
                syncCalledOnMain = true
                stateLock.unlock()
            }
            syncEntered.signal()
            _ = releaseBlockedSync.wait(timeout: .now() + 5.0)
            return true
        }
        manager.pendingConsumptionOutcomeForTesting = { outcome in
            outcomes.append(outcome)
        }

        let opener = MockOpener()
        let start = Date()
        manager.restoreLastOpenedFile(controller: opener, delay: 0.01)
        let launchElapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(launchElapsed, 0.1, "F-03: restoreLastOpenedFile must return immediately on main thread")
        XCTAssertEqual(syncEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 2.0) { outcomes == [.timedOut] }, "F-03: Stalled sync must hit bounded timeout")
        stateLock.lock()
        let calledOnMainStep1 = syncCalledOnMain
        stateLock.unlock()
        XCTAssertFalse(calledOnMainStep1, "F-03: UserDefaults.synchronize must run off the main thread")
        XCTAssertTrue(manager.isUpdatePending(), "F-03: Pending marker must remain preserved when sync times out")

        // Unblock late sync and verify it does NOT clear the marker or perform a late restore.
        releaseBlockedSync.signal()
        XCTAssertTrue(manager.waitForPendingPersistenceForTesting(timeout: 2.0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(manager.isUpdatePending(), "F-03: Late sync completion after deadline must not clear preserved marker")
        XCTAssertTrue(opener.openedURLs.isEmpty)

        // 2. Failed synchronize() (returning false) also preserves the marker.
        outcomes.removeAll()
        manager.pendingConsumptionTimeoutForTesting = 2.0
        manager.pendingSynchronizeForTesting = {
            if Thread.isMainThread {
                stateLock.lock()
                syncCalledOnMain = true
                stateLock.unlock()
            }
            return false
        }
        manager.restoreLastOpenedFile(controller: opener, delay: 0.01)
        XCTAssertTrue(waitUntil(timeout: 2.0) { outcomes == [.syncFailed] })
        stateLock.lock()
        let calledOnMainStep2 = syncCalledOnMain
        stateLock.unlock()
        XCTAssertFalse(calledOnMainStep2)
        XCTAssertTrue(manager.isUpdatePending(), "F-03: Failed sync must preserve pending update marker")
        XCTAssertTrue(opener.openedURLs.isEmpty)

        // 3. Healthy off-main sync consumes the marker cleanly and restores the document.
        outcomes.removeAll()
        manager.pendingSynchronizeForTesting = {
            if Thread.isMainThread {
                stateLock.lock()
                syncCalledOnMain = true
                stateLock.unlock()
            }
            return true
        }
        manager.restoreLastOpenedFile(controller: opener, delay: 0.01)
        XCTAssertTrue(waitUntil(timeout: 2.0) { opener.openedURLs == [doc] },
                      "F-03: Healthy off-main consumption must restore saved document")
        stateLock.lock()
        let calledOnMainStep3 = syncCalledOnMain
        stateLock.unlock()
        XCTAssertFalse(calledOnMainStep3)
        XCTAssertFalse(manager.isUpdatePending(), "F-03: Healthy restore must consume pending update marker")
        XCTAssertEqual(outcomes, [.scheduled(doc.path)])
    }

    // MARK: - F-04 (P3): Welcome open panel and drop hint align with Info.plist Launch Services types

    func testF04_WelcomeOpenPanelAndDropHintAlignWithDeclaredDocumentTypesWithoutPlainTextDrift() throws {
        let openPanelTypes = DocumentContentTypes.openPanelContentTypes
        XCTAssertFalse(openPanelTypes.contains(.plainText),
                       "F-04: Welcome open panel must not advertise generic .txt/public.plain-text when Info.plist declares Markdown and TSV")
        XCTAssertTrue(openPanelTypes.contains(where: { $0.identifier == "net.daringfireball.markdown" }))
        XCTAssertTrue(openPanelTypes.contains(.tabSeparatedText))
        XCTAssertTrue(DocumentContentTypes.readableContentTypes.contains(.plainText),
                      "MarkdownDocument fallback readableContentTypes must continue accepting plainText")

        // Verify WelcomeView source and all 6 localization catalogs use the .md/.mdx/.tsv hint.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let welcomeSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/Markdown/WelcomeView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(welcomeSource.contains(".md/.mdx/.txt"),
                       "F-04: WelcomeView must not advertise .txt in drop hint")
        XCTAssertTrue(welcomeSource.contains("Drag & drop .md/.mdx/.tsv here"))

        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        for locale in locales {
            let stringsURL = repoRoot.appendingPathComponent("Sources/Markdown/\(locale).lproj/Localizable.strings")
            let raw = try String(contentsOf: stringsURL, encoding: .utf8)
            XCTAssertFalse(raw.contains(".md/.mdx/.txt"), "F-04: \(locale) catalog must not advertise .txt")
            XCTAssertTrue(raw.contains("\"Drag & drop .md/.mdx/.tsv here\""), "F-04: \(locale) catalog must contain updated drop hint key")
        }
    }
}
