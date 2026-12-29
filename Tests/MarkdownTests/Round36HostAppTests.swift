import AppKit
import Foundation
import WebKit
import XCTest

private final class R36FollowUpMockProtocol: URLProtocol {
    private static let lock = NSLock()
    static var handler: ((URLRequest) -> (status: Int, headers: [String: String], body: Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
        guard let fn else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, headers, body) = fn(req)
            let response = HTTPURLResponse(
                url: req.url ?? URL(string: "https://api.github.com")!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 36 Wave R36-3 (Host App & CLI: H-01..H-26).
final class Round36HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r36-host")
        resetHooks()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: AppDelegate.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        resetHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetHooks() {
        R36FollowUpMockProtocol.handler = nil
        MainActor.assumeIsolated {
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
            FeedbackMaterialWindow.spillFileWriterForTesting = nil
            FeedbackMaterialWindow.spillFileRemoverForTesting = nil
            FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
            FeedbackMaterialWindow.materialExportSupplementTimeoutForTesting = nil
            FeedbackMaterialWindow.maxConcurrentMaterialReadSlotsForTesting = nil
            FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = nil
            GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
        DocumentPathCommands.copyWriterForTesting = nil
        DocumentPathCommands.failurePresenterForTesting = nil
        DocumentPathCommands.failureDraftPresenterForTesting = nil
        DocumentPathCommands.selectableFallbackPresenterForTesting = nil
        DocumentPathCommands.selectableFallbackAlertPresenterForTesting = nil
        DocumentPathCommands.selectableFallbackReporterForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        AppDelegate.presentOpenFailureForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        QuickLookSelfTest.shared.defaultsStoreForTesting = nil
        QuickLookSelfTest.shared.logQueryRunnerForTesting = nil
        QuickLookSelfTest.shared.pollDelayForTesting = nil
        QuickLookSelfTest.shared.extensionInfoProviderForTesting = nil
        QuickLookSelfTest.shared.pollRunnerForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.test.r36host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedPreferences() -> (AppearancePreference, SharedPreferenceStore, URL) {
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let prefs = AppearancePreference(sharedStore: store, localStore: makeIsolatedDefaults(), migrateFromAppGroup: false)
        return (prefs, store, plistURL)
    }

    // MARK: - H-01 (P0): Quitting with closed small sample and newer parent edits preserves newer notes & opt-out

    @MainActor
    func testH01_QuitAfterClosingSmallSampleAndEditingParentPreservesNewerNotesAndOptOut() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "INITIAL_NOTES_BEFORE_MATERIALS"
        store.includeDiagnostics = true
        let incidentID = store.trackingIncident.id

        // Open materials window, attach a small sample, wait for initial probe, then close normally -> cached in preservedStates[id].
        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        XCTAssertTrue(waitUntil { matWin.isSaveEnabledForTesting })
        matWin.setSourceTextForTesting("SMALL_SAMPLE_CONTENT_H01")
        matWin.window?.isReleasedWhenClosed = false
        matWin.close()
        XCTAssertTrue(FeedbackMaterialWindow.hasClosedPreservedState(for: incidentID))

        // After closing materials window, edit parent notes and opt out of diagnostics!
        store.notes = "NEWER_NOTES_AFTER_CLOSING_MATERIALS_H01"
        store.includeDiagnostics = false

        // Gate the first spill worker so BOTH termination passes run before worker 1 finishes!
        let writerEntered = DispatchSemaphore(value: 0)
        let releaseWriter = DispatchSemaphore(value: 0)
        var writerCalls = 0
        let lock = NSLock()
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            let isFirst: Bool = lock.withLock {
                writerCalls += 1
                return writerCalls == 1
            }
            if isFirst {
                writerEntered.signal()
                _ = releaseWriter.wait(timeout: .now() + 5.0)
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }

        // Run the exact AppDelegate termination sequence (parent pass THEN closed-materials pass).
        let (generalBatch, handledIDs) = store.persistUnsavedDraftsOnTerminationWithHandledIDs()
        let closedBatch = FeedbackMaterialWindow.persistClosedPreservedMaterialsOnTermination(excluding: handledIDs)
        // Also verify calling without excluding cannot regress active write!
        _ = FeedbackMaterialWindow.persistClosedPreservedMaterialsOnTermination()
        let batchID = closedBatch ?? generalBatch ?? FeedbackMaterialWindow.capturePendingSpillSaveBatchID()
        XCTAssertNotNil(batchID)
        XCTAssertEqual(writerEntered.wait(timeout: .now() + 5.0), .success)
        releaseWriter.signal()

        var drainedOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 5.0) { ok in
            drainedOK = ok
        }
        XCTAssertTrue(waitUntil { drainedOK != nil })
        XCTAssertEqual(drainedOK, true)

        // Reload the saved bytes from disk and verify newer notes, diagnostics opt-out, AND small sample all survived!
        var recovered: FeedbackMaterialWindow.PreservedMaterialState?
        var readDone = false
        FeedbackMaterialWindow.readRecoveredDraftStateAsync(for: incidentID) { state in
            recovered = state
            readDone = true
        }
        XCTAssertTrue(waitUntil { readDone })
        let saved = try XCTUnwrap(recovered)
        XCTAssertEqual(saved.notes, "NEWER_NOTES_AFTER_CLOSING_MATERIALS_H01", "H-01: Newer parent notes must survive quit")
        XCTAssertEqual(saved.includeDiagnostics, false, "H-01: Diagnostics opt-out made after closing materials window must survive quit")
        XCTAssertEqual(saved.sampleSlot.text, "SMALL_SAMPLE_CONTENT_H01")
        XCTAssertEqual(lock.withLock { writerCalls }, 1, "H-01: Closed-materials pass must not schedule a conflicting stale overwrite")
    }

    // MARK: - H-02 (P1): Truncated declared failed-save snapshot is quarantined across launches, not re-hashed as valid

    @MainActor
    func testH02_TruncatedDeclaredFailedSaveQuarantinesWithOriginalMetadataAcrossTwoLaunches() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h02-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let rowID = UUID()
        let originID = UUID()
        let fullText = "Incident: \(originID.uuidString)\nFull detailed body line 1\nFull detailed body line 2\n"
        let fullBytes = Data(fullText.utf8)
        let originalDigest = FeedbackAttachmentClient.digest(fullBytes)
        let filename = "failed-save-\(rowID.uuidString)-g1.md"
        let fileURL = spillDir.appendingPathComponent(filename)

        // Write truncated bytes keeping intact `Incident: <UUID>` header.
        let truncatedText = "Incident: \(originID.uuidString)\nTrunc"
        try Data(truncatedText.utf8).write(to: fileURL)

        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": rowID.uuidString,
                "originIncidentID": originID.uuidString,
                "originNotesRevision": 5,
                "originDiagnosticsRevision": 2,
                "originDiagnosticsContentRevision": 1,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": originalDigest,
                "snapshotByteSize": fullBytes.count,
                "spilledFilename": filename,
                "storageGeneration": 1,
                "metadataRevision": 3,
                "defaultFilename": "report.md",
                "isArchivedOldestDraft": true,
                "needsMaterialReassembly": true,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "includeFailureDiagnostics": false,
                "isOverflow": false
            ]]
        ]
        let idxData = try JSONSerialization.data(withJSONObject: indexObj)
        try idxData.write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        // Launch 1: Must quarantine with original metadata, NOT re-hash truncated text as valid!
        let launch1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var done1 = false
        launch1.reconcilePersistedFailedSavesOnLaunch { done1 = true }
        XCTAssertTrue(waitUntil { done1 })
        XCTAssertTrue(launch1.hasCorruptedFailedSaveWarning)
        let row1 = try XCTUnwrap(launch1.failedReportSaves.first(where: { $0.id == rowID }))
        XCTAssertTrue(row1.snapshotCorrupted, "H-02: Truncated declared file must be flagged corrupted")
        XCTAssertEqual(row1.snapshotDigestSHA256, originalDigest, "H-02: Must keep original expected digest, not re-hash truncated bytes")
        XCTAssertEqual(row1.snapshotByteSize, fullBytes.count)
        XCTAssertTrue(row1.needsMaterialReassembly, "H-02: Original material-reassembly flag must be preserved")
        XCTAssertFalse(row1.includeFailureDiagnostics, "H-02: Original diagnostics opt-out must be preserved")

        // Normal copy must fail; explicit incomplete salvage succeeds.
        var normalCopyOK: Bool?
        _ = launch1.copyFailedReportSnapshot(rowID, using: { _ in true }) { normalCopyOK = $0 }
        XCTAssertTrue(waitUntil { normalCopyOK != nil })
        XCTAssertEqual(normalCopyOK, false)

        var salvagedText: String?
        var salvageOK: Bool?
        _ = launch1.copyFailedReportSnapshot(rowID, allowCorruptedSalvage: true, using: { text in
            salvagedText = text
            return true
        }) { salvageOK = $0 }
        XCTAssertTrue(waitUntil { salvageOK != nil })
        XCTAssertEqual(salvageOK, true)
        XCTAssertEqual(salvagedText, truncatedText)

        // Launch 2: STILL quarantined and STILL keeps original expected digest/flags!
        let launch2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var done2 = false
        launch2.reconcilePersistedFailedSavesOnLaunch { done2 = true }
        XCTAssertTrue(waitUntil { done2 })
        let row2 = try XCTUnwrap(launch2.failedReportSaves.first(where: { $0.id == rowID }))
        XCTAssertTrue(row2.snapshotCorrupted)
        XCTAssertEqual(row2.snapshotDigestSHA256, originalDigest)
        XCTAssertFalse(row2.includeFailureDiagnostics)
    }

    // MARK: - H-03 (P1): Copy warning must NOT unlock frozen-text-only Save, and frozen Save preserves unresolved row

    @MainActor
    func testH03_CopyWarningDoesNotUnlockFrozenSaveAndFrozenSavePreservesRow() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h03-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let rowID = UUID()
        let originID = UUID()
        let baseBody = "Incident: \(originID.uuidString)\nFrozen base notes without materials"
        let baseData = Data(baseBody.utf8)
        let filename = "failed-save-\(rowID.uuidString)-g1.md"
        try baseData.write(to: spillDir.appendingPathComponent(filename))

        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": rowID.uuidString,
                "originIncidentID": originID.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 1,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(baseData),
                "snapshotByteSize": baseData.count,
                "spilledFilename": filename,
                "storageGeneration": 1,
                "metadataRevision": 1,
                "defaultFilename": "h03.md",
                "isArchivedOldestDraft": true,
                "needsMaterialReassembly": true,
                "unverifiableMaterialBaseline": true,
                "materialsDriftDetected": true,
                "materialReadFailed": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: indexObj)
            .write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        store.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })

        // 1. Click Copy Current Version once -> warns & binds consent ONLY to `.copy`.
        var copy1OK: Bool?
        _ = store.copyFailedReportSnapshot(rowID, allowChangedMaterials: true, using: { _ in
            XCTFail("First copy click must warn before copying")
            return true
        }) { copy1OK = $0 }
        XCTAssertTrue(waitUntil { copy1OK != nil })
        XCTAssertEqual(copy1OK, false)

        // 2. Switch to Save Current Version -> MUST NOT accept Copy's consent!
        let destURL = isolation.rootDirectory.appendingPathComponent("h03-saved.md")
        var save1OK: Bool?
        store.retrySaveFailedReportSnapshot(rowID, to: destURL, allowChangedMaterials: true, completion: { save1OK = $0 })
        XCTAssertTrue(waitUntil { save1OK != nil })
        XCTAssertEqual(save1OK, false, "H-03: Copy warning must NOT unlock a text-only Save")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.path))

        // 3. Confirm Save Frozen Text Only -> writes frozen text AND preserves the unresolved row!
        var save2OK: Bool?
        store.retrySaveFailedReportSnapshot(rowID, to: destURL, allowChangedMaterials: true, completion: { save2OK = $0 })
        XCTAssertTrue(waitUntil { save2OK != nil })
        XCTAssertEqual(save2OK, true)
        XCTAssertEqual(try String(contentsOf: destURL, encoding: .utf8), baseBody)
        XCTAssertNotNil(store.failedReportSaves.first(where: { $0.id == rowID }),
                        "H-03: Frozen text-only save omitting materials must keep the unresolved retry row")
    }

    // MARK: - H-04 (P1): Copy Document Path keeps diagnostics opt-out from first alert through retry fallback

    @MainActor
    func testH04_CopyDocumentPathKeepsFirstAlertDiagnosticsOptOutAcrossRetryFallback() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h04.md")
        try "# H-04\n".write(to: docURL, atomically: true, encoding: .utf8)

        DocumentPathCommands.copyWriterForTesting = { _ in false }
        var firstAlertDraft: IncidentDraft?
        var fallbackDraft: IncidentDraft?
        var reportedDraft: IncidentDraft?

        // Intercept first alert via shared ErrorFeedback.alertDraftPresenterForTesting (no modal NSAlert).
        ErrorFeedback.alertDraftPresenterForTesting = { draft, _, _, recovery in
            firstAlertDraft = draft
            // User unchecks "Include diagnostics" on the FIRST alert and presses Try Again.
            draft.includeDiagnostics = false
            recovery?()
        }
        DocumentPathCommands.selectableFallbackAlertPresenterForTesting = { _, draft in
            fallbackDraft = draft
            // Do NOT touch checkbox on second alert; click "Report This Problem".
            return .alertSecondButtonReturn
        }
        DocumentPathCommands.selectableFallbackReporterForTesting = { draft in
            reportedDraft = draft
        }

        DocumentPathCommands.copyPathWithRecovery(docURL)
        let d1 = try XCTUnwrap(firstAlertDraft)
        let d2 = try XCTUnwrap(fallbackDraft)
        let d3 = try XCTUnwrap(reportedDraft)
        XCTAssertTrue(d1 === d2 && d2 === d3, "H-04: Must share ONE IncidentDraft instance across initial alert, retry, and fallback")
        XCTAssertFalse(d3.includeDiagnostics, "H-04: Diagnostics opt-out made on first alert must stay unchecked")
        var capturedURL: URL?
        ErrorFeedback.report(d3, openURL: { url in capturedURL = url; return true })
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedURL != nil })
        let issueURL = try XCTUnwrap(capturedURL)
        let body = URLComponents(url: issueURL, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertFalse(body.contains("## Diagnostics"), "H-04: Prepared GitHub URL must omit diagnostics")
    }

    // MARK: - H-05 (P1): Cancelled/timed-out material read waiters do not starve live queued selection

    @MainActor
    func testH05_ExpiredReadWaitersDoNotStarveLiveQueuedSelection() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h05-slots", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f1 = dir.appendingPathComponent("f1.md")
        let f2 = dir.appendingPathComponent("f2.md")
        let fLive = dir.appendingPathComponent("live.md")
        try "# 1\n".write(to: f1, atomically: true, encoding: .utf8)
        try "# 2\n".write(to: f2, atomically: true, encoding: .utf8)
        try "# LIVE_H05\n".write(to: fLive, atomically: true, encoding: .utf8)

        FeedbackMaterialWindow.maxConcurrentMaterialReadSlotsForTesting = 2
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08

        let gate1 = DispatchSemaphore(value: 0)
        let gate2 = DispatchSemaphore(value: 0)
        let entered1 = DispatchSemaphore(value: 0)
        let entered2 = DispatchSemaphore(value: 0)

        let makeWin: (UUID) -> FeedbackMaterialWindow = { _ in
            let d = IncidentDraft(ErrorIncident(kind: .general, source: .app, phase: .failed))
            let w = FeedbackMaterialWindow(d)
            _ = self.waitUntil { w.isSaveEnabledForTesting }
            return w
        }
        let w1 = makeWin(UUID()), w2 = makeWin(UUID()), wExp1 = makeWin(UUID()), wExp2 = makeWin(UUID()), wLive = makeWin(UUID())
        defer {
            gate1.signal(); gate2.signal()
            for w in [w1, w2, wExp1, wExp2, wLive] {
                w.window?.isReleasedWhenClosed = false
                w.close()
            }
        }

        w1.documentReaderWithCancelForTesting = { _, _ in
            entered1.signal()
            _ = gate1.wait(timeout: .now() + 5.0)
            return FeedbackReproduction.Snapshot(source: "1")
        }
        w2.documentReaderWithCancelForTesting = { _, _ in
            entered2.signal()
            _ = gate2.wait(timeout: .now() + 5.0)
            return FeedbackReproduction.Snapshot(source: "2")
        }
        w1.beginChooseDocumentForTesting(f1)
        w2.beginChooseDocumentForTesting(f2)
        XCTAssertEqual(entered1.wait(timeout: .now() + 3.0), .success)
        XCTAssertEqual(entered2.wait(timeout: .now() + 3.0), .success)

        // Queue two selections and wait for BOTH to time out while both slots stay busy.
        wExp1.beginChooseDocumentForTesting(f1)
        wExp2.beginChooseDocumentForTesting(f2)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !wExp1.isChoosingDocumentForTesting && !wExp2.isChoosingDocumentForTesting })
        XCTAssertEqual(FeedbackMaterialWindow.queuedMaterialReadSlotWaiterCountForTesting, 0,
                       "H-05: Timed-out waiters must be removed from the global FIFO immediately")

        // Now queue a fresh live selection with longer timeout and release the two blocked workers!
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 4.0
        var liveReadStarted = false
        wLive.documentReaderWithCancelForTesting = { _, _ in
            liveReadStarted = true
            return FeedbackReproduction.Snapshot(source: "# LIVE_H05\n")
        }
        wLive.beginChooseDocumentForTesting(fLive)
        gate1.signal()
        gate2.signal()

        XCTAssertTrue(waitUntil(timeout: 3.0) { liveReadStarted && !wLive.isChoosingDocumentForTesting },
                      "H-05: Live queued selection must run immediately when slots free after expired waiters")
        XCTAssertTrue(waitUntil(timeout: 3.0) { FeedbackMaterialWindow.activeMaterialReadSlotsForTesting == 0 },
                      "H-05: All material read slots must return to 0 after workers complete")
    }

    // MARK: - H-06 (P1): Stalled material scan times out, cancels publication ticket, ends retry tracking, and rejects late callback

    @MainActor
    func testH06_StalledMaterialScanTimesOutCancelsTicketAndRejectsLateCallback() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h06-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.materialExportSupplementTimeoutForTesting = 0.12

        let releaseEnum = DispatchSemaphore(value: 0)
        let enumLock = NSLock()
        var enumDidEnter = false

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let rowID = UUID()
        let originID = UUID()
        let baseBody = "Incident: \(originID.uuidString)\nBase report H-06"
        let baseData = Data(baseBody.utf8)
        let filename = "failed-save-\(rowID.uuidString)-g1.md"
        try baseData.write(to: spillDir.appendingPathComponent(filename))
        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": rowID.uuidString,
                "originIncidentID": originID.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 1,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(baseData),
                "snapshotByteSize": baseData.count,
                "spilledFilename": filename,
                "storageGeneration": 1,
                "metadataRevision": 1,
                "defaultFilename": "h06.md",
                "isArchivedOldestDraft": true,
                "needsMaterialReassembly": true,
                "unverifiableMaterialBaseline": true,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: indexObj)
            .write(to: spillDir.appendingPathComponent("failed-saves-index.json"))
        var reconDone = false
        store.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })

        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            enumLock.withLock { enumDidEnter = true }
            _ = releaseEnum.wait(timeout: .now() + 5.0)
            return []
        }

        let destURL = isolation.rootDirectory.appendingPathComponent("h06-out.md")
        let ticketsBefore = DestinationPublicationQueue.shared.inFlightTicketCountForTesting
        var writeCount = 0
        var retryResult: Bool?
        store.retrySaveFailedReportSnapshot(
            rowID,
            to: destURL,
            writer: { _, _ in writeCount += 1 },
            completion: { retryResult = $0 }
        )

        XCTAssertTrue(waitUntil(timeout: 3.0) { enumLock.withLock { enumDidEnter } },
                      "H-06: Retry save must enter spill directory enumerator off-main")
        XCTAssertTrue(waitUntil(timeout: 3.0) { retryResult != nil },
                      "H-06: Stalled material scan must settle via deadline instead of hanging indefinitely")
        XCTAssertEqual(retryResult, false)
        XCTAssertEqual(DestinationPublicationQueue.shared.inFlightTicketCountForTesting, ticketsBefore,
                       "H-06: Timed-out material scan must cancel its reserved publication ticket")
        XCTAssertFalse(store.inFlightFailedSaveRetryIDs.contains(rowID),
                       "H-06: Timed-out material scan must end retry tracking")
        XCTAssertEqual(store.failedReportSaves.first(where: { $0.id == rowID })?.materialReadFailed, true)

        // Release the stalled enumerator and confirm late callback is ignored (no late write!).
        releaseEnum.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        XCTAssertEqual(writeCount, 0, "H-06: Late worker completion after timeout must not enqueue a write")
    }

    // MARK: - H-07 (P1): Non-blocking preference snapshot & observation perform zero synchronous disk reads

    @MainActor
    func testH07_CachedRenderPreferencesAndNonBlockingObservationAvoidMainThreadDiskBlocking() throws {
        let (prefs, store, plistURL) = makeIsolatedPreferences()
        try PropertyListSerialization.data(fromPropertyList: ["baseFontSize": 18.0, "uiLanguage": "de"], format: .binary, options: 0)
            .write(to: plistURL)
        _ = prefs.observePreferenceChanges()
        XCTAssertEqual(prefs.cachedRenderPreferencesSnapshot().baseFontSize, 18.0)

        // Now stall disk refresh and verify cached snapshot + non-blocking observation + cached capture return immediately!
        let refreshEntered = DispatchSemaphore(value: 0)
        let releaseRefresh = DispatchSemaphore(value: 0)
        store.diskDataReaderForTesting = { url in
            refreshEntered.signal()
            _ = releaseRefresh.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        try PropertyListSerialization.data(fromPropertyList: ["baseFontSize": 22.0, "uiLanguage": "fr"], format: .binary, options: 0)
            .write(to: plistURL)

        let t0 = ProcessInfo.processInfo.systemUptime
        let snap = prefs.cachedRenderPreferencesSnapshot()
        var refreshedSnap: [String: Any]?
        _ = prefs.observePreferenceChangesNonBlockingWithRevision(timeout: 3.0) { updated, _ in
            refreshedSnap = updated
        }
        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { prefs }
        let inc = ErrorFeedback.capture(.renderer, phase: .started, useCachedPreferences: true)
        ErrorFeedback.preferenceProvider = prevProvider
        let elapsed = ProcessInfo.processInfo.systemUptime - t0

        XCTAssertLessThan(elapsed, 0.2, "H-07: Cached snapshot, non-blocking observation, and cached capture must not block main thread")
        XCTAssertEqual(snap.baseFontSize, 18.0)
        XCTAssertEqual(inc.environment["languagePreference"], "de")

        XCTAssertEqual(refreshEntered.wait(timeout: .now() + 2.0), .success)
        releaseRefresh.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { refreshedSnap != nil })
        XCTAssertEqual(prefs.cachedRenderPreferencesSnapshot().baseFontSize, 22.0)
    }

    // MARK: - H-08 (P2): Stale local link for retargeted symlink does not open older target A after newer request for B

    @MainActor
    func testH08_StaleLocalLinkForRetargetedSymlinkDoesNotReopenOlderTargetAfterNewerRequest() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h08-symlink", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let originURL = dir.appendingPathComponent("origin.md")
        let targetA = dir.appendingPathComponent("A.md")
        let targetB = dir.appendingPathComponent("B.md")
        let linkURL = dir.appendingPathComponent("current.md")
        try "[link](current.md#old)\n".write(to: originURL, atomically: true, encoding: .utf8)
        try "# A\n".write(to: targetA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: targetB, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetA)

        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: originURL, rendererReady: true)

        var openedURLs: [URL] = []
        coord.documentOpenerForTesting = { url, done in
            openedURLs.append(url)
            done(nil)
        }

        // Delay resolution for the first link click (`current.md` -> A).
        let releaseLinkRes = DispatchSemaphore(value: 0)
        let canonicalB = targetB.resolvingSymlinksInPath().path
        var firstLookupHeld = false
        var linkResDidEnter = false
        let resLock = NSLock()
        DocumentOpenSupport.resolverForTesting = { url in
            let shouldHold: Bool = resLock.withLock {
                if !firstLookupHeld && url.lastPathComponent == "current.md" {
                    firstLookupHeld = true
                    linkResDidEnter = true
                    return true
                }
                return false
            }
            if shouldHold {
                _ = releaseLinkRes.wait(timeout: .now() + 5.0)
                return .success(targetA)
            }
            return .success(url.resolvingSymlinksInPath())
        }

        coord.handleLinkClickForTesting(href: "current.md#old")
        XCTAssertTrue(waitUntil(timeout: 3.0) { resLock.withLock { linkResDidEnter } },
                      "H-08: Delayed link resolution must enter resolver without blocking main thread")

        // Repoint symlink `current.md` -> B and issue a newer AppDelegate document-open request for `current.md`!
        try FileManager.default.removeItem(at: linkURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetB)
        let delegate = AppDelegate()
        var openedB = false
        var comps = URLComponents()
        comps.scheme = "markdownpreview"
        comps.host = "open"
        comps.queryItems = [URLQueryItem(name: "path", value: linkURL.path)]
        let reqB = try XCTUnwrap(DocumentOpenRequest(url: try XCTUnwrap(comps.url)))
        delegate.handleDocumentOpenRequest(
            reqB,
            resolveCanonical: { _, cb in cb(.success((targetB, canonicalB))) },
            openDocument: { url, cb in
                openedURLs.append(url)
                openedB = true
                cb(nil, false, nil)
            }
        )
        XCTAssertTrue(waitUntil { openedB })

        // Now release the delayed resolution for A -> MUST be rejected as superseded!
        releaseLinkRes.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))

        XCTAssertEqual(openedURLs.map(\.lastPathComponent), ["B.md"],
                       "H-08: Delayed link open for older target A must NOT open after newer request for same requested path")
    }

    // MARK: - H-09 (P2): Menu Find while overlay is open routes 'blocked' to explicit overlay wait

    @MainActor
    func testH09_ToggleSearchBlockedByOverlayRoutesToExplicitWaitWhileClosedStaysNoOp() throws {
        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let url = self.isolation.rootDirectory.appendingPathComponent("h09.md")
        coord.bindForTesting(webView: webView, fileURL: url, rendererReady: true)

        var explicitEvalCount = 0
        coord.searchExplicitlyOpenedHookForTesting = {
            explicitEvalCount += 1
        }

        // Intentional close -> does NOT invoke explicit search open.
        coord.runToggleSearch(in: webView) { _, cb in cb("closed", nil) }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        XCTAssertEqual(explicitEvalCount, 0, "H-09: Intentional close must not reopen search")

        // Overlay blocked -> routes to explicit search open path!
        coord.runToggleSearch(in: webView) { _, cb in cb("blocked", nil) }
        XCTAssertTrue(waitUntil { explicitEvalCount == 1 },
                      "H-09: 'blocked' from toggleSearchWithStatus must route through showSearchExplicitly")
    }

    // MARK: - H-10 (P2): Missing-heading notice Find after WebContent loss replays Find once DOM commits

    @MainActor
    func testH10_MissingHeadingNoticeFindAfterRendererLossQueuesReplayUntilDOMCommit() throws {
        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let url = self.isolation.rootDirectory.appendingPathComponent("h10.md")
        try "# Heading\n".write(to: url, atomically: true, encoding: .utf8)
        coord.bindForTesting(webView: webView, fileURL: url, rendererReady: true)

        // Trigger missing-heading notice.
        coord.positionNavigatorForTesting = { _, cb in cb(.success(false)) }
        coord.navigateToExplicitPosition(.anchor("missing-heading"), in: webView, for: url, canonicalPath: url.path, pendingID: nil)
        XCTAssertTrue(waitUntil { webView.subviews.contains(where: { $0 is IncidentNotice }) })

        // Simulate WebContent process termination (DOM unmounted), leaving missing-heading notice.
        coord.webViewWebContentProcessDidTerminate(webView)
        let notice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.first(where: { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }))

        var explicitSearchCount = 0
        coord.searchExplicitlyOpenedHookForTesting = {
            explicitSearchCount += 1
        }
        // Trigger Find button on missing-heading notice while DOM is unmounted.
        notice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(coord.hasPendingFindAfterReloadForTesting,
                      "H-10: Missing-heading Find during unmounted DOM must queue a window/URL-scoped Find replay")
        XCTAssertEqual(explicitSearchCount, 0)

        // When replacement DOM commits and drains pending actions, queued Find must execute once!
        coord.bindForTesting(webView: webView, fileURL: url, rendererReady: true)
        coord.applyPendingPosition(in: webView, for: url, canonicalPath: url.path)
        XCTAssertTrue(waitUntil { explicitSearchCount == 1 },
                      "H-10: Queued Find must replay automatically on successful DOM commit")
        XCTAssertFalse(coord.hasPendingFindAfterReloadForTesting)
    }

    // MARK: - H-11 (P2): CLI deadline arms BEFORE cwd lookup, and absolute paths skip cwd lookup

    func testH11_CLIDeadlineBoundsStalledCwdLookupAndSkipsCwdForAbsolutePaths() throws {
        // Part 1: Relative path with stalled cwd lookup must still time out cleanly within deadline!
        let cwdEntered = DispatchSemaphore(value: 0)
        let releaseCwd = DispatchSemaphore(value: 0)
        defer { releaseCwd.signal() }
        let exitSem = DispatchSemaphore(value: 0)
        var exitCode: Int32?
        let exp1 = CLIExporter.prepareCommandExporter(
            rawInputPath: "relative-doc.md",
            rawOutputPath: nil,
            currentDirectoryProvider: {
                cwdEntered.signal()
                _ = releaseCwd.wait(timeout: .now() + 5.0)
                return "/tmp"
            },
            timeoutSeconds: 0.15,
            exitHandler: { code in
                exitCode = code
                exitSem.signal()
            },
            installSignals: false
        )
        let missingPlist = isolation.rootDirectory.appendingPathComponent("h11-missing-prefs.plist")
        let isolatedRenderPrefsProvider: () -> WebRendererHost.RenderingPreferences = {
            WebRendererHost.RenderingPreferences.readOnly(from: missingPlist)
        }
        exp1.renderingPreferencesProvider = isolatedRenderPrefsProvider
        exp1.reportOutputHandlerForTesting = { _ in }
        exp1.run()
        XCTAssertEqual(cwdEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(exitSem.wait(timeout: .now() + 2.0), .success, "H-11: Stalled cwd lookup must time out within armed deadline")
        XCTAssertEqual(exitCode, 1)

        // Part 2: Absolute input & output paths must NOT invoke cwd provider at all!
        let absIn = isolation.rootDirectory.appendingPathComponent("missing-abs-input.md").path
        let absOut = isolation.rootDirectory.appendingPathComponent("abs-out.pdf").path
        var cwdCalls = 0
        let exitSem2 = DispatchSemaphore(value: 0)
        let exp2 = CLIExporter.prepareCommandExporter(
            rawInputPath: absIn,
            rawOutputPath: absOut,
            currentDirectoryProvider: {
                cwdCalls += 1
                return "/tmp"
            },
            timeoutSeconds: 2.0,
            exitHandler: { _ in exitSem2.signal() },
            installSignals: false
        )
        exp2.renderingPreferencesProvider = exp1.renderingPreferencesProvider
        exp2.reportOutputHandlerForTesting = { _ in }
        exp2.run()
        XCTAssertEqual(exitSem2.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(cwdCalls, 0, "H-11: Absolute input and output paths must skip working-directory lookup")
    }

    // MARK: - H-12 (P2): Quick Look sample metadata preserved through window construction, handoff, and ZIP manifest

    @MainActor
    func testH12_QuickLookSampleMetadataPreservedThroughWindowHandoffAndZIPManifest() throws {
        // Case 1: Known startLineOffset with Mermaid tail fragment
        let inc1 = ErrorIncident(kind: .mermaid, source: .quicklook, phase: .failed)
        let draft1 = IncidentDraft(inc1)
        draft1.materialContext = FeedbackMaterialContext(
            document: nil,
            sample: "graph TD\n  A-->B\n",
            originalURL: nil,
            provenance: "quicklook-tail-sample",
            displayName: "diagram.mmd",
            startLineOffset: 42,
            mode: "sample",
            sourceFormat: .mermaid,
            windowScope: .tail,
            startLineUnknown: false
        )
        let win1 = FeedbackMaterialWindow(draft1)
        defer { win1.window?.isReleasedWhenClosed = false; win1.close() }
        XCTAssertTrue(waitUntil { win1.isSaveEnabledForTesting })

        var handedOff1: IncidentDraft?
        win1.reportHandler = { handedOff1 = $0 }
        win1.openPage()
        let ctx1 = try XCTUnwrap(handedOff1?.materialContext)
        XCTAssertEqual(ctx1.sourceFormat, .mermaid)
        XCTAssertEqual(ctx1.windowScope, .tail)
        XCTAssertEqual(ctx1.startLineOffset, 42)
        XCTAssertEqual(ctx1.startLineUnknown, false)
        XCTAssertEqual(ctx1.displayName, "diagram.mmd")

        let pkg1 = try FeedbackReproduction.prepare(
            source: ctx1.sample ?? "",
            mode: ctx1.mode,
            diagnostics: "",
            incident: inc1.id,
            originalURL: ctx1.originalURL,
            resources: [],
            provenance: ctx1.provenance,
            sourceFormat: ctx1.sourceFormat ?? .markdown,
            windowScope: ctx1.windowScope ?? .full,
            startLineOffset: ctx1.startLineOffset,
            startLineUnknown: ctx1.startLineUnknown
        )
        let manifest1 = String(decoding: try XCTUnwrap(pkg1.entries.first(where: { $0.name == "manifest.json" })?.data), as: UTF8.self)
        XCTAssertTrue(manifest1.contains("\"sourceFormat\" : \"mermaid\"") || manifest1.contains("\"sourceFormat\":\"mermaid\""))
        XCTAssertTrue(manifest1.contains("\"windowScope\" : \"tail\"") || manifest1.contains("\"windowScope\":\"tail\""))
        XCTAssertTrue(manifest1.contains("42"))

        // Case 2: Unknown start line offset
        let inc2 = ErrorIncident(kind: .renderer, source: .quicklook, phase: .failed)
        let draft2 = IncidentDraft(inc2)
        draft2.materialContext = FeedbackMaterialContext(
            document: nil,
            sample: "# Partial tail\n",
            originalURL: nil,
            provenance: "quicklook-tail-sample",
            displayName: "tail.md",
            startLineOffset: 0,
            mode: "sample",
            sourceFormat: .markdown,
            windowScope: .tail,
            startLineUnknown: true
        )
        let win2 = FeedbackMaterialWindow(draft2)
        defer { win2.window?.isReleasedWhenClosed = false; win2.close() }
        XCTAssertTrue(waitUntil { win2.isSaveEnabledForTesting })
        var handedOff2: IncidentDraft?
        win2.reportHandler = { handedOff2 = $0 }
        win2.openPage()
        let ctx2 = try XCTUnwrap(handedOff2?.materialContext)
        XCTAssertEqual(ctx2.windowScope, .tail)
        XCTAssertEqual(ctx2.startLineUnknown, true)
    }

    // MARK: - H-13 (P2): QuickLookSelfTest requires complete final query spanning interval before .unconfirmed

    @MainActor
    func testH13_SelfTestEarlyEmptyThenFailuresReportsEvidenceUnavailableAndFinalSuccessReportsUnconfirmed() throws {
        let defaults = makeIsolatedDefaults()
        defaults.set("rendered", forKey: "quickLookLastVerifiedProbeResult")
        QuickLookSelfTest.shared.defaultsStoreForTesting = defaults
        QuickLookSelfTest.shared.pollDelayForTesting = 0.01
        QuickLookSelfTest.shared.extensionInfoProviderForTesting = {
            (executableURL: URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"), version: "1.0", build: "1")
        }

        // Case A: Query #1 succeeds empty, queries #2..#8 fail -> MUST report .evidenceUnavailable & preserve prior verified record!
        var callsA = 0
        QuickLookSelfTest.shared.logQueryRunnerForTesting = { _ in
            callsA += 1
            return callsA == 1
                ? RegistrationCommandResult(status: 0, output: "[]")
                : RegistrationCommandResult(status: 1, output: "")
        }
        var outcomeA: QuickLookSelfTest.Outcome?
        QuickLookSelfTest.shared.startWithOutcome { outcomeA = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { outcomeA != nil })
        XCTAssertEqual(outcomeA, .evidenceUnavailable,
                       "H-13: Early empty query followed by failures must report .evidenceUnavailable")
        XCTAssertEqual(defaults.string(forKey: "quickLookLastVerifiedProbeResult"), "rendered",
                       "H-13: Prior verified probe result must be preserved when later log queries fail")

        // Case B: Queries #1..#7 fail, final query #8 completes empty -> .unconfirmed!
        var callsB = 0
        QuickLookSelfTest.shared.logQueryRunnerForTesting = { _ in
            callsB += 1
            return callsB == 8
                ? RegistrationCommandResult(status: 0, output: "[]")
                : RegistrationCommandResult(status: 1, output: "")
        }
        var outcomeB: QuickLookSelfTest.Outcome?
        QuickLookSelfTest.shared.startWithOutcome { outcomeB = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { outcomeB != nil })
        XCTAssertEqual(outcomeB, .unconfirmed,
                       "H-13: Complete final query spanning interval with no match reports .unconfirmed")
    }

    // MARK: - H-14 (P2): Incomplete registration query and pending repair ledger survive sanitization

    func testH14_IncompleteRegistrationQueryAndPendingLedgerSurviveIncidentSanitization() throws {
        let appURL = isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("active-ledger.json")
        let ledgerObj: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-h14",
            "transactionState": "active",
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed"
        ]
        try JSONSerialization.data(withJSONObject: ledgerObj).write(to: ledgerURL)

        let summary = QuickLookRegistration.diagnosticSummary(
            appURL: appURL,
            runner: { exe, _ in
                if exe.hasSuffix("codesign") { return RegistrationCommandResult(status: 0, output: "") }
                return RegistrationCommandResult(status: 0, output: "partial", outputTruncated: true)
            },
            orderProvider: { [] },
            editorProvider: { _ in "com.secret.CustomEditor" },
            defaultsStore: makeIsolatedDefaults(),
            ledgerURL: ledgerURL
        )
        var parsed: [String: String] = [:]
        for line in summary.components(separatedBy: "\n") where line.hasPrefix("- ") {
            let parts = line.dropFirst(2).components(separatedBy: ": ")
            if parts.count == 2 { parsed[parts[0]] = parts[1] }
        }
        let sanitized = IncidentQuickLookCheck.sanitize(parsed)
        XCTAssertEqual(sanitized["registrationQuery"], "incomplete")
        XCTAssertEqual(sanitized["registeredCopies"], "unknown")
        XCTAssertEqual(sanitized["installedCopyRegistered"], "unknown")
        XCTAssertEqual(sanitized["installedCopyEnabled"], "unknown")
        XCTAssertEqual(sanitized["installedCopyElection"], "unknown")
        XCTAssertEqual(sanitized["otherRegisteredCopies"], "unknown")
        XCTAssertEqual(sanitized["pendingRepairLedger"], "active")
        XCTAssertNil(sanitized["defaultMarkdownEditor"], "H-14: Third-party editor bundle IDs must remain excluded")
    }

    // MARK: - H-15 (P2): Verified divergent disabled Quick Look election can retire via keep-current without overwriting

    func testH15_VerifiedDivergentDisabledElectionSupportsExplicitKeepCurrentWithoutMutatingElection() throws {
        let extURL = isolation.rootDirectory.appendingPathComponent("App/Contents/PlugIns/MarkdownPreview.appex")
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h15-ledger.json")
        let ledger: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-h15",
            "transactionState": "active",
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": true,
            "pluginElectionRollbackState": "pending",
            "priorPluginElection": "default",
            "expectedExtensionPath": extURL.path
        ]
        try JSONSerialization.data(withJSONObject: ledger).write(to: ledgerURL)

        var mutationCalls = 0
        let disabledRunner: QuickLookRegistration.Runner = { _, args in
            if args.contains("-e") { mutationCalls += 1 }
            return RegistrationCommandResult(status: 0, output: "- com.xykong.Markdown.QuickLook(1.0)\t\(extURL.path)\n")
        }

        // Default startup reconciliation detects verified divergent disabled election without overwriting it.
        let outcome1 = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            runner: disabledRunner,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            expectedExtensionURL: extURL,
            acceptDivergentDisabledElection: false
        )
        XCTAssertEqual(outcome1, .divergentDisabledElection)
        XCTAssertEqual(mutationCalls, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))

        // Ambiguous output must STILL stay .unresolved even when acceptDivergentDisabledElection == true!
        let ambiguousRunner: QuickLookRegistration.Runner = { _, _ in
            RegistrationCommandResult(
                status: 0,
                output: "- com.xykong.Markdown.QuickLook(1.0)\t\(extURL.path)\n+ com.xykong.Markdown.QuickLook(1.0)\t\(extURL.path)\n"
            )
        }
        let outcomeAmbig = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            runner: ambiguousRunner,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            expectedExtensionURL: extURL,
            acceptDivergentDisabledElection: true
        )
        XCTAssertEqual(outcomeAmbig, .unresolved)

        // Explicit Keep Disabled Setting retires cleanly WITHOUT running `pluginkit -e`!
        let outcome2 = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            runner: disabledRunner,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            expectedExtensionURL: extURL,
            acceptDivergentDisabledElection: true
        )
        XCTAssertEqual(outcome2, .reconciled)
        XCTAssertEqual(mutationCalls, 0, "H-15: Keep Disabled Setting must never overwrite the user's disabled election")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path))
    }

    // MARK: - H-16 (P2): Changed transaction ID on final reread preserves external replacement untouched

    func testH16_ChangedTransactionIDOnFinalRereadDoesNotDeleteReplacementLedger() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h16-active.json")
        let activeLedger: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-original",
            "transactionState": "active",
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed"
        ]
        try JSONSerialization.data(withJSONObject: activeLedger).write(to: ledgerURL)

        var txReads = 0
        var removeCalled = false
        let ok1 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            removeLedgerProvider: { _ in removeCalled = true },
            transactionIDReaderForTesting: { _ in
                txReads += 1
                return txReads == 1 ? "tx-original" : "tx-replacement"
            }
        )
        XCTAssertFalse(ok1, "H-16: Changed txID on final reread must report unresolved")
        XCTAssertFalse(removeCalled, "H-16: External replacement ledger must NOT be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))

        // Committed record path must also reject mismatched txID!
        let committedURL = isolation.rootDirectory.appendingPathComponent("h16-committed.json")
        let committedLedger: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-old-committed",
            "transactionState": "committed"
        ]
        try JSONSerialization.data(withJSONObject: committedLedger).write(to: committedURL)
        var removeCommittedCalled = false
        let ok2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: committedURL,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            removeLedgerProvider: { _ in removeCommittedCalled = true },
            transactionIDReaderForTesting: { _ in "tx-foreign" }
        )
        XCTAssertFalse(ok2, "H-16: Committed ledger with mismatched txID must report unresolved")
        XCTAssertFalse(removeCommittedCalled)
    }

    // MARK: - H-17 (P2): Removed report snapshot with failed unlink persists retirement and never resurrects

    @MainActor
    func testH17_DismissedSnapshotWithFailedUnlinkDoesNotResurrectAcrossRestarts() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h17-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let rowID = UUID()
        let originID = UUID()
        let body = "Incident: \(originID.uuidString)\nDismissed report body H-17\n"
        let bytes = Data(body.utf8)
        let filename = "failed-save-\(rowID.uuidString)-g1.md"
        let fileURL = spillDir.appendingPathComponent(filename)
        try bytes.write(to: fileURL)
        let idx: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": rowID.uuidString,
                "originIncidentID": originID.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 1,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(bytes),
                "snapshotByteSize": bytes.count,
                "spilledFilename": filename,
                "storageGeneration": 1,
                "metadataRevision": 1,
                "defaultFilename": "h17.md",
                "isArchivedOldestDraft": false,
                "needsMaterialReassembly": false,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: idx).write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r1 = false
        store1.reconcilePersistedFailedSavesOnLaunch { r1 = true }
        XCTAssertTrue(waitUntil { r1 })
        XCTAssertEqual(store1.failedReportSaves.count, 1)

        // Dismiss while unlink fails with EACCES -> file remains on disk, retirement tombstone persisted!
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }
        var dismissed = false
        store1.dismissFailedReportSave(rowID) { dismissed = true }
        XCTAssertTrue(waitUntil { dismissed })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // Relaunch 1 (unlink still failing): MUST NOT resurrect dismissed report!
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r2 = false
        store2.reconcilePersistedFailedSavesOnLaunch { r2 = true }
        XCTAssertTrue(waitUntil { r2 })
        XCTAssertTrue(store2.failedReportSaves.isEmpty, "H-17: Dismissed snapshot must NEVER resurrect on restart")

        // Relaunch 2 (unlink succeeds): file is removed and retirement tombstone pruned!
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
        let store3 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r3 = false
        store3.reconcilePersistedFailedSavesOnLaunch { r3 = true }
        XCTAssertTrue(waitUntil { r3 })
        XCTAssertTrue(store3.failedReportSaves.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    // MARK: - H-18 (P2): Unknown failed-save index version is treated as incomplete and preserved untouched

    @MainActor
    func testH18_UnsupportedFailedSaveIndexVersionPreservesOriginalIndexAndFiles() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h18-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let futureIndex = Data("{\"version\":2,\"entries\":[],\"futureField\":true}".utf8)
        let indexURL = spillDir.appendingPathComponent("failed-saves-index.json")
        try futureIndex.write(to: indexURL)
        let payloadURL = spillDir.appendingPathComponent("failed-save-\(UUID().uuidString)-g1.md")
        try Data("Incident: \(UUID().uuidString)\nFuture format".utf8).write(to: payloadURL)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        store.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })
        XCTAssertTrue(store.hasIncompleteFailedSaveInventory, "H-18: Unsupported index version must mark inventory incomplete")
        XCTAssertEqual(try Data(contentsOf: indexURL), futureIndex, "H-18: Future-version index must NOT be rewritten as v1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadURL.path), "H-18: Files under future-version index must not be swept")
    }

    // MARK: - H-19 (P2): Escaped control-char notes below 64 KiB stay within 256 KiB marker cap and leave no oversized marker

    @MainActor
    func testH19_EscapedControlCharsNotesFitMarkerCapWithoutPoisoningStartup() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h19-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 16

        // 45,000 U+001B chars = 45,000 UTF-8 bytes (< 64 KiB), but 270,000 bytes when JSON-escaped (> 256 KiB)!
        let controlNotes = String(repeating: "\u{001B}", count: 45_000)
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = controlNotes
        let oldestID = store.trackingIncident.id
        store.startNewReport(preserveCurrent: true)

        // Inject a failed save carrying `parentNotesAtFailure = controlNotes` and force disk spill.
        let failURL = isolation.rootDirectory.appendingPathComponent("h19-fail.md")
        store.saveReportAsync(to: failURL, writer: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertTrue(waitUntil(timeout: 4.0) { !store.failedReportSaves.isEmpty })
        var drained = false
        store.waitForPendingRecoveryPersistenceAsync(timeout: 4.0) { _ in drained = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { drained })

        // Verify NO oversized pending marker lingers and relaunch succeeds cleanly with complete inventory!
        let files = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
        let pendingMarkers = files.filter { $0.lastPathComponent.hasPrefix("failed-save-pending-") }
        XCTAssertTrue(pendingMarkers.isEmpty, "H-19: No oversized pending marker may remain on disk")

        let relaunched = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        relaunched.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })
        XCTAssertFalse(relaunched.hasIncompleteFailedSaveInventory)
        _ = oldestID
    }

    // MARK: - H-20 (P2): Restoring notes-only unsent draft regenerates fresh diagnostics when enabled

    @MainActor
    func testH20_RestoringNotesOnlyRecoveredDraftPopulatesFreshDiagnosticsWhenEnabled() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h20-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Persist a notes-only draft (includeDiagnostics = true, userEditedDiagnostics = false, customDiagnostics = nil).
        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store1.notes = "NOTES_ONLY_DRAFT_H20"
        store1.includeDiagnostics = true
        let savedID = store1.trackingIncident.id
        let batch = store1.persistUnsavedDraftsOnTermination()
        var flushed = false
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batch, timeout: 4.0) { _ in flushed = true }
        XCTAssertTrue(waitUntil { flushed })

        // Simulate relaunch with FeedbackView already visible (so onAppear will not re-run!).
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store2.recoveredDiagnosticsGeneratorForTesting = { "FRESH_REGENERATED_DIAGNOSTICS_H20" }
        var scanDone = false
        store2.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone })
        XCTAssertTrue(store2.recoveredUnsentDrafts.contains(where: { $0.incidentID == savedID }))

        XCTAssertTrue(store2.restoreRecoveredUnsentDraft(savedID, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            store2.notes == "NOTES_ONLY_DRAFT_H20" && !store2.diagnostics.isEmpty
        })
        XCTAssertTrue(store2.includeDiagnostics)
        XCTAssertEqual(store2.diagnostics, "FRESH_REGENERATED_DIAGNOSTICS_H20",
                       "H-20: Notes-only recovered draft with diagnostics enabled must populate fresh diagnostics")
        XCTAssertFalse(store2.hasUserEditedDiagnostics)
    }

    // MARK: - H-21 (P2): Re-registering same report on GitHub does NOT cancel an in-flight manual Link Issue

    @MainActor
    func testH21_DuplicateRegisterDoesNotCancelInFlightManualLinkVerification() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R36FollowUpMockProtocol.self]
        let session = URLSession(configuration: cfg)
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h21-followup.json")
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "feedback.followReplies")

        let linkEntered = DispatchSemaphore(value: 0)
        let releaseLink = DispatchSemaphore(value: 0)
        let issueJSON = try JSONSerialization.data(withJSONObject: [
            "number": 777,
            "title": "H-21 Manual Link Verification Issue",
            "body": "Tracking incident \(UUID().uuidString)",
            "html_url": "https://github.com/xykong/flux-markdown/issues/777",
            "state": "open",
            "comments": 0,
            "created_at": "2026-12-27T00:00:00Z",
            "updated_at": "2026-12-27T00:00:00Z",
            "user": ["login": "reporter"]
        ])
        R36FollowUpMockProtocol.handler = { req in
            if req.url?.path.contains("/issues/777") == true {
                linkEntered.signal()
                _ = releaseLink.wait(timeout: .now() + 5.0)
                return (200, ["Content-Type": "application/json"], issueJSON)
            }
            if req.url?.path.contains("/search/issues") == true {
                return (200, ["Content-Type": "application/json"], Data("{\"items\":[]}".utf8))
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let controller = FeedbackFollowUpController(
            file: followUpFile,
            session: session,
            openURL: { _ in true },
            defaults: defaults
        )
        let inc = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        controller.register(inc)

        // Start manual Link Issue and hold its HTTP verification open.
        controller.link("https://github.com/xykong/flux-markdown/issues/777", incident: inc.id)
        let entered = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: linkEntered.wait(timeout: .now() + 3.0))
            }
        }
        XCTAssertEqual(entered, .success)

        // Duplicate `register(inc)` (e.g. clicking Continue on GitHub again) MUST be idempotent!
        controller.register(inc)
        releaseLink.signal()

        let deadline = Date().addingTimeInterval(4.0)
        var linked = false
        while Date() < deadline {
            if controller.state.reports.first(where: { $0.incident == inc.id })?.issue?.number == 777 {
                linked = true
                break
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(linked, "H-21: Duplicate register for an already-tracked report must NOT cancel in-flight manual link")
    }

    // MARK: - H-22 (P2): Timed-out ZIP preparation rejects late success and late non-cancel error

    @MainActor
    func testH22_TimedOutZIPPrepareRejectsLateSuccessAndLateError() throws {
        let inc = ErrorIncident(kind: .general, source: .app, phase: .failed)
        let draft = IncidentDraft(inc)
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: "# H-22\n", originalURL: nil, provenance: "test", displayName: "sample.md")
        let win = FeedbackMaterialWindow(draft)
        defer { win.window?.isReleasedWhenClosed = false; win.close() }
        XCTAssertTrue(waitUntil { win.isSaveEnabledForTesting })

        var reviewAlerts = 0
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = { _ in
            reviewAlerts += 1
            return .alertSecondButtonReturn
        }

        // Case 1: Late success after watchdog timeout must NOT open Review Package Contents!
        let releaseLateSuccess = DispatchSemaphore(value: 0)
        win.prepareZIPTimeoutForTesting = 0.08
        win.zipPreparerForTesting = { src, mode, diag, id, url, res, prov, fmt, scope, off, unk, _ in
            _ = releaseLateSuccess.wait(timeout: .now() + 5.0)
            // Ignore cancellation intentionally to simulate racing past the last check!
            return try FeedbackReproduction.prepare(
                source: src, mode: mode, diagnostics: diag, incident: id,
                originalURL: url, resources: res, provenance: prov,
                sourceFormat: fmt, windowScope: scope, startLineOffset: off, startLineUnknown: unk
            )
        }
        win.perform(NSSelectorFromString("saveZIP"))
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            win.statusTextForTesting.contains("timed out") && win.isSaveEnabledForTesting
        })
        let timeoutStatus = win.statusTextForTesting
        releaseLateSuccess.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertEqual(reviewAlerts, 0, "H-22: Late ZIP success after timeout must NOT show Review Package Contents")
        XCTAssertEqual(win.statusTextForTesting, timeoutStatus)

        // Case 2: Late ordinary error after watchdog timeout must NOT replace timeout diagnosis!
        let releaseLateErr = DispatchSemaphore(value: 0)
        win.zipPreparerForTesting = { _, _, _, _, _, _, _, _, _, _, _, _ in
            _ = releaseLateErr.wait(timeout: .now() + 5.0)
            throw CocoaError(.fileWriteNoPermission)
        }
        win.perform(NSSelectorFromString("saveZIP"))
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            win.statusTextForTesting.contains("timed out") && win.isSaveEnabledForTesting
        })
        releaseLateErr.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertTrue(win.statusTextForTesting.contains("timed out"),
                      "H-22: Late non-cancel error after timeout must NOT replace the timeout diagnosis")
    }

    // MARK: - H-23 (P2): Usage statistics alert retry runs through write coordinator and disables controls

    @MainActor
    func testH23_UsageTelemetryAlertRetryRunsThroughCoordinatorAndKeepsControlsDisabled() throws {
        let telemetry = UsageTelemetry(directory: self.isolation.rootDirectory.appendingPathComponent("h23-telemetry", isDirectory: true))
        let coordinator = UsageTelemetryWriteCoordinator()
        var capturedRetry: (() -> Void)?
        UsageTelemetry.preferenceFailurePresenterForTesting = { _, _, _, retry in
            capturedRetry = retry
        }

        var writeCount = 0
        var pendingWriteCompletion: ((Bool) -> Void)?
        let controller = UsageTelemetrySettingController(
            telemetry: telemetry,
            initialLoadState: .resolved(.disabled),
            writeCoordinator: coordinator,
            readAvailability: { cb in cb(.enabled(installationID: "test-id", disclosed: true)) },
            writeEnabled: { _, cb in
                writeCount += 1
                if writeCount == 1 {
                    cb(false)
                } else {
                    pendingWriteCompletion = cb
                }
            }
        )

        // First write fails -> presents failure alert with coordinated retry closure.
        controller.applyEnabled(true)
        XCTAssertTrue(waitUntil { capturedRetry != nil && !controller.isUpdating })

        // Trigger alert retry -> MUST mark coordinator & controller `isUpdating == true` while pending!
        capturedRetry?()
        XCTAssertTrue(waitUntil { writeCount == 2 && coordinator.isUpdating(for: telemetry) && controller.isUpdating },
                      "H-23: Alert retry must route through UsageTelemetryWriteCoordinator and disable controls")

        // Attempting duplicate write while alert retry is in flight must be blocked!
        controller.applyEnabled(false)
        XCTAssertEqual(writeCount, 2, "H-23: Duplicate toggle must be ignored while coordinated alert retry is pending")

        // Complete the alert retry -> controller refreshes cleanly and re-enables!
        pendingWriteCompletion?(true)
        XCTAssertTrue(waitUntil { !controller.isUpdating && !coordinator.isUpdating(for: telemetry) })
        if case .resolved(.enabled) = controller.loadState {
            // Verified
        } else {
            XCTFail("Expected .enabled after confirming readback, got \(controller.loadState)")
        }
    }

    // MARK: - H-24 (P3): Coalesced canonical path lookup bounds retained waiters across reloads & teardown

    @MainActor
    func testH24_StalledCanonicalLookupKeepsRetainedWaitersBoundedAcrossReloadsAndTeardown() throws {
        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let tsvURL = self.isolation.rootDirectory.appendingPathComponent("h24.tsv")
        try "a\tb\n1\t2\n".write(to: tsvURL, atomically: true, encoding: .utf8)
        coord.bindForTesting(webView: webView, fileURL: tsvURL, rendererReady: true)
        coord.tsvCanonicalGraceSecondsForTesting = 0.02

        let lookupEntered = DispatchSemaphore(value: 0)
        let releaseLookup = DispatchSemaphore(value: 0)
        defer { releaseLookup.signal() }
        coord.canonicalPathResolverForTesting = { url in
            lookupEntered.signal()
            _ = releaseLookup.wait(timeout: .now() + 5.0)
            return url.path
        }
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(true)) }

        // Trigger 5 repeated renders while canonical lookup is stalled!
        for i in 1...5 {
            coord.triggerRenderForTesting(
                content: "a\tb\n\(i)\t2\n",
                in: webView,
                fileURL: tsvURL
            )
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.04))
        }
        XCTAssertEqual(lookupEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertLessThanOrEqual(coord.activeCanonicalLookupWorkerCountForTesting, 1)
        XCTAssertTrue(waitUntil(timeout: 2.0) { coord.retainedCanonicalLookupWaiterCountForTesting <= 1 },
                      "H-24: Repeated stalled TSV/Source renders must converge to <= 1 retained waiter (got \(coord.retainedCanonicalLookupWaiterCountForTesting))")

        coord.teardown(webView: webView)
        XCTAssertEqual(coord.retainedCanonicalLookupWaiterCountForTesting, 0,
                       "H-24: Teardown must remove all retained canonical-lookup waiters")
    }

    // MARK: - H-25 (P3): Zoom In, Zoom Out, and Reset Zoom resolve and honor the same document target window

    private final class SpyMagnifyingWebView: NativeMagnifyingWebView {
        var recordedDeltas: [CGFloat?] = []
        override func stepReadingZoom(_ delta: CGFloat? = nil, completion: ((Bool) -> Void)? = nil) {
            recordedDeltas.append(delta)
            let next: CGFloat = delta.map { min(3.0, max(0.5, readingZoom + $0)) } ?? 1.0
            adoptReadingZoom(next, fromUserInteraction: true)
            completion?(true)
        }
    }

    @MainActor
    func testH25_ZoomCommandsAgreeOnResolvedDocumentTargetWindow() throws {
        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = SpyMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let docWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        docWindow.isReleasedWhenClosed = false
        otherWindow.isReleasedWhenClosed = false
        defer { docWindow.close(); otherWindow.close() }
        docWindow.contentView = webView
        coord.bindForTesting(webView: webView, fileURL: self.isolation.rootDirectory.appendingPathComponent("h25.md"), rendererReady: true)
        coord.commandTargetResolverForTesting = { docWindow }

        var resetNotifiedWindow: NSWindow?
        let token = NotificationCenter.default.addObserver(forName: .resetZoomCompleted, object: nil, queue: nil) { note in
            resetNotifiedWindow = note.object as? NSWindow
        }
        defer { NotificationCenter.default.removeObserver(token) }

        // Posting targeted to `otherWindow` must be ignored by all three zoom commands!
        NativeMagnifyingWebView.ZoomKeyAction.zoomIn.postNotification(target: otherWindow)
        NativeMagnifyingWebView.ZoomKeyAction.zoomOut.postNotification(target: otherWindow)
        NativeMagnifyingWebView.ZoomKeyAction.reset.postNotification(target: otherWindow)
        XCTAssertTrue(webView.recordedDeltas.isEmpty, "H-25: Notifications targeting another window must be ignored")
        XCTAssertEqual(webView.readingZoom, 1.0, accuracy: 0.001)

        // Posting targeted to resolved `docWindow` (even while non-key!) works identically for Zoom In, Zoom Out, and Reset Zoom!
        NativeMagnifyingWebView.ZoomKeyAction.zoomIn.postNotification(target: docWindow)
        XCTAssertGreaterThan(webView.readingZoom, 1.0, "H-25: Zoom In must apply to resolved target window")
        let afterIn = webView.readingZoom
        NativeMagnifyingWebView.ZoomKeyAction.zoomOut.postNotification(target: docWindow)
        XCTAssertLessThan(webView.readingZoom, afterIn, "H-25: Zoom Out must apply to resolved target window")
        NativeMagnifyingWebView.ZoomKeyAction.zoomIn.postNotification(target: docWindow)
        NativeMagnifyingWebView.ZoomKeyAction.reset.postNotification(target: docWindow)
        XCTAssertEqual(webView.readingZoom, 1.0, accuracy: 0.001, "H-25: Reset Zoom must apply to resolved target window")
        XCTAssertTrue(resetNotifiedWindow === docWindow, "H-25: Reset Zoom must post completion for resolved target window")
        XCTAssertEqual(webView.recordedDeltas.count, 4)
    }

    // MARK: - H-26 (P3): Star reminder records failed Copy Link step and stage while preserving diagnostics opt-out

    func testH26_StarReminderCopyFailureRecordsCopyStepAndStagePreservingDiagnosticsChoice() throws {
        let incident = ErrorFeedback.capture(.browser)
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = false

        StarReminderCard.recordCopyLinkFailure(on: draft)

        XCTAssertEqual(draft.incident.stage, "copy-repository-link")
        XCTAssertTrue(draft.incident.steps.contains(where: { $0.kind == .copy && $0.phase == .failed }),
                      "H-26: Failed Copy Link must append a bounded .copy failure step")
        XCTAssertFalse(draft.includeDiagnostics,
                       "H-26: Recording copy failure must preserve diagnostics opt-out")
    }
}
