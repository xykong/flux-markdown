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
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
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
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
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

    @MainActor
    func testQ62_01_AttachmentDeletePreservesNewerMergedNotesWhenManualCopyBoxVisibleOrHidden() async throws {
        for showManualCopyBox in [true, false] {
            let rootDir = try XCTUnwrap(isolation).rootDirectory
            let jobsDir = rootDir.appendingPathComponent("q62-01-jobs-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
            FeedbackAttachmentJob.directoryOverride = jobsDir

            let incident = ErrorIncident(kind: .renderer, source: .app)
            let draftA = IncidentDraft(incident)
            draftA.notes = "Notes A"
            draftA.textEditRevision = ErrorFeedback.nextEditRevision(for: incident.id)
            draftA.materialContext = FeedbackMaterialContext.captured(document: "# Doc A\n", url: nil, first: nil, last: nil)
            draftA.includeDocument = true

            // Stage a real local attachment job on disk for this incident inside isolated attachment dir.
            let zipURL = try draftA.prepareDocumentAttachment()
            let zipSHA = try XCTUnwrap(draftA.attachmentZipSHA256)
            let job = try FeedbackAttachmentJob.prepare(draftA, zip: zipURL, expectedZipSHA256: zipSHA)
            try job.save()
            draftA.preparedAttachmentJobKey = job.key
            draftA.attachmentURL = job.zip
            draftA.attachmentFingerprint = job.fingerprint
            draftA.attachmentZipSHA256 = job.zipSHA256
            draftA.attachmentZipVerified = true

            ErrorFeedback.isQuickLookProcessOverrideForTesting = false
            ErrorFeedback.showDraft(draftA, bringForward: false)
            let window = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
            defer { window.window?.isReleasedWhenClosed = false; window.close() }

            let isDeleteVisible = await waitUntilAsync(timeout: 2.0) { !window.isDeleteAttachmentHiddenForTesting }
            XCTAssertTrue(isDeleteVisible)

            if showManualCopyBox {
                window.copyToPasteboard = { _ in false }
                window.clickCopyReportForTesting()
                XCTAssertFalse(window.isManualCopyFallbackHiddenForTesting)
                XCTAssertTrue(window.manualCopyTextForTesting.contains("Notes A"))
            }

            let gateLock = NSLock()
            var revokeEntered = false
            var resumeContinuation: CheckedContinuation<Void, Never>?
            var alreadyReleased = false
            let releaseRevoke: () -> Void = {
                gateLock.lock()
                alreadyReleased = true
                let cont = resumeContinuation
                resumeContinuation = nil
                gateLock.unlock()
                cont?.resume()
            }
            defer { releaseRevoke() }

            await FeedbackAttachmentCoordinator.shared.setBeforeStagedRemoveHookForTesting {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    gateLock.lock()
                    revokeEntered = true
                    if alreadyReleased {
                        gateLock.unlock()
                        cont.resume()
                    } else {
                        resumeContinuation = cont
                        gateLock.unlock()
                    }
                }
            }

            // Start Delete -> pauses inside `beforeStagedRemoveHook` while `uploadTask != nil`.
            window.clickDeleteForTesting()
            let pausedInRevoke = await waitUntilAsync(timeout: 2.0) {
                gateLock.lock(); defer { gateLock.unlock() }
                return revokeEntered && window.isUploadingOrDeletingForTesting
            }
            XCTAssertTrue(pausedInRevoke)

            // Merge a newer same-incident material handoff with notes B & higher textEditRevision.
            let draftB = IncidentDraft(incident)
            draftB.notes = "Notes B"
            draftB.textEditRevision = ErrorFeedback.nextEditRevision(for: incident.id)
            draftB.explicitMaterialSelection = true
            draftB.materialRevision = draftA.materialRevision + 1
            draftB.materialContext = FeedbackMaterialContext.captured(document: "# Doc B\n", url: nil, first: nil, last: nil)
            let expectedRevB = draftB.textEditRevision
            ErrorFeedback.showDraft(draftB, bringForward: false)

            // Release staged deletion -> `.localDiscarded` must NOT clobber Notes B!
            await FeedbackAttachmentCoordinator.shared.setBeforeStagedRemoveHookForTesting(nil)
            releaseRevoke()
            let revokeFinished = await waitUntilAsync(timeout: 2.0) { !window.isUploadingOrDeletingForTesting }
            XCTAssertTrue(revokeFinished)

            let liveDraft = try XCTUnwrap(ErrorFeedback.cachedDraft(for: incident.id))
            XCTAssertEqual(liveDraft.notes, "Notes B", "Newer merged notes B must survive attachment deletion")
            XCTAssertEqual(liveDraft.textEditRevision, expectedRevB)
            XCTAssertEqual(window.notesTextForTesting, "Notes B")
            if showManualCopyBox {
                XCTAssertTrue(window.manualCopyTextForTesting.contains("Notes B"))
                XCTAssertFalse(window.manualCopyTextForTesting.contains("Notes A"))
            }
        }
    }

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

    @MainActor
    func testQ62_12_And_13_PreservedConflictsStayIndependentReportPreservedCopySavedAndSurviveDiagramErrors() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        draft.notes = "User report text"

        IncidentNotice.copyReportWriter = { _ in false }
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false

        let preservedA = rootDir.appendingPathComponent(".preserved-A.md")
        let preservedB = rootDir.appendingPathComponent(".preserved-B.md")
        try "Competing content A".write(to: preservedA, atomically: true, encoding: .utf8)
        try "Competing content B".write(to: preservedB, atomically: true, encoding: .utf8)
        let destA = rootDir.appendingPathComponent("destA.txt")
        let destB = rootDir.appendingPathComponent("destB.txt")
        let rescueDestA = rootDir.appendingPathComponent("rescued-A.md")
        let rescueDestB = rootDir.appendingPathComponent("rescued-B.md")

        var nextDest: URL = destA
        IncidentNotice.saveReportDestinationProvider = { nextDest }
        var nextConflictURL: URL = preservedA
        IncidentNotice.saveReportFileWriterForTesting = { _, _ in
            throw DestinationPublicationError.destinationChangedPreservingFile(
                nextConflictURL,
                isHiddenStaging: true
            )
        }

        var observedActions: [(url: URL, action: () -> Void)] = []
        IncidentNotice.preservedConflictObserverForTesting = { url, _, _, action in
            observedActions.append((url, action))
        }

        IncidentNotice.fallback(in: hostView, draft: draft)
        let fallbackNotice = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.last)
        // Trigger Copy Report (fails) -> reveals Save Report…
        fallbackNotice.performPrimaryRecoveryForTesting()

        let findSaveButton: () -> NSButton? = {
            func walk(_ v: NSView) -> [NSButton] {
                var out: [NSButton] = []
                if let b = v as? NSButton { out.append(b) }
                for s in v.subviews { out.append(contentsOf: walk(s)) }
                return out
            }
            return walk(fallbackNotice).first { $0.title == ErrorFeedback.text("Save Report…") }
        }
        let saveBtn = try XCTUnwrap(findSaveButton())

        // Trigger conflict A, then conflict B -> BOTH recovery buttons MUST remain independent!
        nextDest = destA
        nextConflictURL = preservedA
        saveBtn.performClick(nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { fallbackNotice.preservedConflictActionCountForTesting == 1 })

        nextDest = destB
        nextConflictURL = preservedB
        saveBtn.performClick(nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { fallbackNotice.preservedConflictActionCountForTesting == 2 })
        XCTAssertEqual(fallbackNotice.preservedConflictURLsForTesting, [preservedA, preservedB])

        // Rescue A first -> B's button MUST remain intact!
        nextDest = rescueDestA
        observedActions[0].action()
        XCTAssertTrue(waitUntil(timeout: 2.0) { fallbackNotice.preservedConflictActionCountForTesting == 1 })
        XCTAssertEqual(fallbackNotice.preservedConflictURLsForTesting, [preservedB])
        XCTAssertEqual(try String(contentsOf: rescueDestA, encoding: .utf8), "Competing content A")

        // Rescue B -> displays "Preserved copy saved." (NEVER "Report saved.") and survives language switch!
        nextDest = rescueDestB
        observedActions[1].action()
        XCTAssertTrue(waitUntil(timeout: 2.0) { fallbackNotice.preservedConflictActionCountForTesting == 0 })
        XCTAssertEqual(try String(contentsOf: rescueDestB, encoding: .utf8), "Competing content B")

        let allLabels: () -> [String] = {
            func walk(_ v: NSView) -> [String] {
                var out: [String] = []
                if let tf = v as? NSTextField { out.append(tf.stringValue) }
                for s in v.subviews { out.append(contentsOf: walk(s)) }
                return out
            }
            return walk(fallbackNotice)
        }
        XCTAssertTrue(allLabels().contains(ErrorFeedback.text("Preserved copy saved.")))
        XCTAssertFalse(allLabels().contains(ErrorFeedback.text("Report saved.")))

        // Language switch must keep localized "Preserved copy saved." rather than restoring old hidden-file warning.
        LocalizationManager.apply(languageCode: "de")
        fallbackNotice.refreshLocalization()
        XCTAssertTrue(allLabels().contains("Gesicherte Kopie gespeichert."))

        // Diagram variant: preserved-conflict diagram notice must NOT be replaced by a later ordinary diagram error!
        LocalizationManager.apply(languageCode: "en")
        let diagramHost = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        let conflictNotice = IncidentNotice.attach(
            to: diagramHost,
            incident: ErrorIncident(kind: .diagramExport, source: .app),
            guidance: "Another save changed the destination during export. The other saved file was preserved locally in a hidden temporary file. Save a visible copy so you do not lose it.",
            recoveryTitle: "Save Preserved Copy…",
            recovery: {},
            dismissesOnRecovery: false,
            noticeGroupKey: "preserved-conflict-diagram-\(UUID().uuidString)"
        )
        for _ in 0..<5 {
            _ = IncidentNotice.attach(
                to: diagramHost,
                incident: ErrorIncident(kind: .diagramExport, source: .app),
                recoveryTitle: "Try Again",
                recovery: {},
                noticeGroupKey: "diagram-export"
            )
        }
        let mounted = diagramHost.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertTrue(mounted.contains { $0 === conflictNotice },
                      "Preserved-conflict diagram notice must survive ordinary diagram failures and notice-cap pressure")
    }

    // MARK: - Q-F14 (P2): Retrying direct host browser launch clears the launch-failure fallback overlay

    @MainActor
    func testQ62_14_HostDirectBrowserLaunchRetryClearsFallbackOverlayAndRespectsDocumentSwitch() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        let token1 = UUID()
        IncidentNotice.setDocumentToken(token1, for: hostView)

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let notice = IncidentNotice.attach(to: hostView, incident: incident, recoveryTitle: "Reload", recovery: {})

        var shouldOpen = false
        var openedCount = 0
        ErrorFeedback.defaultOpenURLForTesting = { _ in
            openedCount += 1
            return shouldOpen
        }

        // 1. First click fails -> mounts fallback overlay on top.
        notice.triggerReportForTesting()
        let fallback = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.last)
        XCTAssertTrue(fallback !== notice)
        XCTAssertEqual(openedCount, 1)

        // 2. Retry Report This Problem on the fallback with opener returning true -> fallback MUST dismiss!
        shouldOpen = true
        fallback.triggerReportForTesting()
        XCTAssertEqual(openedCount, 2)
        XCTAssertNil(fallback.superview, "Accepted direct host launch retry must dismiss the matching launch-failure overlay")
        XCTAssertFalse(notice.isHidden, "Original underlying notice restores cleanly")

        // 3. Control: replacing document token during launch prevents a stale launch confirmation from touching the new document.
        shouldOpen = false
        let incident2 = ErrorIncident(kind: .renderer, source: .app)
        let notice2 = IncidentNotice.attach(to: hostView, incident: incident2, recoveryTitle: "Reload", recovery: {})
        notice2.triggerReportForTesting()
        let fallback2 = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.last)
        XCTAssertTrue(fallback2 !== notice2)
        ErrorFeedback.defaultOpenURLForTesting = { _ in
            // Simulate document switch happening while browser launch executes.
            IncidentNotice.setDocumentToken(UUID(), for: hostView)
            return true
        }
        fallback2.triggerReportForTesting()
        // Document token changed mid-launch -> host-bound handler ignores dismissal!
        XCTAssertNotNil(fallback2.superview)
    }

    // MARK: - Q-F15 (P2): Replacement attachment merge preserves auto-generated summary provenance for diagnostics opt-out

    @MainActor
    func testQ62_15_ReplacementAttachmentMergePreservesAutoGeneratedSummaryProvenance() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        let incident = ErrorIncident(kind: .renderer, source: .app)

        // Seed cached draft with manually edited notes and NO generated-summary marker.
        let cached = IncidentDraft(incident)
        cached.restoreNotes("Prior manual notes for job A")
        cached.preparedAttachmentJobKey = "job-key-A"
        ErrorFeedback.showDraft(cached, bringForward: false)
        let win = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        defer { win.window?.isReleasedWhenClosed = false; win.close() }

        // Open a replacement restored attachment job with distinct key B, diagnostics enabled,
        // and untouched auto-generated default notes containing the app version.
        let replacement = IncidentDraft(incident)
        replacement.includeDiagnostics = true
        replacement.prepareDefaultContent()
        XCTAssertTrue(replacement.isUsingAutoGeneratedDefaultNotes)
        XCTAssertTrue(replacement.notes.contains("App version:"))
        replacement.preparedAttachmentJobKey = "job-key-B"

        ErrorFeedback.showDraft(replacement, bringForward: false)
        let live = try XCTUnwrap(ErrorFeedback.cachedDraft(for: incident.id))
        XCTAssertTrue(live.isUsingAutoGeneratedDefaultNotes, "Replacement job merge must preserve generated-summary provenance")
        XCTAssertTrue(live.notes.contains("App version:"))

        // Toggle diagnostics OFF -> untouched generated notes MUST drop the App version line!
        live.includeDiagnostics = false
        XCTAssertFalse(live.notes.contains("App version:"), "Opting out of diagnostics must remove generated environment line")
        XCTAssertFalse(live.finalReportText.contains("App version:"))

        // Toggle diagnostics back ON -> generated environment line returns!
        live.includeDiagnostics = true
        XCTAssertTrue(live.notes.contains("App version:"))

        // Control: manually edited notes containing "App version:" survive toggling diagnostics off!
        live.restoreNotes("Manual note: App version: 9.9.9")
        live.includeDiagnostics = false
        XCTAssertEqual(live.notes, "Manual note: App version: 9.9.9")
    }

    // MARK: - Q-F16 (P2): Quick Look 16 KB encoded overflow does not falsely blame the 8,000-byte notes limit

    @MainActor
    func testQ62_16_QuickLookEncodedPayloadOverflowDistinguishes16KBFrom8000ByteLimitAcrossLocales() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let incident = ErrorIncident(kind: .renderer, source: .quicklook)

        // 1. 8,000 plain ASCII letters fit both raw 8,000-byte and 16 KB encoded limits.
        let plainDraft = IncidentDraft(incident)
        plainDraft.notes = String(repeating: "a", count: 8000)
        XCTAssertNil(ErrorFeedback.quickLookFeedbackRequestLimitViolation(plainDraft, review: false, materialReview: false))

        // 2. 8,000 ASCII double quotes fit raw 8,000 bytes, yet JSON escaping expands past 16,384 bytes -> `.encodedPayloadExceeded`!
        let quoteDraft = IncidentDraft(incident)
        quoteDraft.notes = String(repeating: "\"", count: 8000)
        XCTAssertEqual(
            ErrorFeedback.quickLookFeedbackRequestLimitViolation(quoteDraft, review: false, materialReview: false),
            .encodedPayloadExceeded
        )

        // 3. 8,001 plain letters genuinely exceed raw 8,000-byte notes limit -> `.notesExceeded`.
        let overRawDraft = IncidentDraft(incident)
        overRawDraft.notes = String(repeating: "a", count: 8001)
        XCTAssertEqual(
            ErrorFeedback.quickLookFeedbackRequestLimitViolation(overRawDraft, review: false, materialReview: false),
            .notesExceeded
        )

        // 4. Verify rendered message & absence of Continue Without Fragment button in all 6 locales!
        let win = IncidentReportWindow(draft: quoteDraft)
        defer { win.window?.isReleasedWhenClosed = false; win.close() }
        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            win.presentQuickLookPayloadSizeError(for: .directGitHub, violation: .encodedPayloadExceeded)
            XCTAssertTrue(win.isHostHandoffRetryButtonHiddenForTesting, "Encoded overflow without sample must not offer Continue Without Fragment (\(lang))")
            XCTAssertFalse(win.statusTextForTesting.contains("8,000") || win.statusTextForTesting.contains("8.000"),
                           "16 KB encoded overflow must not blame the 8,000-byte limit in locale \(lang): \(win.statusTextForTesting)")
            XCTAssertTrue(win.statusTextForTesting.contains("16"),
                          "Encoded overflow message must mention the 16 KB limit in locale \(lang): \(win.statusTextForTesting)")
        }
    }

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
