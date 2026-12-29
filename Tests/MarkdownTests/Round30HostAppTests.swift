import AppKit
import Darwin
import Foundation
import XCTest

private final class Round30HostMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let h: ((URLRequest) -> (Int, [String: String], Data))?
        Self.lock.lock()
        h = Self.handler
        Self.lock.unlock()
        guard let h, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, headers, data) = h(request)
        if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 30 Wave R30-3 (Host App & CLI: H-01..H-14).
final class Round30HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r30-host")
        Round30HostMockProtocol.lock.lock()
        Round30HostMockProtocol.handler = nil
        Round30HostMockProtocol.lock.unlock()
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: Round30HostAppTests.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
        Round30HostMockProtocol.lock.lock()
        Round30HostMockProtocol.handler = nil
        Round30HostMockProtocol.lock.unlock()
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    @MainActor
    private static func resetMainActorHooks() {
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
        GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "flux.test.r30.host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeMockClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round30HostMockProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    // MARK: - H-01 (P1): Quit-spilled general draft without attachment/failed-save is reconciled on relaunch, restorable, and discardable (reclaiming quota)

    @MainActor
    func testH30_01_UnclaimedQuitSpilledGeneralDraftIsReconciledRestorableAndDiscardableReclaimingQuota() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h01-spill-\(UUID().uuidString)", isDirectory: true)
        let failedSpillDir = isolation.rootDirectory.appendingPathComponent("h01-failed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: failedSpillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedSpillDir
        // Scale down budgets proportionally (RAM=4KB, entry=16KB, total=24KB) so 2 saves consume ~16KB
        // and a 3rd 8KB save requires reclaiming quota via explicit Discard!
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4 * 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 24 * 1024

        // Session 1: Save a quit-spilled general draft with NO attachment job and NO failed report save.
        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let draft1ID = store1.trackingIncident.id
        let matWin1 = FeedbackMaterialWindow(store1.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matWin1)
        XCTAssertTrue(waitUntil { matWin1.hasCompletedInitialSpillProbeForTesting })
        matWin1.setSourceTextForTesting(String(repeating: "A", count: 8 * 1024))
        let startedQuitSave = matWin1.startSpillSaveIfNeededForTermination()
        XCTAssertTrue(startedQuitSave, "Precondition: >RAM-budget material must spill on quit")
        XCTAssertTrue(waitUntil { !matWin1.isSpillSaveInFlightForTesting })
        matWin1.close()

        // Simulate complete relaunch (wipe all in-memory state; zero failed saves, zero attachment jobs).
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        XCTAssertNotEqual(store2.trackingIncident.id, draft1ID)
        var reconciled = false
        store2.reconcilePersistedFailedSavesOnLaunch { reconciled = true }
        XCTAssertTrue(waitUntil { reconciled })

        XCTAssertEqual(store2.recoveredUnsentDrafts.map(\.incidentID), [draft1ID],
                       "H-01: Relaunch must surface the quit-spilled general draft UUID in recoveredUnsentDrafts")

        // Verify Restore adopts the original UUID and opens materials for that UUID!
        var openedDraftID: UUID?
        store2.openMaterialsWindowHandlerForTesting = { d in openedDraftID = d.incident.id }
        XCTAssertTrue(store2.restoreRecoveredUnsentDraft(draft1ID))
        XCTAssertEqual(store2.trackingIncident.id, draft1ID,
                       "H-01: Restoring unclaimed draft must adopt original incident UUID")
        XCTAssertEqual(openedDraftID, draft1ID)

        // Now simulate a 3rd launch where we explicitly Discard draft1 to reclaim shared spill quota!
        let store3 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconciled3 = false
        store3.reconcilePersistedFailedSavesOnLaunch { reconciled3 = true }
        XCTAssertTrue(waitUntil { reconciled3 })
        XCTAssertEqual(store3.recoveredUnsentDrafts.map(\.incidentID), [draft1ID])

        var discardedOK: Bool?
        store3.discardRecoveredUnsentDraft(draft1ID) { ok in discardedOK = ok }
        XCTAssertTrue(waitUntil { discardedOK != nil })
        XCTAssertEqual(discardedOK, true, "H-01: Explicit Discard must remove persisted spill files")
        XCTAssertTrue(store3.recoveredUnsentDrafts.isEmpty)
        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: spillDir.path)
            .filter { $0.hasPrefix(draft1ID.uuidString) }
        XCTAssertTrue(remainingFiles.isEmpty, "H-01: Discarding unclaimed draft must delete its spill files and reclaim quota")
    }

    // MARK: - H-02 (P1): Frozen-snapshot confirmation exports ONLY stored bytes (for both Copy and Save)

    @MainActor
    func testH30_02_FrozenSnapshotConfirmationExportsOnlyStoredBytesForCopyAndSave() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h02-spill-\(UUID().uuidString)", isDirectory: true)
        let failedSpillDir = isolation.rootDirectory.appendingPathComponent("h02-failed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: failedSpillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedSpillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let oldestID = store.trackingIncident.id
        store.notes = "FROZEN_BASE_NOTES_H02"
        // Write a spill file for oldestID
        let spillFile = spillDir.appendingPathComponent("\(oldestID.uuidString).json")
        let initialState = """
        {"sampleSlot":{"text":"INITIAL_SAMPLE","provenance":"user","displayName":"sample.md","resources":[],"sourceFormat":"markdown","windowScope":"full","startLineOffset":0,"startLineUnknown":false},"activeModeIndex":0,"includeDiagnostics":true,"diagnosticsEditRevision":1,"diagnosticsContentRevision":1,"explicitDiagnosticsChoice":false,"notes":"","textEditRevision":1}
        """
        try Data(initialState.utf8).write(to: spillFile)
        var seeded = false
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID, forceDiskScan: true) { _ in seeded = true }
        XCTAssertTrue(waitUntil { seeded })

        for i in 2...11 {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "DRAFT_\(i)"
        }

        // Fail material read on eviction -> unverifiable baseline with frozen base report only.
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url.lastPathComponent == spillFile.lastPathComponent {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            throw CocoaError(.fileReadNoSuchFile)
        }
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in self.isolation.rootDirectory.appendingPathComponent("h02-evict.md") }
        var evicted = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { _ in evicted = true }
        XCTAssertTrue(waitUntil { evicted && store.failedReportSaves.first?.spilledSnapshotURL != nil })
        let failedID = try XCTUnwrap(store.failedReportSaves.first?.id)
        var drained = false
        store.waitForPendingRecoveryPersistenceAsync(timeout: 3.0) { _ in drained = true }
        XCTAssertTrue(waitUntil { drained })

        // Relaunch with parent absent and replace disk spill with later sensitive document text!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let laterState = initialState.replacingOccurrences(of: "INITIAL_SAMPLE", with: "POST_FAILURE_SENSITIVE_TEXT")
        try Data(laterState.utf8).write(to: spillFile)

        let freshStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rec = false
        freshStore.reconcilePersistedFailedSavesOnLaunch { rec = true }
        XCTAssertTrue(waitUntil { rec })

        // Save Current Version click 1 -> reviews frozen snapshot only.
        let saveDest = isolation.rootDirectory.appendingPathComponent("h02-frozen-save.md")
        var save1: Bool?
        freshStore.retrySaveFailedReportSnapshot(failedID, to: saveDest, allowChangedMaterials: true, completion: { ok in save1 = ok })
        XCTAssertTrue(waitUntil { save1 != nil })
        XCTAssertEqual(save1, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saveDest.path))

        // Mutate spill file AGAIN between click 1 and click 2!
        let betweenState = initialState.replacingOccurrences(of: "INITIAL_SAMPLE", with: "BETWEEN_CLICK_SECRET")
        try Data(betweenState.utf8).write(to: spillFile)

        // Save Current Version click 2 -> MUST save ONLY the frozen report snapshot bytes!
        var save2: Bool?
        freshStore.retrySaveFailedReportSnapshot(failedID, to: saveDest, allowChangedMaterials: true, completion: { ok in save2 = ok })
        XCTAssertTrue(waitUntil { save2 != nil })
        XCTAssertEqual(save2, true)
        let savedContent = try String(contentsOf: saveDest, encoding: .utf8)
        XCTAssertTrue(savedContent.contains("FROZEN_BASE_NOTES_H02"))
        XCTAssertFalse(savedContent.contains("POST_FAILURE_SENSITIVE_TEXT"),
                       "H-02: Frozen-snapshot Save must NEVER append post-failure disk materials")
        XCTAssertFalse(savedContent.contains("BETWEEN_CLICK_SECRET"),
                       "H-02: Frozen-snapshot Save must NEVER append text changed between clicks")
    }

    // MARK: - H-03 (P2): Manual copy fallback refreshes immediately when public attachment is excluded or sharing unchecked

    @MainActor
    func testH30_03_ManualCopyFallbackRefreshesWhenPublicAttachmentExcludedOrSharingUnchecked() throws {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = false
        draft.materialContext = FeedbackMaterialContext(document: "# Public doc\n", sample: nil, originalURL: nil, provenance: "captured", displayName: "pub.md")
        draft.includeDocument = true
        draft.shareAttachment = true
        let publicToken = String(repeating: "a", count: 64)
        let publicURL = URL(string: "https://t.xykong.cc/feedback/files/\(publicToken).zip")!
        draft.uploadedAttachment = publicURL
        draft.uploadedAttachmentVisibility = "public"

        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        win.metadataInspectorForTesting = { _ in .absent }
        win.copyToPasteboard = { _ in false }
        win.updateStatus(failed: true)

        // Trigger Copy Report failure -> manual copy box shows public download link.
        win.clickCopyReportForTesting()
        XCTAssertFalse(win.isManualCopyFallbackHiddenForTesting)
        XCTAssertTrue(win.manualCopyTextForTesting.contains(publicURL.absoluteString),
                      "Precondition: manual copy box starts with public link")

        // Uncheck public sharing -> manual copy box MUST immediately drop the public link!
        win.setShareAttachmentForTesting(false)
        XCTAssertFalse(win.manualCopyTextForTesting.contains(publicURL.absoluteString),
                       "H-03: Unchecking public sharing must remove public download link from manual copy box")
        XCTAssertEqual(win.manualCopyTextForTesting, draft.finalReportText)

        // Restore public link, show manual copy box again, then uncheck Include current document -> MUST drop link!
        draft.shareAttachment = true
        draft.uploadedAttachment = publicURL
        draft.uploadedAttachmentVisibility = "public"
        win.clickCopyReportForTesting()
        XCTAssertTrue(win.manualCopyTextForTesting.contains(publicURL.absoluteString))
        win.setIncludeDocumentForTesting(false)
        XCTAssertFalse(win.manualCopyTextForTesting.contains(publicURL.absoluteString),
                       "H-03: Unchecking Include current document must remove public download link from manual copy box")
        XCTAssertEqual(win.manualCopyTextForTesting, draft.finalReportText)
    }

    // MARK: - H-04 (P2): Report window `.notFound` on Delete reports unconfirmed remote status (never "Local attachment draft discarded")

    @MainActor
    func testH30_04_ReportWindowNotFoundDeleteReportsUnconfirmedRemoteStatusNotLocalDiscard() throws {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("h04-jobs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: "# Uploaded\n", sample: nil, originalURL: nil, provenance: "captured", displayName: "u.md")
        draft.includeDocument = true
        let zip = try draft.prepareDocumentAttachment()
        let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)
        let zipBytes = try Data(contentsOf: zip)
        var job = try FeedbackAttachmentJob.prepare(draft, zip: zip, expectedZipSHA256: zipSHA)
        let recID = String(repeating: "e", count: 64)
        job.uploadState = .uploaded
        job.receipt = FeedbackAttachmentReceipt(
            id: recID,
            url: nil,
            size: zipBytes.count,
            sha256: zipSHA,
            delete_token: String(repeating: "f", count: 64),
            expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
            visibility: "private"
        )
        try job.save()

        let win = IncidentReportWindow(draft: job.draft())
        openedWindows.append(win)
        win.attachmentClient = { self.makeMockClient() }
        XCTAssertTrue(waitUntil { !win.isDeleteAttachmentHiddenForTesting })

        // Remove the local job directory BEFORE clicking Delete Uploaded Attachment!
        try FileManager.default.removeItem(at: job.folder)
        win.clickDeleteForTesting()

        let expectedMsg = ErrorFeedback.text("Local attachment record was already missing. Remote upload status could not be confirmed.")
        XCTAssertTrue(waitUntil { !win.isUploadingOrDeletingForTesting && win.statusTextForTesting == expectedMsg },
                      "H-04: Missing local record must report unconfirmed remote status; got: \(win.statusTextForTesting)")
        XCTAssertFalse(win.attachmentInfoTextForTesting.contains(ErrorFeedback.text("Local attachment draft discarded.")),
                       "H-04: Must NOT falsely report 'Local attachment draft discarded.'")
        XCTAssertTrue(win.attachmentInfoTextForTesting.contains("FM-\(recID)"),
                      "H-04: Should preserve safe reference when available: \(win.attachmentInfoTextForTesting)")
        XCTAssertFalse(win.isManageAttachmentsHiddenForTesting,
                       "H-04: Must expose Open My Feedback for refresh/follow-up")
    }

    // MARK: - H-05 (P2): Intact saved reproduction.zip remains reviewable & reusable when document.txt sidecar is missing

    @MainActor
    func testH30_05_IntactSavedZipRemainsReviewableAndReusableWhenSourceSidecarMissing() async throws {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("h05-jobs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.notes = "Saved zip only"
        draft.materialContext = FeedbackMaterialContext(document: "# Original\n", sample: nil, originalURL: nil, provenance: "captured", displayName: "orig.md")
        draft.includeDocument = true
        let zip = try draft.prepareDocumentAttachment()
        let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)
        let job = try await FeedbackAttachmentCoordinator.shared.prepare(
            draft,
            zip: zip,
            expectedZipSHA256: zipSHA,
            expectedRevocationGeneration: FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id)
        )

        // Remove `document.txt` while keeping valid `job.json` + verified `reproduction.zip` intact!
        try FileManager.default.removeItem(at: job.documentFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: job.zip.path))

        let meta = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        let hydrated = meta.draft()
        XCTAssertNil(hydrated.materialContext?.document)
        XCTAssertTrue(hydrated.restoredSourceDocumentMissing)
        XCTAssertTrue(hydrated.includeDocument, "H-05: Intact verified ZIP must keep includeDocument enabled on review")
        XCTAssertEqual(hydrated.attachmentURL, job.zip)
        XCTAssertTrue(hydrated.attachmentZipVerified)

        let win = IncidentReportWindow(draft: hydrated)
        openedWindows.append(win)
        let initialReady = await waitUntilAsync { !win.isPreparingForTesting && win.isRevealEnabledForTesting }
        XCTAssertTrue(initialReady,
                      "H-05: Review Attachment must remain enabled for the surviving verified ZIP (preparing=\(win.isPreparingForTesting), reveal=\(win.isRevealEnabledForTesting), info=\(win.attachmentInfoTextForTesting), status=\(win.statusTextForTesting), submit=\(win.isSubmitEnabledForTesting))")
        XCTAssertTrue(win.isSubmitEnabledForTesting)

        // Uncheck and recheck Include current document -> MUST re-adopt the surviving verified ZIP!
        win.setIncludeDocumentForTesting(false)
        XCTAssertFalse(win.isRevealEnabledForTesting)
        win.setIncludeDocumentForTesting(true)
        let recheckedReady = await waitUntilAsync { !win.isPreparingForTesting && win.isRevealEnabledForTesting }
        XCTAssertTrue(recheckedReady,
                      "H-05: Rechecking Include current document with unchanged options must reuse intact saved ZIP (preparing=\(win.isPreparingForTesting), reveal=\(win.isRevealEnabledForTesting), info=\(win.attachmentInfoTextForTesting), status=\(win.statusTextForTesting))")

        // Editing notes with diagnostics included requires rebuild, which MUST remain disabled without a source document!
        win.simulateNotesEditForTesting("Changed notes needing rebuild")
        let rebuildDisabled = await waitUntilAsync { !win.isPreparingForTesting && !win.isRevealEnabledForTesting }
        XCTAssertTrue(rebuildDisabled,
                      "H-05: Rebuilding without a source document must remain disabled")
    }

    // MARK: - H-06 (P2): General feedback Save Snapshot replaces an existing destination after clipboard failure

    @MainActor
    func testH30_06_SaveOperationActionFailureSnapshotReplacesExistingDestinationWithConfirmation() throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "H06_REPLACE_SNAPSHOT_CONTENT"
        // Trigger clipboard failure so operationActionFailure is populated.
        XCTAssertFalse(store.copyReport(using: { _ in false }))
        XCTAssertNotNil(store.visibleOperationActionFailure)

        // Pre-create an existing writable destination file (unconfirmed existing!).
        let dest = isolation.rootDirectory.appendingPathComponent("h06-existing.md")
        try "OLD_CONTENT".write(to: dest, atomically: true, encoding: .utf8)

        var confirmCalls = 0
        store.replaceConfirmationProviderForTesting = { url, _ in
            XCTAssertEqual(url.standardizedFileURL, dest.standardizedFileURL)
            confirmCalls += 1
            return true
        }
        var savedOK: Bool?
        store.saveOperationActionFailureSnapshot(to: dest, completion: { ok in savedOK = ok })
        XCTAssertTrue(waitUntil { savedOK != nil })
        XCTAssertEqual(confirmCalls, 1, "H-06: Save Snapshot must run revision-bound replacement confirmation")
        XCTAssertEqual(savedOK, true, "H-06: Confirmed Save Snapshot over an existing file must succeed instead of failing destinationChanged")
        let written = try String(contentsOf: dest, encoding: .utf8)
        XCTAssertTrue(written.contains("H06_REPLACE_SNAPSHOT_CONTENT"))
    }

    // MARK: - H-07 (P2): Locked direct-registration marker retains Stop Tracking suppression across refreshes until removed

    @MainActor
    func testH30_07_LockedDirectRegistrationMarkerRetainsStopTrackingSuppressionAcrossRefreshesUntilRemoved() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h07-followup-\(UUID().uuidString)", isDirectory: true)
        let regDir = dir.appendingPathComponent("direct", isDirectory: true)
        try FileManager.default.createDirectory(at: regDir, withIntermediateDirectories: true)
        let stateFile = dir.appendingPathComponent("follow-up.json")

        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        let reg = PendingDirectFeedbackRegistration(incidentID: incident.id, date: Date(), createdAt: Date())
        try reg.persist(in: regDir)
        let markerFile = regDir.appendingPathComponent("direct-reg-\(incident.id.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerFile.path))

        // Lock the marker with UF_IMMUTABLE (Finder-locked!) so unlink fails with EPERM while remaining readable!
        XCTAssertEqual(chflags(markerFile.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(markerFile.path, 0) }

        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "feedback.followReplies")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: dir.appendingPathComponent("prefs.plist"), alwaysReload: false),
            localStore: defaults,
            migrateFromAppGroup: false
        )
        prefs.feedbackFollowRepliesEnabled = true

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round30HostMockProtocol.self]
        Round30HostMockProtocol.lock.withLock {
            Round30HostMockProtocol.handler = { _ in
                (200, ["Content-Type": "application/json"], Data("[]".utf8))
            }
        }
        let session = URLSession(configuration: cfg)

        let controller = FeedbackFollowUpController(
            file: stateFile,
            session: session,
            defaults: defaults,
            attachmentJobsProvider: { [] },
            directRegistrationDirectory: regDir,
            sharedPreference: prefs
        )
        controller.start()
        let initialRegistered = await waitUntilAsync { controller.state.reports.contains(where: { $0.incident == incident.id }) }
        XCTAssertTrue(initialRegistered,
                      "Precondition: initial drain registers the incident")

        // User stops tracking the report -> history saves, marker cannot be unlinked because UF_IMMUTABLE is set!
        controller.untrack(incident.id)
        let persistedAfterUntrack = await waitUntilAsync { !controller.hasPendingTerminationPersistence }
        XCTAssertTrue(persistedAfterUntrack)
        XCTAssertFalse(controller.state.reports.contains(where: { $0.incident == incident.id }))

        // Perform TWO subsequent refresh cycles while marker is STILL locked -> MUST NOT re-register!
        for _ in 0..<2 {
            controller.consumePendingDirectRegistrations()
            await controller.waitForDirectRegistrationDrainForTesting()
            XCTAssertFalse(controller.state.reports.contains(where: { $0.incident == incident.id }),
                           "H-07: Locked direct-registration marker must keep Stop Tracking suppression intact across refreshes")
        }

        // Now unlock the marker -> next drain removes it and clears suppression cleanly!
        XCTAssertEqual(chflags(markerFile.path, 0), 0)
        controller.consumePendingDirectRegistrations()
        await controller.waitForDirectRegistrationDrainForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerFile.path))
        XCTAssertFalse(controller.state.reports.contains(where: { $0.incident == incident.id }))
    }

    // MARK: - H-08 (P2): Review Last Error (`showLatest`) runs bounded supplement collection BEFORE display

    @MainActor
    func testH30_08_ShowLatestRunsSupplementCollectionBeforeDisplay() throws {
        var supplementCalls = 0
        ErrorFeedback.supplementProvider = { incident, completion in
            supplementCalls += 1
            var enriched = incident
            enriched.quickLookCheck = IncidentQuickLookCheck(
                date: Date(),
                fields: ["installedCopyRegistered": "true", "signature": "valid"]
            )
            completion(enriched)
        }
        let incident = ErrorFeedback.capture(.fileRead, stage: "read-input")
        XCTAssertNil(incident.quickLookCheck)

        ErrorFeedback.showLatest()
        XCTAssertTrue(waitUntil { ErrorFeedback.windowForTesting(incidentID: incident.id) != nil })
        let win = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(win)
        XCTAssertEqual(supplementCalls, 1, "H-08: showLatest must run supplementProvider before showing draft")
        XCTAssertNotNil(win.draft.incident.quickLookCheck,
                        "H-08: Inspected diagnostics must already include the Quick Look supplement before user clicks Continue")
        XCTAssertTrue(win.draft.diagnosticsText.contains("installedCopyRegistered: true"))

        // Continuing should NOT run supplementProvider a second time or add unseen fields!
        var openedURL: URL?
        ErrorFeedback.defaultOpenURLForTesting = { url in
            openedURL = url
            return true
        }
        win.setIncludeDocumentForTesting(false)
        win.clickSubmitForTesting()
        XCTAssertTrue(waitUntil { openedURL != nil })
        XCTAssertEqual(supplementCalls, 1, "H-08: Submitting after Review Last Error must not re-run supplement collection")
    }

    // MARK: - H-09 (P2): Delayed browser launch failure routes to live replacement window after original closed

    @MainActor
    func testH30_09_DelayedBrowserFailureRoutesToReplacementWindowAfterOriginalClosed() throws {
        var pendingSupplementCompletion: ((ErrorIncident) -> Void)?
        ErrorFeedback.supplementProvider = { _, completion in
            pendingSupplementCompletion = completion
        }
        ErrorFeedback.defaultOpenURLForTesting = { _ in false }

        let incident = ErrorFeedback.capture(.fileRead, stage: "read-input")
        let draft = IncidentDraft(incident)
        draft.includeDocument = false

        // Open original report window A, submit (starts pending supplement), then close A!
        ErrorFeedback.showDraft(draft)
        let winA = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(winA)
        winA.clickSubmitForTesting()
        XCTAssertTrue(waitUntil { pendingSupplementCompletion != nil })
        winA.close()
        XCTAssertNil(ErrorFeedback.windowForTesting(incidentID: incident.id))

        // Reopen the SAME incident in replacement window B with user edits before supplement completes!
        ErrorFeedback.showDraft(draft)
        let winB = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(winB)
        XCTAssertFalse(winB === winA)
        winB.simulateNotesEditForTesting("User edits in replacement window B")

        // Now supplement completes and browser launch returns false -> MUST route failure to live window B!
        pendingSupplementCompletion?(incident)
        XCTAssertTrue(waitUntil { !winB.isFailureActionsHiddenForTesting },
                      "H-09: Delayed browser failure after original window closed must surface failure banner & recovery actions on replacement window B")
        XCTAssertEqual(winB.notesTextForTesting, "User edits in replacement window B",
                       "H-09: Routing delayed failure to replacement window B must preserve B's latest edits")
    }

    // MARK: - H-10 (P2): Closing deferred search window discards by ID without blocking symlink resolution on main thread

    @MainActor
    func testH30_10_ClosingDeferredSearchWindowDiscardsByIDWithoutBlockingSymlinkResolution() throws {
        let store = DocumentWindowPlacementStore()
        var blockingResolveCalled = false
        store.onBlockingSymlinkResolveForTesting = { _ in blockingResolveCalled = true }

        let dir = isolation.rootDirectory.appendingPathComponent("h10-win-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let placement = try XCTUnwrap(SearchWindowPlacement(
            frame: CGRect(x: 100, y: 100, width: 600, height: 500),
            displayID: 1
        ))
        // Queue placement for A and B (B stays pending throughout).
        _ = store.set(placement, for: fileA, canonicalPath: fileA.standardizedFileURL.path)
        _ = store.set(placement, for: fileB, canonicalPath: fileB.standardizedFileURL.path)

        let winA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        winA.isReleasedWhenClosed = false
        // Attach deferred placement to winA (simulating multi-tab/full-screen window with nil canonicalPath).
        _ = WindowAccessor.applyPendingSearchPlacement(
            to: winA,
            for: fileA,
            canonicalPath: nil,
            store: store,
            allowBlockingSymlinkResolution: false,
            fullScreenContextProvider: { _ in true }
        )

        // Newer open for A without placement removes A's entry & mapping while B stays pending!
        _ = store.recordArrivalIfNewer(for: fileA, canonicalPath: fileA.standardizedFileURL.path, arrivalSequence: store.currentSequence + 1)
        XCTAssertTrue(store.hasPendingPlacements, "Precondition: B remains pending")

        blockingResolveCalled = false
        WindowAccessor.clearDeferredSearchPlacement(for: winA)
        XCTAssertFalse(blockingResolveCalled,
                       "H-10: Closing a deferred search window must NOT perform synchronous symlink resolution on the main thread")
        XCTAssertNotNil(store.peekID(for: fileB, canonicalPath: fileB.standardizedFileURL.path, allowBlockingResolve: false),
                        "H-10: Clearing A's deferred placement must leave B's pending placement intact")
    }

    // MARK: - H-11 (P2): First-time local staging failure (ENOSPC) gives storage guidance instead of blaming nonexistent upload

    @MainActor
    func testH30_11_FirstTimeLocalStagingOutOfSpaceFailureDoesNotTellUserToDeleteNonexistentUpload() throws {
        // Point FeedbackAttachmentJob.root to a regular file so local staging fails cleanly with a
        // filesystem error (no persisted job exists!).
        let blockingFile = isolation.rootDirectory.appendingPathComponent("h11-not-a-dir")
        try Data("x".utf8).write(to: blockingFile)
        FeedbackAttachmentJob.directoryOverride = blockingFile
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: "# New Incident\n", sample: nil, originalURL: nil, provenance: "captured", displayName: "new.md")
        draft.includeDocument = true

        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        XCTAssertTrue(waitUntil { !win.isPreparingForTesting && win.isRevealEnabledForTesting && win.isSubmitEnabledForTesting })

        win.clickSubmitForTesting()
        XCTAssertTrue(waitUntil {
            !win.isUploadingOrDeletingForTesting
                && win.isSubmitEnabledForTesting
                && !win.statusTextForTesting.contains("Preparing current document…")
                && !win.statusTextForTesting.contains("Opens GitHub")
        }, "H-11: Upload staging failure must settle with an actionable error; status=\(win.statusTextForTesting)")
        XCTAssertTrue(win.isDeleteAttachmentHiddenForTesting, "Precondition: no prior job exists so Delete is hidden")
        XCTAssertFalse(win.statusTextForTesting.contains("Delete the previous uploaded attachment"),
                       "H-11: First-time local staging failure with no persisted job must NOT tell user to delete a nonexistent upload: \(win.statusTextForTesting)")
        XCTAssertTrue(win.statusTextForTesting.contains("locally") || win.statusTextForTesting.contains("disk space"),
                      "H-11: Must show honest local preparation/storage guidance: \(win.statusTextForTesting)")
    }

    // MARK: - H-12 (P2): Report save, archive save, restored rows, and spill cleanup use `.fileSave` & allowlisted stages

    @MainActor
    func testH30_12_ReportSaveArchiveSaveAndSpillCleanupPreserveFileSaveKindAndAllowlistedStages() throws {
        let failedReport = GeneralFeedbackDraftStore.FailedReportSave(
            id: UUID(),
            originIncidentID: UUID(),
            originNotesRevision: 1,
            originDiagnosticsRevision: 1,
            originDiagnosticsContentRevision: 1,
            originSaveRequestID: 1,
            snapshot: "report body",
            defaultFilename: "report.md",
            isArchivedOldestDraft: false,
            needsMaterialReassembly: false,
            lastRetryErrorKey: nil,
            error: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        )
        XCTAssertEqual(failedReport.failureDraft.incident.kind, .fileSave)
        XCTAssertEqual(failedReport.failureDraft.incident.stage, ErrorIncident.Stage.reportSave)
        XCTAssertTrue(failedReport.failureDraft.incident.isValid)
        XCTAssertTrue(failedReport.failureDraft.incident.report.contains("Operation: fileSave"))
        XCTAssertTrue(failedReport.failureDraft.incident.report.contains("Stage: report-save"))

        let failedArchive = GeneralFeedbackDraftStore.FailedReportSave(
            id: UUID(),
            originIncidentID: UUID(),
            originNotesRevision: 1,
            originDiagnosticsRevision: 1,
            originDiagnosticsContentRevision: 1,
            originSaveRequestID: 0,
            snapshot: "archive body",
            defaultFilename: "archive.md",
            isArchivedOldestDraft: true,
            needsMaterialReassembly: false,
            lastRetryErrorKey: nil,
            error: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        )
        XCTAssertEqual(failedArchive.failureDraft.incident.kind, .fileSave)
        XCTAssertEqual(failedArchive.failureDraft.incident.stage, ErrorIncident.Stage.archiveSave)
        XCTAssertTrue(failedArchive.failureDraft.incident.isValid)

        for stage in [
            ErrorIncident.Stage.reportSave,
            ErrorIncident.Stage.archiveSave,
            ErrorIncident.Stage.reportSaveRestored,
            ErrorIncident.Stage.archiveSaveRestored,
            ErrorIncident.Stage.failedSaveSpillCleanup,
        ] {
            let inc = ErrorIncident(kind: .fileSave, source: .app, stage: stage)
            XCTAssertEqual(inc.stage, stage, "H-12: Stage '\(stage)' must survive allowlist validation")
            XCTAssertTrue(inc.isValid)
            let roundTripped = try XCTUnwrap(ErrorIncident.decode(try inc.encoded()))
            XCTAssertEqual(roundTripped.kind, .fileSave)
            XCTAssertEqual(roundTripped.stage, stage)
        }
    }

    // MARK: - H-13 (P3): Quick Look diagnostics classifies invalid schema-2 `committed` (missing txID) and unsupported schema cleanly

    func testH30_13_QuickLookDiagnosticsRejectsSchema2CommittedWithoutTransactionIDAndUnsupportedSchema() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h13-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Case 1: Schema 2 `committed` WITHOUT `transactionID` -> MUST report "unreadable", NOT "committed"!
        let missingTxURL = dir.appendingPathComponent("v2-missing-tx.json")
        try Data("{\"schemaVersion\":2,\"transactionState\":\"committed\"}".utf8).write(to: missingTxURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: missingTxURL), "unreadable",
                       "H-13: Schema-2 committed ledger missing transactionID must NOT report committed")

        // Case 2: Unsupported schemaVersion 99 with `active` -> MUST report "unsupported", NOT "active"!
        let futureURL = dir.appendingPathComponent("v99-active.json")
        try Data("{\"schemaVersion\":99,\"transactionState\":\"active\",\"transactionID\":\"tx-99\"}".utf8).write(to: futureURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: futureURL), "unsupported",
                       "H-13: Unsupported schema version must NOT report active")

        // Case 3: Valid schema-2 committed WITH transactionID -> reports "committed".
        let validV2URL = dir.appendingPathComponent("v2-valid-committed.json")
        try Data("{\"schemaVersion\":2,\"transactionState\":\"committed\",\"transactionID\":\"tx-valid\"}".utf8).write(to: validV2URL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: validV2URL), "committed")

        // Case 4: Valid legacy schema-1 committed without transactionID -> still reports "committed".
        let legacyURL = dir.appendingPathComponent("v1-committed.json")
        try Data("{\"schemaVersion\":1,\"transactionState\":\"committed\"}".utf8).write(to: legacyURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: legacyURL), "committed")
    }

    // MARK: - H-14 (P3): Quick Look self-test `setup-failed` preserved across capture, validation, and supplement sanitizer

    func testH30_14_SetupFailedProbeOutcomePreservedAcrossPersistenceCaptureValidationAndSanitization() throws {
        let localDefaults = makeIsolatedDefaults()
        let prevProvider = ErrorFeedback.probeDefaultsProvider
        ErrorFeedback.probeDefaultsProvider = { localDefaults }
        defer { ErrorFeedback.probeDefaultsProvider = prevProvider }

        // Earlier verified result was "rendered"; latest setup attempt failed with "setup-failed".
        localDefaults.set("rendered", forKey: "quickLookLastVerifiedProbeResult")
        localDefaults.set("setup-failed", forKey: "quickLookLastProbeResult")

        let incident = ErrorFeedback.capture(.quickLook, reason: .resourceUnavailable, stage: "self-test-setup")
        XCTAssertEqual(incident.previewTest, "setup-failed",
                       "H-14: Capture must preserve 'setup-failed' instead of converting it to 'not-run'")
        XCTAssertTrue(incident.isValid, "H-14: ErrorIncident.isValid must accept previewTest == 'setup-failed'")

        let sanitized = IncidentQuickLookCheck.sanitize([
            "lastExplicitPreviewTest": "setup-failed",
            "lastVerifiedPreviewTest": "rendered",
            "actualFinderProvider": "unknown-registration-is-not-runtime-proof",
        ])
        XCTAssertEqual(sanitized["lastExplicitPreviewTest"], "setup-failed",
                       "H-14: Supplement sanitizer must retain 'setup-failed'")
        XCTAssertEqual(sanitized["lastVerifiedPreviewTest"], "rendered",
                       "H-14: Prior verified outcome must remain separate and preserved")

        let check = IncidentQuickLookCheck(date: Date(), fields: sanitized)
        XCTAssertTrue(check.isValid)
        var enriched = incident
        enriched.quickLookCheck = check
        XCTAssertTrue(enriched.isValid)
        let roundTripped = try XCTUnwrap(ErrorIncident.decode(try enriched.encoded()))
        XCTAssertEqual(roundTripped.previewTest, "setup-failed")
        XCTAssertEqual(roundTripped.quickLookCheck?.fields["lastExplicitPreviewTest"], "setup-failed")
        XCTAssertEqual(roundTripped.quickLookCheck?.fields["lastVerifiedPreviewTest"], "rendered")
    }
}
