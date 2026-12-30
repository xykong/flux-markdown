import XCTest
import AppKit
import WebKit

final class Round62SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r62-ql-shared")
        ReadingJourneyStore.sharedOverrideForTesting = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        RecentDocumentHistory.moveProbeTimeoutForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.reportPrepared = nil
        FeedbackAttachmentJob.directoryOverride = nil
        FeedbackMaterialContext.LineIndex.referenceFormulaScanCountForTesting = 0
        FeedbackMaterialContext.LineIndex.referenceFormulaScanRanOnMainThreadForTesting = false
        if let iso = isolation {
            LocalizationManager.resetForTesting(defaults: iso.defaults)
            LocalizationManager.resourceBundleProvider = { Bundle(for: Round62SharedAndQuickLookTests.self) }
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
    }

    override func tearDownWithError() throws {
        ReadingJourneyStore.sharedOverrideForTesting = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        RecentDocumentHistory.moveProbeTimeoutForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.reportPrepared = nil
        FeedbackAttachmentJob.directoryOverride = nil
        if let iso = isolation {
            LocalizationManager.resetForTesting(defaults: iso.defaults)
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        try super.tearDownWithError()
    }

    private func makeIsolatedDefaults(_ suffix: String) throws -> UserDefaults {
        let suite = "Round62.\(suffix).\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            throw TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable(suite)
        }
        isolatedDefaultSuites.append(suite)
        return d
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 2.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 2.0, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return predicate()
    }

    // MARK: - Q-F01 (P1): Attachment delete must not write stale editor notes A back over merged handoff notes B


    // MARK: - Q-F02 (P1): Legacy scroll fallback waits for ReadingJourney disk hydration and never overwrites disk record

    @MainActor
    func testQ62_02_LegacyScrollWaitsForReadingJourneyDiskHydrationSoDiskRecordWins() throws {
        let localDefaults = try makeIsolatedDefaults("q62-02-local")
        let readingDefaults = try makeIsolatedDefaults("q62-02-reading")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("q62-02.md")
        try "# Doc\n\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let docPath = ReadingJourneyStore.path(docURL)

        let sharedStore = SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("q62-02-shared.plist"))
        let localPrefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: false
        )
        localPrefs.setScrollPosition(for: docURL.path, value: 600)

        let diskSnap = ReadingSnapshot(id: "sec-9", hash: "h9", index: 9, top: 12, scrollY: 1640, zoom: 1.5)
        struct SeedEntry: Codable { var path: String; var state: ReadingSnapshot }
        let seeded = try JSONEncoder().encode([SeedEntry(path: docPath, state: diskSnap)])

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }
        let readingStore = ReadingJourneyStore(
            defaults: readingDefaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 0.05 // Let watchdog fire while disk loader stays gated!
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(readingStore.isAwaitingInitialDiskHydration)
        ReadingJourneyStore.sharedOverrideForTesting = readingStore

        let vc = PreviewViewController()
        vc.appearancePreferences = localPrefs
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.setDocumentGenerationForTesting(100, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.setCurrentURLForTesting(docURL)
        vc.setPendingMarkdownForTesting("# Doc\n\nBody\n")

        var legacyApplied: [Double] = []
        var semanticApplied: [ReadingSnapshot] = []
        vc.legacyScrollAppliedForTesting = { legacyApplied.append($0) }
        vc.readingRestoreAppliedForTesting = { semanticApplied.append($0) }
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed", "documentGeneration": vc.currentFeedbackScopeForTesting, "renderVersion": 1]]))
        }

        let rendered = expectation(description: "preview rendered")
        vc.triggerPreviewRenderForTesting { _ in rendered.fulfill() }
        wait(for: [rendered], timeout: 2.0)

        // Wait past the 100 ms legacy fallback delay while ReadingJourneyStore is still hydrating!
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        XCTAssertTrue(legacyApplied.isEmpty, "Legacy scroll 600 must NOT preempt a hydrating ReadingJourney disk record")

        // Release disk loader -> semantic snapshot 1640 @ 1.5x MUST win!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !readingStore.isAwaitingInitialDiskHydration && semanticApplied.count == 1 })
        XCTAssertEqual(semanticApplied.first?.scrollY, 1640)
        XCTAssertEqual(semanticApplied.first?.zoom, 1.5)
        XCTAssertTrue(legacyApplied.isEmpty)
        XCTAssertEqual(readingStore.state(canonicalPath: docPath)?.scrollY, 1640)
    }

    // MARK: - Q-F03 (P1): Quit flush drains late preference revision B edited while write A is in flight

    @MainActor
    func testQ62_03_DetailedQuitFlushDrainsLatePreferenceRevisionEditedDuringInFlightWrite() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let plistURL = rootDir.appendingPathComponent("q62-03-shared.plist")
        let localDefaults = try makeIsolatedDefaults("q62-03-local")
        let store = SharedPreferenceStore(fileURL: plistURL)
        let prefs = AppearancePreference(
            sharedStore: store,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: false
        )

        let writeAEntered = DispatchSemaphore(value: 0)
        let writeARelease = DispatchSemaphore(value: 0)
        defer { writeARelease.signal() }
        var syncCalls = 0
        store.afterDiskReadBeforeWriteInSynchronize = {
            syncCalls += 1
            if syncCalls == 1 {
                writeAEntered.signal()
                _ = writeARelease.wait(timeout: .now() + 2.0)
            }
        }

        // Edit A -> start detailed quit flush -> pause A before disk write!
        prefs.setAppearance(.dark, source: .settings)
        var flushResult: AppearancePreference.SharedPreferenceFlushResult?
        let flushDone = expectation(description: "quit flush finished")
        prefs.flushSharedPreferencesDetailedAsync(timeout: 2.0) { res in
            flushResult = res
            flushDone.fulfill()
        }
        XCTAssertEqual(writeAEntered.wait(timeout: .now() + 2.0), .success)

        // Inject later edit B (same key) AND an unrelated key while write A is still in flight!
        prefs.setAppearance(.light, source: .settings)
        prefs.baseFontSize = 20

        // Release write A -> quit flush MUST detect dirty B & baseFontSize and drain them before succeeding!
        writeARelease.signal()
        wait(for: [flushDone], timeout: 3.0)
        XCTAssertEqual(flushResult?.preferencesSaved, true)
        XCTAssertFalse(prefs.hasPendingPreferencePlistWrites)

        let coldReader = SharedPreferenceStore(fileURL: plistURL)
        XCTAssertEqual(coldReader.string(forKey: "preferredAppearanceMode"), AppearanceMode.light.rawValue)
        XCTAssertEqual(coldReader.object(forKey: "baseFontSize") as? Double, 20.0)

        // Control: when deadline runs out while late edit C stays blocked, flush MUST return preferencesSaved == false!
        let writeCEntered = DispatchSemaphore(value: 0)
        let writeCRelease = DispatchSemaphore(value: 0)
        defer { writeCRelease.signal() }
        var blockedOnce = false
        store.afterDiskReadBeforeWriteInSynchronize = {
            if !blockedOnce {
                blockedOnce = true
                writeCEntered.signal()
                _ = writeCRelease.wait(timeout: .now() + 2.0)
            }
        }
        prefs.setAppearance(.dark, source: .settings)
        var timedOutResult: AppearancePreference.SharedPreferenceFlushResult?
        let timeoutDone = expectation(description: "tight quit flush timed out")
        prefs.flushSharedPreferencesDetailedAsync(timeout: 0.08) { res in
            timedOutResult = res
            timeoutDone.fulfill()
        }
        XCTAssertEqual(writeCEntered.wait(timeout: .now() + 1.0), .success)
        prefs.setAppearance(.system, source: .settings)
        wait(for: [timeoutDone], timeout: 2.0)
        XCTAssertEqual(timedOutResult?.preferencesSaved, false)
        writeCRelease.signal()
    }

    // MARK: - Q-F04 (P2): Fresh render adopts snapshot zoom so first pinch continues smoothly from 2.0

    @MainActor
    func testQ62_04_PreviewAndSourceRenderAdoptSnapshotZoomForFirstPinchAndRespectUserZoom() throws {
        let readingDefaults = try makeIsolatedDefaults("q62-04-reading")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("q62-04.md")
        try "# Zoom Doc\n\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let docPath = ReadingJourneyStore.path(docURL)

        let readingStore = ReadingJourneyStore(defaults: readingDefaults, deferInitialLoad: false)
        readingStore.save(ReadingSnapshot(id: "sec", hash: "h", index: 1, top: 0, scrollY: 120, zoom: 2.0), for: docURL, canonicalPath: docPath)
        ReadingJourneyStore.sharedOverrideForTesting = readingStore

        let vc = PreviewViewController()
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.setCurrentURLForTesting(docURL)
        vc.setPendingMarkdownForTesting("# Zoom Doc\n\nBody\n")

        // 1. Preview render with inline snapshot zoom 2.0 while native global zoom starts at 1.0.
        let webView = try XCTUnwrap(vc.webViewForTesting)
        webView.adoptReadingZoom(1.0, fromUserInteraction: false)
        vc.setDocumentGenerationForTesting(200, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed", "documentGeneration": vc.currentFeedbackScopeForTesting, "renderVersion": 1, "readingZoom": 2.0]]))
        }
        let previewDone = expectation(description: "preview completed")
        vc.triggerPreviewRenderForTesting { _ in previewDone.fulfill() }
        wait(for: [previewDone], timeout: 2.0)

        XCTAssertEqual(webView.readingZoom, 2.0, accuracy: 0.001, "Native readingZoom must adopt inline snapshot zoom 2.0")
        let firstPinchTarget = NativeMagnifyingWebView.targetMagnification(current: webView.readingZoom, delta: 0.1)
        XCTAssertEqual(firstPinchTarget, 2.2, accuracy: 0.001)

        // 2. Source render with inline snapshot zoom 2.0 while native global zoom starts at 1.0.
        webView.adoptReadingZoom(1.0, fromUserInteraction: false)
        vc.setDocumentGenerationForTesting(201, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("renderSource(") {
                cb(["ok": true, "status": "completed", "readingZoom": 2.0], nil)
            } else {
                cb(nil, nil)
            }
        }
        let sourceDone = expectation(description: "source completed")
        vc.triggerSourceRenderForTesting { _ in sourceDone.fulfill() }
        wait(for: [sourceDone], timeout: 2.0)
        XCTAssertEqual(webView.readingZoom, 2.0, accuracy: 0.001)

        // 3. Control: User zoom during render must NOT be overwritten by snapshot zoom 2.0.
        webView.adoptReadingZoom(1.0, fromUserInteraction: false)
        vc.setDocumentGenerationForTesting(202, canonicalPath: docPath, appliedReadingSnapshot: false)
        var heldCB: ((Any?, Error?) -> Void)?
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("renderSource(") {
                heldCB = cb
            } else {
                cb(nil, nil)
            }
        }
        let sourceDone2 = expectation(description: "source with user zoom completed")
        vc.triggerSourceRenderForTesting { _ in sourceDone2.fulfill() }
        XCTAssertTrue(waitUntil(timeout: 2.0) { heldCB != nil })
        webView.adoptReadingZoom(1.5, fromUserInteraction: true)
        heldCB?(["ok": true, "status": "completed", "readingZoom": 2.0], nil)
        wait(for: [sourceDone2], timeout: 2.0)
        XCTAssertEqual(webView.readingZoom, 1.5, accuracy: 0.001)
    }

    // MARK: - Q-F06 (P2): Slow local preference loading restores legacy scroll once and never writes 0 on close

    @MainActor
    func testQ62_06_SlowLocalDefaultsHydrationRestoresLegacyScrollOnceAndDoesNotOverwriteWithZeroOnClose() throws {
        let localDefaults = try makeIsolatedDefaults("q62-06-local")
        let readingDefaults = try makeIsolatedDefaults("q62-06-reading")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("q62-06.md")
        try "# Slow Local\n\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let docPath = ReadingJourneyStore.path(docURL)

        let localEntered = DispatchSemaphore(value: 0)
        let localRelease = DispatchSemaphore(value: 0)
        defer { localRelease.signal() }
        let sharedStore = SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("q62-06-shared.plist"))
        let localPrefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: true,
            localStoreArrayReaderForTesting: { key in
                if key == "markdownScrollPositions" {
                    localEntered.signal()
                    _ = localRelease.wait(timeout: .now() + 2.0)
                    return [["path": docURL.path, "scrollY": 720.0]]
                }
                return nil
            }
        )
        XCTAssertEqual(localEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertFalse(localPrefs.hasHydratedLocalScrollPositions)

        let readingStore = ReadingJourneyStore(defaults: readingDefaults, deferInitialLoad: false)
        ReadingJourneyStore.sharedOverrideForTesting = readingStore

        let vc = PreviewViewController()
        vc.appearancePreferences = localPrefs
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.setDocumentGenerationForTesting(300, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.setCurrentURLForTesting(docURL)
        vc.setPendingMarkdownForTesting("# Slow Local\n\nBody\n")

        var legacyApplied: [Double] = []
        vc.legacyScrollAppliedForTesting = { legacyApplied.append($0) }
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed", "documentGeneration": vc.currentFeedbackScopeForTesting, "renderVersion": 1]]))
        }

        let rendered = expectation(description: "preview rendered before local hydration")
        vc.triggerPreviewRenderForTesting { _ in rendered.fulfill() }
        wait(for: [rendered], timeout: 2.0)

        // Legacy fallback MUST remain unresolved and suppress automatic zero saves while local defaults load!
        XCTAssertNotEqual(vc.legacyScrollFallbackResolvedDocGenForTesting, 300)
        let autoZeroBody: [String: Any] = [
            "action": "save",
            "generation": vc.currentFeedbackScopeForTesting,
            "documentId": ReadingJourneyStore.documentID(canonicalPath: docPath),
            "automatic": true,
            "state": ["id": "top", "hash": "z", "index": 0, "top": 0.0, "scrollY": 0.0, "zoom": 1.0]
        ]
        _ = vc.handleReadingJourneyBodyForTesting(autoZeroBody, store: readingStore)
        XCTAssertNil(readingStore.state(canonicalPath: docPath))

        // Release local defaults hydration -> legacy offset 720 MUST restore exactly once!
        localRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { localPrefs.hasHydratedLocalScrollPositions && legacyApplied == [720.0] })
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(legacyApplied, [720.0])
    }

    // MARK: - Q-F07 (P2): Initial Source render consumes legacy offset once (and skips after Follow top reset)

    @MainActor
    func testQ62_07_InitialSourceRenderConsumesLegacyOffsetOnce() throws {
        let localDefaults = try makeIsolatedDefaults("q62-07-local")
        let readingDefaults = try makeIsolatedDefaults("q62-07-reading")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("q62-07.md")
        try "# Source Legacy\n\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let docPath = ReadingJourneyStore.path(docURL)

        let sharedStore = SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("q62-07-shared.plist"))
        let localPrefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: false
        )
        localPrefs.setScrollPosition(for: docURL.path, value: 540)
        let readingStore = ReadingJourneyStore(defaults: readingDefaults, deferInitialLoad: false)
        ReadingJourneyStore.sharedOverrideForTesting = readingStore

        let vc = PreviewViewController()
        vc.appearancePreferences = localPrefs
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.setDocumentGenerationForTesting(400, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.setCurrentURLForTesting(docURL)
        vc.setPendingMarkdownForTesting("# Source Legacy\n\nBody\n")

        var legacyApplied: [Double] = []
        vc.legacyScrollAppliedForTesting = { legacyApplied.append($0) }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("renderSource(") {
                cb(["ok": true, "status": "completed"], nil)
            } else {
                cb(nil, nil)
            }
        }

        let sourceDone = expectation(description: "initial source render")
        vc.triggerSourceRenderForTesting { _ in sourceDone.fulfill() }
        wait(for: [sourceDone], timeout: 2.0)

        XCTAssertTrue(waitUntil(timeout: 1.5) { legacyApplied == [540.0] })
        XCTAssertEqual(vc.legacyScrollFallbackResolvedDocGenForTesting, 400)
    }

    // MARK: - Q-F08 (P2): RecentDocumentHistory quit barrier includes admitted/queued rename probes and removal write

    @MainActor
    func testQ62_08_RecentDocumentHistoryQuitBarrierWaitsForMoveProbeAndRemovalWrite() throws {
        let defaults = try makeIsolatedDefaults("q62-08")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let fileA = rootDir.appendingPathComponent("a.md")
        let fileB = rootDir.appendingPathComponent("b.md")
        let fileC = rootDir.appendingPathComponent("c.md")
        let fileD = rootDir.appendingPathComponent("d.md")

        var writtenSnapshots: [[String]] = []
        let writeLock = NSLock()
        let history = RecentDocumentHistory(
            defaults: defaults,
            limit: 3,
            deferDefaultsIO: true,
            defaultsReaderForTesting: { [fileA.path, fileC.path, fileD.path] }
        )
        history.defaultsWriterForTesting = { paths in
            writeLock.lock()
            writtenSnapshots.append(paths)
            writeLock.unlock()
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { history.urls.map(\.path) == [fileA.path, fileC.path, fileD.path] })

        let probeEntered = DispatchSemaphore(value: 0)
        let probeRelease = DispatchSemaphore(value: 0)
        defer { probeRelease.signal() }
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            probeEntered.signal()
            _ = probeRelease.wait(timeout: .now() + 2.0)
            return true // confirmed rename
        }

        history.recordMountedDocumentURLChange(from: fileA, to: fileB)
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 2.0), .success)

        // Wait until the provisional write `[B, A, C]` has finished on ioQueue.
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            writeLock.lock(); defer { writeLock.unlock() }
            return writtenSnapshots.count >= 1
        })
        // Even though the provisional write finished, the move probe is still in flight!
        XCTAssertTrue(history.hasPendingPersistence)

        var waiterOutcomes: [Bool] = []
        history.waitForPendingPersistenceAsync(timeout: 2.0) { waiterOutcomes.append($0) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(waiterOutcomes.isEmpty, "Quit barrier must NOT resolve while rename probe is unsettled")

        // Release classifier -> removes A, recovers displaced D, writes `[B, C, D]`, then resolves waiter ONCE!
        probeRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { waiterOutcomes.count == 1 })
        XCTAssertEqual(waiterOutcomes, [true])
        XCTAssertFalse(history.hasPendingPersistence)
        writeLock.lock()
        let finalWritten = writtenSnapshots.last
        writeLock.unlock()
        XCTAssertEqual(finalWritten, [fileB.path, fileC.path, fileD.path])

        // Control: tight timeout while probe is still held returns false cleanly once.
        let entered2 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        defer { release2.signal() }
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            entered2.signal()
            _ = release2.wait(timeout: .now() + 2.0)
            return false
        }
        let fileE = rootDir.appendingPathComponent("e.md")
        history.recordMountedDocumentURLChange(from: fileB, to: fileE)
        XCTAssertEqual(entered2.wait(timeout: .now() + 2.0), .success)
        var timeoutOutcomes: [Bool] = []
        history.waitForPendingPersistenceAsync(timeout: 0.05) { timeoutOutcomes.append($0) }
        XCTAssertTrue(waitUntil(timeout: 1.0) { timeoutOutcomes.count == 1 })
        XCTAssertEqual(timeoutOutcomes, [false])
        release2.signal()
    }

    // MARK: - Q-F09 (P2): Window frame write never disappears between completion and local sync registration

    @MainActor
    func testQ62_09_WindowFrameWriteHasNoGapBetweenCompletionAndLocalSync() throws {
        let localDefaults = try makeIsolatedDefaults("q62-09-local")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let sharedStore = SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("q62-09-shared.plist"))
        let prefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: true
        )
        prefs.hostWindowFrameDebounceForTesting = 0.02

        let pauseEntered = DispatchSemaphore(value: 0)
        let pauseRelease = DispatchSemaphore(value: 0)
        defer { pauseRelease.signal() }
        prefs.afterFrameSyncRegisteredBeforePublishForTesting = {
            pauseEntered.signal()
            _ = pauseRelease.wait(timeout: .now() + 2.0)
        }
        prefs.localStoreSynchronizeForTesting = { false }

        prefs.hostWindowFrame = CGRect(x: 100, y: 120, width: 900, height: 700)
        XCTAssertEqual(pauseEntered.wait(timeout: .now() + 2.0), .success)

        // During the exact transition between sync registration and frame completion publish,
        // `hasPendingLocalPreferenceWrites` MUST stay true and flush MUST surface sync failure!
        XCTAssertTrue(prefs.hasPendingLocalPreferenceWrites)

        var flushOK: Bool?
        let flushDone = expectation(description: "local flush surfaces failure")
        prefs.flushLocalPreferencesAsync(timeout: 2.0) { ok in
            flushOK = ok
            flushDone.fulfill()
        }
        pauseRelease.signal()
        wait(for: [flushDone], timeout: 2.0)
        XCTAssertEqual(flushOK, false)
    }

    // MARK: - Q-F10 (P2): Cancelled queued diagram copies release SVG and skip XML validation

    @MainActor
    func testQ62_10_CancelledQueuedDiagramCopiesSkipValidationWhileConfirmedSaveProceeds() throws {
        let service = DiagramExportService()
        service.rasterizeOverride = { _, cb in
            cb(.success(Data([0x89, 0x50, 0x4E, 0x47])))
            return nil
        }

        let validSVG = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"20\"><rect width=\"40\" height=\"20\"/></svg>"
        let blockAEntered = DispatchSemaphore(value: 0)
        let blockARelease = DispatchSemaphore(value: 0)
        defer { blockARelease.signal() }
        let countLock = NSLock()
        var validationCount = 0
        service.onValidationThreadForTesting = { isMain in
            XCTAssertFalse(isMain)
            countLock.lock()
            validationCount += 1
            let n = validationCount
            countLock.unlock()
            if n == 1 {
                blockAEntered.signal()
                _ = blockARelease.wait(timeout: .now() + 2.0)
            }
        }

        var outcomesA: [Result<Data, Error>] = []
        var outcomesB: [Result<Data, Error>] = []
        var outcomesC: [Result<Data, Error>] = []
        var outcomesSave: [Result<Data, Error>] = []

        let reqA = DiagramExportRequest(id: "1", generation: "g1", action: "copy", svg: validSVG)
        let reqB = DiagramExportRequest(id: "2", generation: "g1", action: "copy", svg: validSVG)
        let reqC = DiagramExportRequest(id: "3", generation: "g1", action: "copy", svg: validSVG)
        let reqSave = DiagramExportRequest(id: "4", generation: "g1", action: "svg", svg: validSVG)

        service.prepareData(reqA) { outcomesA.append($0) }
        XCTAssertEqual(blockAEntered.wait(timeout: .now() + 2.0), .success)

        // Submit confirmed save S, then copy B, then copy C superseding B before B starts validation!
        service.prepareData(reqSave) { outcomesSave.append($0) }
        service.prepareData(reqB) { outcomesB.append($0) }
        service.prepareData(reqC) { outcomesC.append($0) }

        blockARelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            outcomesA.count == 1 && outcomesB.count == 1 && outcomesC.count == 1 && outcomesSave.count == 1
        })

        // B was superseded before validation -> only A, S, and C ever entered XML validation (count == 3, NOT 4)!
        countLock.lock()
        let finalValidations = validationCount
        countLock.unlock()
        XCTAssertEqual(finalValidations, 3, "Superseded queued copy B must skip XML validation completely")
        if case .failure(let err) = outcomesB[0] {
            XCTAssertEqual((err as? CocoaError)?.code, .userCancelled)
        } else {
            XCTFail("Expected B to cancel")
        }
        if case .success = outcomesC[0] {} else { XCTFail("Expected C to succeed") }
        if case .success = outcomesSave[0] {} else { XCTFail("Expected independent save S to succeed") }
    }

    // MARK: - Q-F11 (P2): Recording formula errors avoids whole-document regex scan on the UI thread

    @MainActor
    func testQ62_11_RendererFormulaErrorCaptureNeverRunsWholeDocumentScanOnMainThread() {
        let formulas = (1...200).map { "$$\nx_\($0) = \($0)\n$$" }.joined(separator: "\n\n")
        let doc = "See \\eqref{eq-target}\n\n\(formulas)\n\n$$\ny = 42 \\label{eq-target}\n$$\n"
        let registry = RendererErrorRegistry()
        registry.sourceContext = { (doc, nil) }
        let gen = registry.scope.uuidString

        FeedbackMaterialContext.LineIndex.referenceFormulaScanCountForTesting = 0
        FeedbackMaterialContext.LineIndex.referenceFormulaScanRanOnMainThreadForTesting = false

        _ = registry.receive([
            "action": "record",
            "kind": "math",
            "generation": gen,
            "id": "1",
            "lineStart": 1,
            "lineEnd": 1,
        ])
        _ = registry.receive([
            "action": "record",
            "kind": "math",
            "generation": gen,
            "id": "2",
            "lineStart": 1,
            "lineEnd": 1,
        ])

        // Immediately after main-thread registration: ZERO main-thread whole-document scan, original sample preserved!
        XCTAssertFalse(FeedbackMaterialContext.LineIndex.referenceFormulaScanRanOnMainThreadForTesting)
        XCTAssertEqual(registry.materialContextForTesting(id: "1")?.sample, "See \\eqref{eq-target}")

        // Wait for single coalesced background label index enrichment.
        XCTAssertTrue(waitUntil(timeout: 10.0) {
            (registry.materialContextForTesting(id: "1")?.sample?.contains("\\label{eq-target}") ?? false)
            && (registry.materialContextForTesting(id: "2")?.sample?.contains("\\label{eq-target}") ?? false)
        })
        XCTAssertFalse(FeedbackMaterialContext.LineIndex.referenceFormulaScanRanOnMainThreadForTesting)
        XCTAssertEqual(FeedbackMaterialContext.LineIndex.referenceFormulaScanCountForTesting, 1,
                       "Both formula records on the same frozen snapshot must share ONE off-main label scan")
        XCTAssertLessThanOrEqual(registry.materialContextForTesting(id: "1")?.sample?.utf8.count ?? 99999, 6000)
    }

    // MARK: - Q-F12 & Q-F13 (P2): Independent fallback preserved conflicts + "Preserved copy saved." + diagram conflict protection


    // MARK: - Q-F14 (P2): Retrying direct host browser launch clears the launch-failure fallback overlay


    // MARK: - Q-F15 (P2): Replacement attachment merge preserves auto-generated summary provenance for diagnostics opt-out


    // MARK: - Q-F16 (P2): Quick Look 16 KB encoded overflow does not falsely blame the 8,000-byte notes limit


    // MARK: - Q-F17 (P3): German Quick Look recovery strings use consistent informal register

    func testQ62_17_GermanQuickLookCatalogUsesConsistentInformalRegister() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let deURL = root.appendingPathComponent("Sources/MarkdownPreview/de.lproj/Localizable.strings")
        let data = try Data(contentsOf: deURL)
        let dict = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])

        let formalRegex = try NSRegularExpression(pattern: #"\b(Sie|Ihnen|Ihr|Ihre|Ihrem|Ihren|Ihrer)\b"#)
        for (key, value) in dict {
            let range = NSRange(value.startIndex..., in: value)
            XCTAssertNil(
                formalRegex.firstMatch(in: value, range: range),
                "Quick Look de.lproj must use consistent informal register (found formal pronoun in key '\(key)'): \(value)"
            )
        }
        // Spot-check key flow transitions and format substitutions.
        XCTAssertTrue(dict["Showing the first %1$@ of %2$@; the rest is not shown. Click Follow Changes to see the end."]?.contains("%1$@") == true)
        XCTAssertTrue(dict["Showing the first %1$@ of %2$@; the rest is not shown. Click Follow Changes to see the end."]?.contains("%2$@") == true)
        XCTAssertEqual(
            dict["Could not check the file size in time before opening FluxMarkdown. Try again, or reveal the file in Finder."],
            "Die Dateigröße konnte vor dem Öffnen von FluxMarkdown nicht rechtzeitig geprüft werden. Versuche es erneut oder zeige die Datei im Finder an."
        )
        XCTAssertEqual(dict["Preserved copy saved."], "Gesicherte Kopie gespeichert.")
    }
}
