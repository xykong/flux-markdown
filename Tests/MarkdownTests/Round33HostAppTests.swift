import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round33HostMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func setHandler(_ newHandler: ((URLRequest) -> (Int, [String: String], Data))?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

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
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (status, headers, data) = h(req)
            if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            }
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 33 Wave R33-3 (Host App & CLI: H-01..H-23).
final class Round33HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r33-host")
        Round33HostMockProtocol.setHandler(nil)
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        AppDelegate.presentOpenFailureForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            for win in openedMaterialWindows {
                win.window?.isReleasedWhenClosed = false
                win.close()
            }
            openedMaterialWindows.removeAll()
            Self.resetMainActorHooks()
        }
        Round33HostMockProtocol.setHandler(nil)
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        AppDelegate.presentOpenFailureForTesting = nil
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
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
        GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
        GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = nil
        GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = nil
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
        GeneralFeedbackDraftStore.discardOperationTimeoutForTesting = nil
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
        GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.discardTransactionWriterForTesting = nil
        FeedbackMaterialWindow.afterFirstDiscardRollbackWriteForTesting = nil
        FeedbackMaterialWindow.discardRollbackRemoverForTesting = nil
        FeedbackMaterialWindow.beforeDiscardCommitPointHookForTesting = nil
        FeedbackMaterialWindow.afterDiscardCommitPointHookForTesting = nil
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = nil
        FeedbackMaterialWindow.productionDiscardLstatForTesting = nil
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = nil
        FeedbackMaterialWindow.productionDiscardRenameForTesting = nil
        FeedbackMaterialWindow.accessibilityNotificationObserverForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.shared.resetLimitsForTesting(maxGlobalPending: 2)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    private func makeIsolatedTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r33-host-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func writeUTF8(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @MainActor
    private func seedDiskSpillState(incidentID: UUID, sampleText: String, in spillDir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "sampleSlot": [
                "text": sampleText,
                "provenance": "sample",
                "resources": [],
            ],
            "activeModeIndex": 0,
            "includeDiagnostics": true,
            "diagnosticsEditRevision": 1,
            "diagnosticsContentRevision": 1,
            "explicitDiagnosticsChoice": false,
            "notes": "",
            "textEditRevision": 0,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        let url = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        try data.write(to: url)
        return url
    }

    private func makeIsolatedFollowUpDefaults(_ suffix: String) -> UserDefaults {
        let suite = "com.xykong.Markdown.tests.r33.\(suffix).\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    // MARK: - H-01 (P0): Stale earlier-session recovery row cannot reappear or discard live materials edits

    @MainActor
    func testH33_01_staleRecoveredRowCannotDiscardLiveMaterialsWindowEdits() throws {
        let tmp = try makeIsolatedTempDir("h01")
        let materialSpillDir = tmp.appendingPathComponent("materials", isDirectory: true)
        let failedSpillDir = tmp.appendingPathComponent("failed", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = materialSpillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedSpillDir

        let idA = UUID()
        let spillA = try seedDiskSpillState(incidentID: idA, sampleText: "# Earlier session A", in: materialSpillDir)
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })

        // Initial scan surfaces earlier-session A.
        var initialDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { initialDone = true }
        XCTAssertTrue(waitUntil { initialDone })
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [idA])
        let staleSummaryA = try XCTUnwrap(store.recoveredUnsentDrafts.first)

        // Start a delayed rescan (as triggered by dismissing another material-reassembling failed save).
        let scanEntered = DispatchSemaphore(value: 0)
        let releaseScan = DispatchSemaphore(value: 0)
        var delayedBlockedOnce = false
        let blockLock = NSLock()
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            blockLock.lock()
            let shouldBlock = !delayedBlockedOnce
            delayedBlockedOnce = true
            blockLock.unlock()
            if shouldBlock {
                scanEntered.signal()
                _ = releaseScan.wait(timeout: .now() + 5.0)
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: spillA.path)
            let size = (attrs[.size] as? Int) ?? 0
            let mtime = (attrs[.modificationDate] as? Date) ?? Date()
            return [(url: spillA, mtime: mtime, size: size)]
        }

        var delayedScanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { delayedScanDone = true }
        XCTAssertEqual(scanEntered.wait(timeout: .now() + 3.0), .success)

        // While the rescan is still pending on disk, restore A, open its live materials editor, and edit it!
        var liveWindow: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { matDraft in
            let w = FeedbackMaterialWindow(matDraft)
            w.window?.isReleasedWhenClosed = false
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            self.openedMaterialWindows.append(w)
            liveWindow = w
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(idA, openMaterialsWindow: true))
        let editor = try XCTUnwrap(liveWindow)
        editor.setSourceTextForTesting("# Brand-new live sample edits for A")

        // Release the delayed rescan.
        releaseScan.signal()
        XCTAssertTrue(waitUntil { delayedScanDone && editor.hasCompletedInitialSpillProbeForTesting })

        // 1. Live ownership recomputed at completion -> A must NOT reappear under earlier-session materials!
        XCTAssertTrue(
            store.recoveredUnsentDrafts.isEmpty,
            "H33-01: Delayed scan completion must recompute claimed IDs and never put restored live draft A back"
        )

        // 2. Even a direct earlier-session discard attempt (`allowClosingEditor: false`) MUST refuse!
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        var discardResult: Bool?
        FeedbackMaterialWindow.discardArchivedMaterials(
            for: idA,
            isEvictedCleanup: false,
            allowClosingEditor: false,
            expectedUnclaimedDiskInventory: staleSummaryA
        ) { ok, _ in
            discardResult = ok
        }
        XCTAssertTrue(waitUntil { discardResult != nil })
        XCTAssertEqual(discardResult, false, "H33-01: Earlier-session discard must refuse to close a live editor")
        XCTAssertFalse(editor.isClosedForTesting, "Live editor must remain open")
        XCTAssertEqual(editor.sampleTextForTesting, "# Brand-new live sample edits for A")
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillA.path), "Disk copy must not be deleted by stale discard")

        // 3. Also verify obsolete scan generations are rejected when a newer scan finishes first.
        let idC = UUID()
        let spillC = try seedDiskSpillState(incidentID: idC, sampleText: "# Earlier C", in: materialSpillDir)
        let idD = UUID()
        let spillD = try seedDiskSpillState(incidentID: idD, sampleText: "# Earlier D", in: materialSpillDir)
        let scan1Entered = DispatchSemaphore(value: 0)
        let releaseScan1 = DispatchSemaphore(value: 0)
        var enumCalls = 0
        let enumLock = NSLock()
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            enumLock.lock()
            enumCalls += 1
            let callNum = enumCalls
            enumLock.unlock()
            if callNum == 1 {
                scan1Entered.signal()
                _ = releaseScan1.wait(timeout: .now() + 5.0)
                return [(url: spillC, mtime: Date(), size: 64)]
            }
            return [(url: spillD, mtime: Date(), size: 64)]
        }
        var scan1Done = false
        var scan2Done = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scan1Done = true }
        XCTAssertEqual(scan1Entered.wait(timeout: .now() + 3.0), .success)
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scan2Done = true }
        // Wait for scan2 only after scan1 releases (serial spill queue) — scan1 finishes first on queue,
        // so its MainActor callback sees scanGen=1 != current scanGen=2 and gets rejected!
        releaseScan1.signal()
        XCTAssertTrue(waitUntil { scan1Done && scan2Done })
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [idD], "Obsolete scan generation must be rejected")
    }

    // MARK: - H-02 (P1): Saving oldest draft retains an alternate's excluded user-edited diagnostics

    @MainActor
    func testH33_02_saveOldestDraftRetainsAlternatesExcludedEditedDiagnostics() throws {
        let tmp = try makeIsolatedTempDir("h02")
        FeedbackMaterialWindow.spillDirectoryForTesting = tmp.appendingPathComponent("materials", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = tmp.appendingPathComponent("failed", isDirectory: true)

        let doc1 = tmp.appendingPathComponent("doc1.md")
        let doc2 = tmp.appendingPathComponent("doc2.md")
        let doc3 = tmp.appendingPathComponent("doc3.md")
        try writeUTF8("# Document One\n", to: doc1)
        try writeUTF8("# Document Two\n", to: doc2)
        try writeUTF8("# Document Three\n", to: doc3)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let targetIncidentID = store.trackingIncident.id
        store.notes = "Initial issue notes"
        store.diagnostics = "D1-UNIQUE-EXCLUDED-DIAGNOSTICS"
        store.includeDiagnostics = false

        // Open materials window and select 3 distinct documents so doc1 becomes a retained alternate
        // holding `customDiagnostics = D1`, `includeDiagnostics = false`, `userEditedDiagnostics = true`.
        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        matWin.window?.isReleasedWhenClosed = false
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        openedMaterialWindows.append(matWin)
        XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })

        matWin.beginChooseDocumentForTesting(doc1)
        XCTAssertTrue(waitUntil { !matWin.isChoosingDocumentForTesting && matWin.documentTextForTesting == "# Document One\n" })
        matWin.beginChooseDocumentForTesting(doc2)
        XCTAssertTrue(waitUntil { !matWin.isChoosingDocumentForTesting && matWin.documentTextForTesting == "# Document Two\n" })
        matWin.beginChooseDocumentForTesting(doc3)
        XCTAssertTrue(waitUntil { !matWin.isChoosingDocumentForTesting && matWin.hasAlternateSnapshotForTesting })

        // Re-enable diagnostics in parent and replace with D2 (syncs active snapshot only, not the alternate!).
        store.includeDiagnostics = true
        store.diagnostics = "D2-ACTIVE-PARENT-DIAGNOSTICS"

        // Archive target draft + 9 more drafts so target is the oldest of 10 in `previousDrafts`.
        store.startNewReport(preserveCurrent: true)
        for i in 1...9 {
            store.notes = "Filler draft \(i)"
            store.startNewReport(preserveCurrent: true)
        }
        store.notes = "11th draft forcing eviction"
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertEqual(store.oldestEvictableDraftIfStartingNewReport?.id, targetIncidentID)

        let exportURL = tmp.appendingPathComponent("oldest-export.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL }

        var finishedResult: Bool?
        store.startNewReportWithEvictionCheck { finishedResult = $0 }
        XCTAssertTrue(waitUntil { finishedResult != nil })

        let exportedText = try String(contentsOf: exportURL, encoding: .utf8)
        XCTAssertTrue(exportedText.contains("D2-ACTIVE-PARENT-DIAGNOSTICS"), "Export should include active parent diagnostics D2")
        XCTAssertFalse(exportedText.contains("D1-UNIQUE-EXCLUDED-DIAGNOSTICS"), "Excluded diagnostics D1 must stay out of exported file")
        XCTAssertEqual(finishedResult, false, "H33-02: Eviction must pause when alternate holds omitted user-edited diagnostics")
        XCTAssertTrue(
            store.previousDrafts.contains(where: { $0.id == targetIncidentID }),
            "H33-02: Oldest draft must be retained instead of evicted and losing D1"
        )
        XCTAssertEqual(
            store.statusKey,
            "Saved text-only copy of the oldest draft. Alternate diagnostic edits were retained until you review or explicitly discard the draft."
        )
    }

    // MARK: - H-03 (P1): Persistent material read error still allows explicit report-only recovery

    @MainActor
    func testH33_03_persistentMaterialReadFailureOffersExplicitReportOnlyExport() throws {
        let tmp = try makeIsolatedTempDir("h03")
        let materialSpillDir = tmp.appendingPathComponent("materials", isDirectory: true)
        let failedSpillDir = tmp.appendingPathComponent("failed", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = materialSpillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedSpillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let oldestID = store.trackingIncident.id
        store.notes = "Intact report text that must remain recoverable"
        store.diagnostics = "Diag line"

        // Seed saved material spill on disk for oldestID and force reads to fail persistently.
        _ = try seedDiskSpillState(incidentID: oldestID, sampleText: "# Unreadable disk sample", in: materialSpillDir)
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(oldestID)
        XCTAssertTrue(FeedbackMaterialWindow.hasUserEditedMaterials(for: oldestID))
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }

        // Fill 10 archived drafts with `oldestID` oldest, then trigger Save Oldest Draft.
        store.startNewReport(preserveCurrent: true)
        for i in 1...9 {
            store.notes = "Draft \(i)"
            store.startNewReport(preserveCurrent: true)
        }
        store.notes = "Draft 11"

        let exportURL = tmp.appendingPathComponent("oldest-fail.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL }
        var evictDone = false
        store.startNewReportWithEvictionCheck { _ in evictDone = true }
        XCTAssertTrue(waitUntil { evictDone && !store.failedReportSaves.isEmpty })

        // Wait for failed-save index persistence, then simulate a relaunch in a fresh store.
        var persistedOK = false
        store.waitForPendingRecoveryPersistenceAsync(timeout: 3.0) { persistedOK = $0 }
        XCTAssertTrue(waitUntil { persistedOK })

        let relaunched = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        relaunched.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })

        let row = try XCTUnwrap(relaunched.failedReportSaves.first { $0.originIncidentID == oldestID })
        XCTAssertTrue(row.needsMaterialReassembly)
        XCTAssertTrue(row.materialReadFailed, "H33-03: Persistent material read failure flag must survive relaunch")

        // Normal Copy This Snapshot fails because materials remain unreadable.
        var normalCopyOK: Bool?
        _ = relaunched.copyFailedReportSnapshot(row.id, using: { _ in true }) { normalCopyOK = $0 }
        XCTAssertTrue(waitUntil { normalCopyOK != nil })
        XCTAssertEqual(normalCopyOK, false)

        // Explicit Copy Report Only succeeds with the intact report text AND preserves the unresolved row!
        var copiedText: String?
        var reportOnlyCopyOK: Bool?
        _ = relaunched.copyFailedReportSnapshot(row.id, reportOnly: true, using: { text in
            copiedText = text
            return true
        }) { reportOnlyCopyOK = $0 }
        XCTAssertTrue(waitUntil { reportOnlyCopyOK != nil })
        XCTAssertEqual(reportOnlyCopyOK, true, "H33-03: Copy Report Only must recover intact base report")
        XCTAssertTrue(copiedText?.contains("Intact report text that must remain recoverable") == true)
        XCTAssertNotNil(relaunched.failedReportSaves.first { $0.id == row.id }, "Unresolved row must stay present for full recovery")
        XCTAssertEqual(
            relaunched.failedReportSaves.first { $0.id == row.id }?.lastRetryErrorKey,
            "Copied the report text without reproduction materials. The unresolved draft was kept so you can retry full recovery later."
        )

        // Explicit Save Report Only also writes the intact report text AND preserves the unresolved row!
        let reportOnlyURL = tmp.appendingPathComponent("report-only.md")
        var reportOnlySaveOK: Bool?
        relaunched.retrySaveFailedReportSnapshot(row.id, to: reportOnlyURL, reportOnly: true) { reportOnlySaveOK = $0 }
        XCTAssertTrue(waitUntil { reportOnlySaveOK != nil })
        XCTAssertEqual(reportOnlySaveOK, true, "H33-03: Save Report Only must write intact base report")
        let savedText = try String(contentsOf: reportOnlyURL, encoding: .utf8)
        XCTAssertTrue(savedText.contains("Intact report text that must remain recoverable"))
        XCTAssertNotNil(relaunched.failedReportSaves.first { $0.id == row.id }, "Row must remain for later full recovery retry")
        XCTAssertEqual(
            relaunched.failedReportSaves.first { $0.id == row.id }?.lastRetryErrorKey,
            "Saved the report text without reproduction materials. The unresolved draft was kept so you can retry full recovery later."
        )
    }

    // MARK: - H-04 (P1): Current-version copy & save reject a sample edited while disk scan is in flight

    @MainActor
    func testH33_04_currentVersionCopyAndSaveRejectSampleEditedDuringDiskScan() throws {
        let tmp = try makeIsolatedTempDir("h04")
        let materialSpillDir = tmp.appendingPathComponent("materials", isDirectory: true)
        let failedSpillDir = tmp.appendingPathComponent("failed", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = materialSpillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedSpillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let originID = store.trackingIncident.id
        store.notes = "Live parent report"

        // Keep materials window open with sample A.
        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        matWin.window?.isReleasedWhenClosed = false
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        openedMaterialWindows.append(matWin)
        XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })
        matWin.setSourceTextForTesting("# Sample A")

        // Seed a material-reassembling failed save row with unverifiable baseline so first click sets drift + reviewed digest A.
        let rowID = UUID()
        store.failedReportSaves = [
            GeneralFeedbackDraftStore.FailedReportSave(
                id: rowID,
                originIncidentID: originID,
                originNotesRevision: store.notesEditRevision,
                originDiagnosticsRevision: store.diagnosticsEditRevision,
                originDiagnosticsContentRevision: store.diagnosticsContentRevision,
                originSaveRequestID: 0,
                snapshot: store.fullReport,
                defaultFilename: "report.md",
                isArchivedOldestDraft: false,
                needsMaterialReassembly: true,
                unverifiableMaterialBaseline: true,
                materialsDriftDetected: false,
                lastRetryErrorKey: nil,
                error: nil
            ),
        ]

        // Pass 1: triggers drift warning and caches reviewed digest for Sample A.
        var firstCopyOK: Bool?
        _ = store.copyFailedReportSnapshot(rowID, allowChangedMaterials: false, using: { _ in true }) { firstCopyOK = $0 }
        XCTAssertTrue(waitUntil { firstCopyOK != nil })
        XCTAssertEqual(firstCopyOK, false)
        XCTAssertEqual(store.failedReportSaves.first?.materialsDriftDetected, true)

        // Pass 2 (Copy Current Version): block forced disk scan AFTER Sample A was captured, then edit to Sample B!
        let scanEntered1 = DispatchSemaphore(value: 0)
        let releaseScan1 = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            scanEntered1.signal()
            _ = releaseScan1.wait(timeout: .now() + 5.0)
            return []
        }
        var copyWritten: String?
        var copyAttemptOK: Bool?
        _ = store.copyFailedReportSnapshot(rowID, allowChangedMaterials: true, using: { text in
            copyWritten = text
            return true
        }) { copyAttemptOK = $0 }
        XCTAssertEqual(scanEntered1.wait(timeout: .now() + 3.0), .success)
        matWin.setSourceTextForTesting("# Sample B edited during copy scan")
        releaseScan1.signal()
        XCTAssertTrue(waitUntil { copyAttemptOK != nil })
        XCTAssertEqual(copyAttemptOK, false, "H33-04: Copy Current Version must reject superseded sample A")
        XCTAssertNil(copyWritten, "Clipboard must NOT receive superseded sample A")
        XCTAssertEqual(
            store.failedReportSaves.first?.lastRetryErrorKey,
            "The draft changed while preparing the current version. Try again to copy the latest text."
        )

        // Pass 3 (Save Current Version): refresh reviewed digest to B, then edit B -> C during save scan!
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        var reviewB: Bool?
        _ = store.copyFailedReportSnapshot(rowID, allowChangedMaterials: true, using: { _ in true }) { reviewB = $0 }
        XCTAssertTrue(waitUntil { reviewB != nil })
        XCTAssertEqual(reviewB, false, "Must request fresh review after B replaced A")

        let scanEntered2 = DispatchSemaphore(value: 0)
        let releaseScan2 = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            scanEntered2.signal()
            _ = releaseScan2.wait(timeout: .now() + 5.0)
            return []
        }
        let saveDest = tmp.appendingPathComponent("should-not-write.md")
        var saveAttemptOK: Bool?
        store.retrySaveFailedReportSnapshot(rowID, to: saveDest, allowChangedMaterials: true) { saveAttemptOK = $0 }
        XCTAssertEqual(scanEntered2.wait(timeout: .now() + 3.0), .success)
        matWin.setSourceTextForTesting("# Sample C edited during save scan")
        releaseScan2.signal()
        XCTAssertTrue(waitUntil { saveAttemptOK != nil })
        XCTAssertEqual(saveAttemptOK, false, "H33-04: Save Current Version must reject superseded sample B")
        XCTAssertFalse(FileManager.default.fileExists(atPath: saveDest.path), "Superseded sample B must NOT be written to disk")
        XCTAssertEqual(
            store.failedReportSaves.first?.lastRetryErrorKey,
            "The draft changed while preparing the current version. Try again to save the latest text."
        )
    }

    // MARK: - H-05 (P1): Failed final commit write preserves single disk-only file & sole unreadable file

    @MainActor
    func testH33_05_singleFileDiskOnlyDiscardPreservesFileWhenFinalCommitWriteFails() throws {
        let tmp = try makeIsolatedTempDir("h05")
        let spillDir = tmp.appendingPathComponent("materials", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Case 1: Single readable disk-only file with no open or cached editor.
        let id1 = UUID()
        let file1 = try seedDiskSpillState(incidentID: id1, sampleText: "# Sole saved material file", in: spillDir)
        let originalBytes = try Data(contentsOf: file1)

        FeedbackMaterialWindow.discardTransactionWriterForTesting = { data, url, committed in
            if committed {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            try PrivateFileWriter.writeAtomic(data, to: url)
        }

        var discardOK: Bool?
        FeedbackMaterialWindow.discardArchivedMaterials(for: id1, isEvictedCleanup: false) { ok, _ in
            discardOK = ok
        }
        XCTAssertTrue(waitUntil { discardOK != nil })
        XCTAssertEqual(discardOK, false, "H33-05: Failed committed journal write must fail discard")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file1.path), "H33-05: Single disk-only file must be restored on commit failure")
        XCTAssertEqual(try Data(contentsOf: file1), originalBytes, "Restored file must match original bytes exactly")

        // Case 2: Multi-file discard with 1 readable file + 1 unreadable file when final commit fails.
        let id2 = UUID()
        let readableURL = try seedDiskSpillState(incidentID: id2, sampleText: "# Readable sibling", in: spillDir)
        let readableBytes = try Data(contentsOf: readableURL)
        let unreadableURL = spillDir.appendingPathComponent("\(id2.uuidString).new-draft.json")
        let unreadableBytes = Data("{\"opaque\":\"cannot-read\"}".utf8)
        try unreadableBytes.write(to: unreadableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableURL.path) }

        var discard2OK: Bool?
        FeedbackMaterialWindow.discardArchivedMaterials(for: id2, isEvictedCleanup: false) { ok, _ in
            discard2OK = ok
        }
        XCTAssertTrue(waitUntil { discard2OK != nil })
        XCTAssertEqual(discard2OK, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: readableURL.path))
        XCTAssertEqual(try Data(contentsOf: readableURL), readableBytes)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableURL.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadableURL.path), "Sole unreadable file must also be restored via rename")
        XCTAssertEqual(try Data(contentsOf: unreadableURL), unreadableBytes)
    }

    // MARK: - H-06 (P1): Failed-save writes verified intent marker before payload & preserves unowned well-formed payloads

    @MainActor
    func testH33_06_failedSaveWritesVerifiedMarkerBeforePayloadAndPreservesUnownedWellFormedPayload() throws {
        let tmp = try makeIsolatedTempDir("h06")
        let spillDir = tmp.appendingPathComponent("failed", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        // Part A: Verify marker write happens BEFORE payload write, and marker failure blocks payload publication.
        var eventOrder: [String] = []
        let orderLock = NSLock()
        GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = { data, url in
            orderLock.lock()
            eventOrder.append("marker")
            orderLock.unlock()
            try PrivateFileWriter.writeAtomic(data, to: url)
        }
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = { data, url in
            orderLock.lock()
            eventOrder.append("payload")
            orderLock.unlock()
            try PrivateFileWriter.writeAtomic(data, to: url)
        }

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Body to spill"
        let dest = tmp.appendingPathComponent("fail-a.md")
        var saveSettled = false
        store.saveReportAsync(to: dest, writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }) { _ in
            saveSettled = true
        }
        XCTAssertTrue(waitUntil { saveSettled && !store.hasPendingRecoveryPersistence })
        XCTAssertEqual(eventOrder, ["marker", "payload"], "H33-06: Intent marker must be persisted before publishing payload")

        // Marker failure must abort BEFORE writing payload!
        var payloadCalledOnMarkerFailure = false
        GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = { _, _ in
            payloadCalledOnMarkerFailure = true
        }
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store2.notes = "Second body"
        var save2Settled = false
        store2.saveReportAsync(to: dest, writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }) { _ in
            save2Settled = true
        }
        XCTAssertTrue(waitUntil { save2Settled })
        XCTAssertFalse(payloadCalledOnMarkerFailure, "H33-06: Failed intent marker must prevent unowned payload publication")
        XCTAssertTrue(store2.hasPendingRecoveryPersistence, "Failed spill persistence must keep quit warning active")

        // Part B: Startup preserves and promotes an unowned well-formed payload while sweeping malformed junk!
        GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = nil
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
        let freshDir = tmp.appendingPathComponent("startup-unowned", isDirectory: true)
        try FileManager.default.createDirectory(at: freshDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = freshDir

        let unownedID = UUID()
        let originID = UUID()
        let wellFormedURL = freshDir.appendingPathComponent("failed-save-\(unownedID.uuidString)-g1.md")
        let wellFormedText = "Incident: \(originID.uuidString)\nUser's complete saved report without marker\n"
        try writeUTF8(wellFormedText, to: wellFormedURL)

        let junkURL = freshDir.appendingPathComponent("failed-save-orphan-junk.md")
        try writeUTF8("ORPHAN_JUNK_BYTES", to: junkURL)

        let relaunched = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        relaunched.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })

        XCTAssertTrue(FileManager.default.fileExists(atPath: wellFormedURL.path), "H33-06: Well-formed unowned payload must NOT be deleted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: junkURL.path), "Malformed orphan must still be swept")
        let promoted = relaunched.failedReportSaves.first { $0.id == unownedID }
        XCTAssertNotNil(promoted, "H33-06: Well-formed unowned payload must be promoted into recovery UI")
        XCTAssertEqual(promoted?.originIncidentID, originID)
    }

    // MARK: - H-07 (P1): Archive export suppresses notes cleared or redacted in parent after closing materials window

    @MainActor
    func testH33_07_archiveExportSuppressesDeletedOrRedactedParentNotesFromClosedEditor() throws {
        for clearedMode in [true, false] {
            let tmp = try makeIsolatedTempDir("h07-\(clearedMode)")
            FeedbackMaterialWindow.spillDirectoryForTesting = tmp.appendingPathComponent("materials", isDirectory: true)
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = tmp.appendingPathComponent("failed", isDirectory: true)
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

            let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
            store.notes = "CONFIDENTIAL-PRIVATE-NOTE-TO-REMOVE"
            store.diagnostics = "Diag"

            // Open materials editor, enter a small sample, and close it so preserved primary state
            // holds the earlier private note at rev 1.
            let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
            matWin.window?.isReleasedWhenClosed = false
            openedMaterialWindows.append(matWin)
            XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })
            matWin.setSourceTextForTesting("# Repro sample body")
            matWin.close()

            // Now clear or redact the note in parent WITHOUT reopening materials!
            store.notes = clearedMode ? "" : "Redacted public summary"
            if clearedMode {
                // Keep unsaved content via materials (note is now empty).
                XCTAssertTrue(store.hasUnsavedEditableContent)
            }

            // Archive target draft + 9 fillers so target is oldest of 10.
            store.startNewReport(preserveCurrent: true)
            for i in 1...9 {
                store.notes = "Filler \(i)"
                store.startNewReport(preserveCurrent: true)
            }
            store.notes = "11th draft"

            let outURL = tmp.appendingPathComponent("export.md")
            store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
            store.saveArchivedDraftDestinationProviderForTesting = { _ in outURL }

            var done = false
            store.startNewReportWithEvictionCheck { _ in done = true }
            XCTAssertTrue(waitUntil { done })

            let exported = try String(contentsOf: outURL, encoding: .utf8)
            XCTAssertTrue(exported.contains("# Repro sample body"), "Export must still include the sample")
            XCTAssertFalse(
                exported.contains("CONFIDENTIAL-PRIVATE-NOTE-TO-REMOVE"),
                "H33-07 (cleared=\(clearedMode)): Superseded private note from closed editor must NEVER be reinserted"
            )
            if !clearedMode {
                XCTAssertTrue(exported.contains("Redacted public summary"))
            }
        }
    }

    // MARK: - H-08 (P2): Delayed symlink open cannot overtake a newer request for the same symlink

    @MainActor
    func testH33_08_delayedSymlinkOpenCannotOvertakeNewerRequestForSameSymlink() throws {
        let tmp = try makeIsolatedTempDir("h08")
        let fileA = tmp.appendingPathComponent("a.md")
        let fileB = tmp.appendingPathComponent("b.md")
        let linkURL = tmp.appendingPathComponent("current.md")
        try writeUTF8("# Doc A\n", to: fileA)
        try writeUTF8("# Doc B\n", to: fileB)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileA)

        let canonA = DocumentOpenSupport.canonicalPhysicalPath(for: fileA)
        let canonB = DocumentOpenSupport.canonicalPhysicalPath(for: fileB)

        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()
        let delegate = AppDelegate()

        var resolveCallbacks: [(URL, (Result<(url: URL, canonicalPath: String), Error>) -> Void)] = []
        var openedURLs: [URL] = []
        var supersededCount = 0

        let urlReqA = try XCTUnwrap(DocumentOpenRequest.searchURL(
            for: linkURL,
            placement: SearchWindowPlacement(frame: NSRect(x: 100, y: 100, width: 600, height: 400), displayID: 1)
        ))
        let reqA = try XCTUnwrap(DocumentOpenRequest(url: urlReqA))
        delegate.handleDocumentOpenRequest(
            reqA,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { url, cb in resolveCallbacks.append((url, cb)) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )

        // Retarget same symlink to B and send request 2 WITHOUT Find.
        try FileManager.default.removeItem(at: linkURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileB)
        var compsB = URLComponents()
        compsB.scheme = "markdownpreview"
        compsB.host = "open"
        compsB.queryItems = [URLQueryItem(name: "path", value: linkURL.path)]
        let reqB = try XCTUnwrap(DocumentOpenRequest(url: try XCTUnwrap(compsB.url)))
        delegate.handleDocumentOpenRequest(
            reqB,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { url, cb in resolveCallbacks.append((url, cb)) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        XCTAssertEqual(resolveCallbacks.count, 2)

        // B finishes resolving FIRST -> opens B cleanly!
        resolveCallbacks[1].1(.success((url: fileB, canonicalPath: canonB)))
        XCTAssertEqual(openedURLs, [fileB])

        // Delayed request 1 finishes resolving to A AFTER B -> MUST be rejected as superseded!
        resolveCallbacks[0].1(.success((url: fileA, canonicalPath: canonA)))
        XCTAssertEqual(openedURLs, [fileB], "H33-08: Delayed symlink open for A must NOT open A after B")
        XCTAssertEqual(supersededCount, 1)
        XCTAssertNil(searchStore.peek(for: fileA, canonicalPath: canonA), "Superseded Find intent for A must not be queued")
        XCTAssertNil(placementStore.peekID(for: fileA, canonicalPath: canonA), "Superseded placement for A must not be queued")
    }

    // MARK: - H-09 (P2): Retrying position jump after renderer loss preserves target across reload

    @MainActor
    func testH33_09_retryingPositionJumpAfterRendererLossPreservesTarget() throws {
        let tmp = try makeIsolatedTempDir("h09")
        let doc = tmp.appendingPathComponent("jump.md")
        try writeUTF8("# Top\n\nline 42\n", to: doc)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: doc)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.setCanonicalFilePathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.positionNavigationTimeoutForTesting = 0.06
        var renderCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderCount += 1
        }

        // Initial mount.
        coord.render(
            webView: webView, content: "# Top\n\nline 42\n", fileURL: doc,
            viewMode: .preview, appearanceMode: .system, baseFontSize: 16,
            enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true,
            codeHighlightTheme: "github", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { renderCount == 1 && coord.isDOMMountedForTesting })

        // Let line-42 jump time out so Try Again notice appears.
        var attemptedLines: [Int] = []
        var answerJump = false
        coord.positionNavigatorForTesting = { pos, cb in
            if case .line(let n) = pos { attemptedLines.append(n) }
            if answerJump { cb(.success(true)) }
        }
        coord.navigateToExplicitPosition(.line(42), in: webView, for: doc, canonicalPath: canon, pendingID: nil)
        XCTAssertTrue(waitUntil {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        })
        let jumpNotice = try XCTUnwrap(
            webView.subviews.compactMap { $0 as? IncidentNotice }.first { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        )

        // Simulate renderer process termination (unmounts DOM & shows renderer notice).
        coord.webViewWebContentProcessDidTerminate(webView)
        XCTAssertFalse(coord.isDOMMountedForTesting)

        // User dismisses renderer notice and clicks Try Again on the revealed jump notice!
        answerJump = true
        jumpNotice.performRecoveryForTesting()

        // Complete renderer reconstruction & DOM mount -> queued one-shot target MUST execute line 42!
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.render(
            webView: webView, content: "# Top\n\nline 42\n", fileURL: doc,
            viewMode: .preview, appearanceMode: .system, baseFontSize: 16,
            enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true,
            codeHighlightTheme: "github", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 0
        )
        XCTAssertTrue(
            waitUntil { attemptedLines == [42, 42] },
            "H33-09: Retrying timed-out jump after renderer loss must jump to line 42 after reload; got \(attemptedLines)"
        )
    }

    // MARK: - H-10 (P2): Successful Find handoff retires prior Find failure without stripping position-jump notice

    @MainActor
    func testH33_10_successfulFindHandoffRetiresPriorFindFailureWithoutStrippingPositionJumpNotice() throws {
        let tmp = try makeIsolatedTempDir("h10")
        let doc = tmp.appendingPathComponent("find.md")
        try writeUTF8("# Find Test\n\nline 88\n", to: doc)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: doc)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.setCanonicalFilePathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.positionNavigationTimeoutForTesting = 0.06
        coord.searchOverlayWaitTimeoutForTesting = 0.06
        coord.searchEvaluationTimeoutForTesting = 0.06
        var renderCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderCount += 1
        }
        coord.render(
            webView: webView, content: "# Find Test\n\nline 88\n", fileURL: doc,
            viewMode: .preview, appearanceMode: .system, baseFontSize: 16,
            enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true,
            codeHighlightTheme: "github", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { renderCount == 1 && coord.isDOMMountedForTesting })

        // 1. Create an independent position-jump failure notice.
        coord.positionNavigatorForTesting = { _, _ in } // times out
        coord.navigateToExplicitPosition(.line(88), in: webView, for: doc, canonicalPath: canon, pendingID: nil)
        XCTAssertTrue(waitUntil {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        })

        // 2. Create a Find failure notice via showSearchExplicitly failing.
        coord.showSearchExplicitly(
            in: webView,
            allowOverlayWait: false,
            evaluator: { _, cb in cb(false, nil) }
        )
        XCTAssertTrue(waitUntil {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey == "document-find" }
        })

        // 3. Deliver a fresh successful Find handoff via showSearchExplicitly -> retires ONLY `document-find`!
        coord.showSearchExplicitly(
            in: webView,
            allowOverlayWait: false,
            evaluator: { _, cb in cb(true, nil) }
        )
        XCTAssertTrue(waitUntil {
            !webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey == "document-find" }
        }, "H33-10: Successful Find must retire prior document-find failure notice")
        XCTAssertTrue(
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true },
            "H33-10: Independent position-jump notice must NOT be stripped by Find success"
        )
    }

    // MARK: - H-11 (P2): Unavailable file-monitor polls surface deduplicated reload failure and recover

    @MainActor
    func testH33_11_unavailableFileMonitorPollTriggersReconciliationAndRecovers() throws {
        let tmp = try makeIsolatedTempDir("h11")
        let subDir = tmp.appendingPathComponent("guarded", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let doc = subDir.appendingPathComponent("watch.md")
        try writeUTF8("# Initial content\n", to: doc)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: subDir.path) }

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.pollingIntervalForTesting = 0.08
        var renderCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderCount += 1
        }
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.startFileMonitoringForTesting()
        coord.render(
            webView: webView, content: "# Initial content\n", fileURL: doc,
            viewMode: .preview, appearanceMode: .system, baseFontSize: 16,
            enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true,
            codeHighlightTheme: "github", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { renderCount >= 1 })

        // Revoke directory search permission so `stat` returns unavailable (EACCES) without a vnode write event.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: subDir.path)
        XCTAssertTrue(
            waitUntil(timeout: 3.0) {
                webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.incidentForTesting.kind == .reload }
            },
            "H33-11: Unavailable file-monitor poll must surface actionable reload failure notice"
        )
        let reloadNotices = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.incidentForTesting.kind == .reload }
        XCTAssertEqual(reloadNotices.count, 1, "Repeated unavailable polls must deduplicate to a single reload notice")

        // Restore directory search permission -> reconciliation succeeds and clears the reload notice!
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: subDir.path)
        XCTAssertTrue(
            waitUntil(timeout: 3.0) {
                !webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.incidentForTesting.kind == .reload }
            },
            "H33-11: Restoring directory access must reconcile cleanly and retire the reload failure notice"
        )
    }

    // MARK: - H-12 (P2): Bounded HTML assembly rejects when saturated and releases cancelled payloads immediately

    @MainActor
    func testH33_12_boundedHTMLAssemblyRejectsWhenSaturatedAndReleasesCancelledPayloads() {
        let coordinator = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.shared
        coordinator.resetLimitsForTesting(maxGlobalPending: 2)
        defer { coordinator.resetLimitsForTesting(maxGlobalPending: 2) }

        let emptySnapshot = LocalSchemeHandler.AuthorizedResourcesSnapshot(
            generation: 1,
            resources: [:],
            prefixAliases: [],
            limits: MarkdownImageDataCollector.Limits(maxImageCount: 10, maxImageBytes: 1024 * 1024, maxTotalBytes: 4 * 1024 * 1024)
        )
        let pkg = HTMLExportPackage(html: "<html>big-payload</html>", slots: [])
        let o1 = NSObject()
        let o2 = NSObject()
        let o3 = NSObject()
        let o4 = NSObject()
        let o5 = NSObject()
        let w1 = ObjectIdentifier(o1)
        let w2 = ObjectIdentifier(o2)
        let w3 = ObjectIdentifier(o3)
        let w4 = ObjectIdentifier(o4)
        let w5 = ObjectIdentifier(o5)
        defer { _ = (o1, o2, o3, o4, o5) }

        let worker1Started = DispatchSemaphore(value: 0)
        let worker2Started = DispatchSemaphore(value: 0)
        let releaseWorkers = DispatchSemaphore(value: 0)
        defer {
            releaseWorkers.signal()
            releaseWorkers.signal()
            _ = waitUntil(timeout: 2.0) {
                coordinator.activeWorkerCountForTesting == 0 && coordinator.pendingRequestCountForTesting == 0
            }
        }

        // Fill both active workers with blocked reads.
        let tok1 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box1 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w1, token: tok1, box: box1, work: {
            worker1Started.signal()
            _ = releaseWorkers.wait(timeout: .now() + 5.0)
        }, onCancelledOrBusy: { _ in })

        let tok2 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box2 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w2, token: tok2, box: box2, work: {
            worker2Started.signal()
            _ = releaseWorkers.wait(timeout: .now() + 5.0)
        }, onCancelledOrBusy: { _ in })

        XCTAssertEqual(worker1Started.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(worker2Started.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(coordinator.activeWorkerCountForTesting, 2)

        // Queue pending request for w3, then cancel its token -> PayloadBox MUST release immediately!
        let tok3 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box3 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        var w3Cancelled = false
        coordinator.enqueueOrRun(windowKey: w3, token: tok3, box: box3, work: {}, onCancelledOrBusy: { _ in w3Cancelled = true })
        XCTAssertEqual(coordinator.pendingRequestCountForTesting, 1)
        XCTAssertTrue(box3.hasPayloadForTesting)

        tok3.cancel()
        XCTAssertFalse(box3.hasPayloadForTesting, "H33-12: Cancelling a queued attempt must immediately release its HTML/resource payload")
        XCTAssertTrue(w3Cancelled)
        XCTAssertEqual(coordinator.pendingRequestCountForTesting, 0)

        // Fill the 2 global pending slots (w3 + w4), then verify w5 is refused BEFORE capturing another package!
        let tok3b = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box3b = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w3, token: tok3b, box: box3b, work: {}, onCancelledOrBusy: { _ in })

        let tok4 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box4 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w4, token: tok4, box: box4, work: {}, onCancelledOrBusy: { _ in })

        XCTAssertFalse(coordinator.canAdmitCapture(for: w5), "H33-12: New window must be rejected before capture when saturated")
        XCTAssertTrue(coordinator.canAdmitCapture(for: w3), "Existing window may still replace its own single pending slot")

        // Replacing w3's pending slot releases box3b immediately!
        let tok3c = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box3c = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w3, token: tok3c, box: box3c, work: {}, onCancelledOrBusy: { _ in })
        XCTAssertFalse(box3b.hasPayloadForTesting, "Replacing a window's pending request must immediately drop the superseded payload")
        XCTAssertEqual(coordinator.pendingRequestCountForTesting, 2)

        // Enqueueing for saturated w5 immediately rejects with busy=true and drops payload!
        let tok5 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box5 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        var w5Busy = false
        coordinator.enqueueOrRun(windowKey: w5, token: tok5, box: box5, work: {}, onCancelledOrBusy: { busy in w5Busy = busy })
        XCTAssertTrue(w5Busy)
        XCTAssertFalse(box5.hasPayloadForTesting)

        tok3c.cancel()
        tok4.cancel()
    }

    // MARK: - H-13 (P2): CLI PDF success format is precomputed in memory with a literal fallback

    func testH33_13_cliPDFSuccessFormatPrecomputedWithLiteralFallback() {
        let enStrings = CLIErrorGuidance.precomputeTimeoutStrings(languagePreference: "en")
        XCTAssertTrue(enStrings.pdfExportedSuccessFormat.contains("%@"))
        XCTAssertEqual(String(format: enStrings.pdfExportedSuccessFormat, "/tmp/out.pdf"), "✅ PDF exported to: /tmp/out.pdf")

        let zhStrings = CLIErrorGuidance.precomputeTimeoutStrings(languagePreference: "zh-Hans")
        XCTAssertTrue(zhStrings.pdfExportedSuccessFormat.contains("%@"))
        XCTAssertTrue(String(format: zhStrings.pdfExportedSuccessFormat, "/tmp/out.pdf").contains("/tmp/out.pdf"))

        XCTAssertEqual(CLIErrorGuidance.pdfExportedSuccessFallbackFormat, "✅ PDF exported to: %@")
    }

    // MARK: - H-14 (P2): Malformed long options never echo inline operands to stderr

    func testH33_14_malformedLongOptionsNeverEchoInlineOperandsToStderr() {
        let cases: [([String], String)] = [
            (["FluxMarkdown", "--export-pdf=/Users/alice/secret-report.md"], "Usage: FluxMarkdown --export-pdf [--] <input.md> [output.pdf]"),
            (["FluxMarkdown", "--editor-state={\"secret\":\"token\"}"], "Option --editor-state requires a mode flag"),
            (["FluxMarkdown", "--register-only=/Users/alice/private.md"], "Unexpected arguments for --register-only"),
            (["FluxMarkdown", "--unknown-flag=/Users/alice/private-key.md"], "Unknown option: --unknown-flag"),
            (["FluxMarkdown", "--bad$flag=/Users/alice/secret.md"], "Unknown option: --<invalid>"),
        ]
        for (argv, expectedRaw) in cases {
            guard case .invalid(let message, _) = CLIArgumentRouter.parse(argv) else {
                XCTFail("Expected .invalid for \(argv)")
                continue
            }
            XCTAssertEqual(message, expectedRaw)
            XCTAssertFalse(message.contains("alice"), "Raw path must never appear in CLI error: \(message)")
            XCTAssertFalse(message.contains("secret"), "Inline operand must never appear in CLI error: \(message)")
            let localized = CLIErrorGuidance.localizeInvalidInvocationMessage(message, languagePreference: "en")
            XCTAssertFalse(localized.contains("alice"), "Localized stderr must never echo path: \(localized)")
            XCTAssertFalse(localized.contains("secret"), "Localized stderr must never echo operand: \(localized)")
        }
    }

    // MARK: - H-15 (P2): Failed materials scan preserves known rows and surfaces contextual notice + rescan

    @MainActor
    func testH33_15_failedMaterialsScanPreservesKnownRowsAndSurfacesContextualNotice() throws {
        let tmp = try makeIsolatedTempDir("h15")
        let materialSpillDir = tmp.appendingPathComponent("materials", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = materialSpillDir

        let idA = UUID()
        _ = try seedDiskSpillState(incidentID: idA, sampleText: "# Existing earlier draft A", in: materialSpillDir)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scan1Done = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scan1Done = true }
        XCTAssertTrue(waitUntil { scan1Done })
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [idA])
        XCTAssertNil(store.recoveredDraftsScanFailure)

        // Inject transient directory enumeration failure -> MUST keep draft A and expose contextual failure!
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        var scan2Done = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scan2Done = true }
        XCTAssertTrue(waitUntil { scan2Done })
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [idA], "H33-15: Failed scan must preserve previously visible rows")
        XCTAssertNotNil(store.recoveredDraftsScanFailure, "H33-15: Failed scan must surface contextual recovery notice")
        XCTAssertEqual(store.recoveredDraftsScanFailure?.failureDraft.incident.stage, "material-spill-scan")

        // Also verify hidden uncommitted discard staging files trigger `.partialOrFailed` and clear once rescanned with reconciliation!
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        let idB = UUID()
        let stageName = ".flux-discard-stage-\(UUID().uuidString).tmp"
        let stageURL = materialSpillDir.appendingPathComponent(stageName)
        let txName = ".flux-discard-tx-\(UUID().uuidString).json"
        let txURL = materialSpillDir.appendingPathComponent(txName)
        let stagedPayload = try Data(contentsOf: materialSpillDir.appendingPathComponent("\(idA.uuidString).json"))
        try stagedPayload.write(to: stageURL)
        let txJSON: [String: Any] = [
            "version": 1,
            "transactionID": UUID().uuidString,
            "incidentID": idB.uuidString,
            "ownerPID": 999_999,
            "committed": false,
            "entries": [
                [
                    "originalFilename": "\(idB.uuidString).json",
                    "stagedFilename": stageName,
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: txJSON).write(to: txURL)

        var scan3Done = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch(reconcileDiscardTransactions: false) { scan3Done = true }
        XCTAssertTrue(waitUntil { scan3Done })
        XCTAssertNotNil(store.recoveredDraftsScanFailure, "Hidden discard staging files must mark scan partial/incomplete")

        var rescanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch(reconcileDiscardTransactions: true) { rescanDone = true }
        XCTAssertTrue(waitUntil { rescanDone })
        XCTAssertNil(store.recoveredDraftsScanFailure, "Rescan with discard reconciliation must clear failure once healthy")
        XCTAssertEqual(Set(store.recoveredUnsentDrafts.map(\.incidentID)), Set([idA, idB]))
    }

    // MARK: - H-16 (P2): Stalled recovered-draft discard unwinds on deadline and captures row-scoped ErrorIncident

    @MainActor
    func testH33_16_stalledRecoveredDraftDiscardUnwindsOnDeadlineAndCapturesRowFailure() throws {
        let tmp = try makeIsolatedTempDir("h16")
        let materialSpillDir = tmp.appendingPathComponent("materials", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = materialSpillDir
        GeneralFeedbackDraftStore.discardOperationTimeoutForTesting = 0.08

        let idA = UUID()
        _ = try seedDiskSpillState(incidentID: idA, sampleText: "# Stalled discard test", in: materialSpillDir)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone })
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [idA])

        let enteredDiscard = DispatchSemaphore(value: 0)
        let releaseDiscard = DispatchSemaphore(value: 0)
        defer { releaseDiscard.signal() }
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = { _ in
            enteredDiscard.signal()
            _ = releaseDiscard.wait(timeout: .now() + 5.0)
        }

        var discardOutcome: Bool?
        store.discardRecoveredUnsentDraft(idA) { discardOutcome = $0 }
        XCTAssertEqual(enteredDiscard.wait(timeout: .now() + 2.0), .success)

        // Wait for deadline unwind -> controls MUST re-enable, row MUST survive, and row-scoped ErrorIncident must exist!
        XCTAssertTrue(waitUntil(timeout: 2.0) { discardOutcome != nil })
        XCTAssertEqual(discardOutcome, false)
        XCTAssertFalse(store.discardingRecoveredDraftIDs.contains(idA), "H33-16: Row controls must re-enable after deadline")
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [idA], "H33-16: Row must be preserved on timeout")
        let rowFailure = try XCTUnwrap(store.recoveredDraftDiscardFailures[idA], "H33-16: Row must capture ErrorIncident on timeout")
        XCTAssertEqual(rowFailure.failureDraft.incident.stage, "material-discard")

        // Release blocked worker; late callback must be ignored and must NOT clear row failure!
        releaseDiscard.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertNotNil(store.recoveredDraftDiscardFailures[idA], "Late callback after unwind must not wipe row failure")
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [idA], "Late callback after unwind must not remove preserved row")
    }

    // MARK: - H-17 (P2): Two failed saves of identical text update destination & error while preserving diagnostics choice

    @MainActor
    func testH33_17_duplicateFailedSavesUpdateDestinationAndFailureIncidentWhilePreservingConsent() throws {
        let tmp = try makeIsolatedTempDir("h17")
        let spillDir = tmp.appendingPathComponent("failed", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Identical report body"

        let firstURL = tmp.appendingPathComponent("first-attempt.md")
        let secondURL = tmp.appendingPathComponent("second-attempt.md")

        var firstDone = false
        store.saveReportAsync(to: firstURL, writer: { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }) { _ in firstDone = true }
        XCTAssertTrue(waitUntil { firstDone && !store.hasPendingRecoveryPersistence })
        XCTAssertEqual(store.failedReportSaves.count, 1)
        let rowID = try XCTUnwrap(store.failedReportSaves.first?.id)
        XCTAssertEqual(store.failedReportSaves.first?.defaultFilename, "first-attempt.md")

        // User opts out of diagnostics on the recovery row.
        var toggleDone = false
        store.setFailedReportSaveIncludeDiagnostics(rowID, false) { toggleDone = true }
        XCTAssertTrue(waitUntil { toggleDone && !store.hasPendingRecoveryPersistence })

        // Second failed save of identical report text to a different filename with EACCES!
        var secondDone = false
        store.saveReportAsync(to: secondURL, writer: { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }) { _ in secondDone = true }
        XCTAssertTrue(waitUntil { secondDone && !store.hasPendingRecoveryPersistence })

        XCTAssertEqual(store.failedReportSaves.count, 1, "Identical body should stay deduplicated to 1 row")
        let updated = try XCTUnwrap(store.failedReportSaves.first)
        XCTAssertEqual(updated.id, rowID)
        XCTAssertEqual(updated.defaultFilename, "second-attempt.md", "H33-17: Duplicate row must update to latest destination filename")
        XCTAssertTrue(
            updated.failureDraft.incident.codes.contains(where: { $0.code == Int(EACCES) }),
            "H33-17: Duplicate row must update failure context to EACCES; got \(updated.failureDraft.incident.codes)"
        )
        XCTAssertFalse(updated.includeFailureDiagnostics, "H33-17: User diagnostics opt-out must be preserved")
        XCTAssertFalse(updated.failureDraft.includeDiagnostics)

        // Verify relaunch from disk reflects updated filename, EACCES incident, and preserved consent!
        let relaunched = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        relaunched.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })
        let restored = try XCTUnwrap(relaunched.failedReportSaves.first { $0.id == rowID })
        XCTAssertEqual(restored.defaultFilename, "second-attempt.md")
        XCTAssertTrue(restored.failureDraft.incident.codes.contains(where: { $0.code == Int(EACCES) }))
        XCTAssertFalse(restored.includeFailureDiagnostics)
    }

    // MARK: - H-18 (P2): Startup promotion enforces maxFailedSaveIndexBytes and preserves prior index & markers

    @MainActor
    func testH33_18_startupPromotionRespectsMaxIndexBytesAndPreservesPriorIndexAndMarkers() throws {
        let tmp = try makeIsolatedTempDir("h18")
        let spillDir = tmp.appendingPathComponent("failed", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        // Write 1 existing valid indexed entry.
        let id1 = UUID()
        let origin1 = UUID()
        let snap1 = "Incident: \(origin1.uuidString)\nFirst saved report\n"
        let snap1Data = Data(snap1.utf8)
        let snap1URL = spillDir.appendingPathComponent("failed-save-\(id1.uuidString)-g1.md")
        try snap1Data.write(to: snap1URL)
        let entry1JSON: [String: Any] = [
            "id": id1.uuidString,
            "originIncidentID": origin1.uuidString,
            "originNotesRevision": 1,
            "originDiagnosticsRevision": 1,
            "originDiagnosticsContentRevision": 1,
            "originSaveRequestID": 1,
            "snapshotDigestSHA256": FeedbackAttachmentClient.digest(snap1Data),
            "snapshotByteSize": snap1Data.count,
            "spilledFilename": snap1URL.lastPathComponent,
            "storageGeneration": 1,
            "metadataRevision": 0,
            "defaultFilename": "one.md",
            "isArchivedOldestDraft": false,
            "needsMaterialReassembly": false,
            "unverifiableMaterialBaseline": false,
            "materialsDriftDetected": false,
            "includeFailureDiagnostics": true,
            "isOverflow": false,
        ]
        let existingIndexData = try JSONSerialization.data(withJSONObject: ["version": 1, "entries": [entry1JSON]])
        let indexURL = spillDir.appendingPathComponent("failed-saves-index.json")
        try existingIndexData.write(to: indexURL)

        // Write a dead-owner pending marker for entry 2 with large inline `parentNotesAtFailure`.
        let id2 = UUID()
        let origin2 = UUID()
        let snap2 = "Incident: \(origin2.uuidString)\nSecond saved report\n"
        let snap2Data = Data(snap2.utf8)
        let snap2URL = spillDir.appendingPathComponent("failed-save-\(id2.uuidString)-g1.md")
        try snap2Data.write(to: snap2URL)
        let bigNotes = String(repeating: "N", count: 800)
        let entry2JSON: [String: Any] = [
            "id": id2.uuidString,
            "originIncidentID": origin2.uuidString,
            "originNotesRevision": 1,
            "originDiagnosticsRevision": 1,
            "originDiagnosticsContentRevision": 1,
            "originSaveRequestID": 2,
            "snapshotDigestSHA256": FeedbackAttachmentClient.digest(snap2Data),
            "snapshotByteSize": snap2Data.count,
            "spilledFilename": snap2URL.lastPathComponent,
            "storageGeneration": 1,
            "metadataRevision": 0,
            "defaultFilename": "two.md",
            "isArchivedOldestDraft": false,
            "needsMaterialReassembly": false,
            "unverifiableMaterialBaseline": false,
            "parentNotesAtFailure": bigNotes,
            "materialsDriftDetected": false,
            "includeFailureDiagnostics": true,
            "isOverflow": false,
        ]
        let markerJSON: [String: Any] = [
            "version": 1,
            "id": id2.uuidString,
            "spilledFilename": snap2URL.lastPathComponent,
            "storageGeneration": 1,
            "snapshotByteSize": snap2Data.count,
            "snapshotDigestSHA256": FeedbackAttachmentClient.digest(snap2Data),
            "ownerPID": 999_999,
            "record": entry2JSON,
        ]
        let markerURL = spillDir.appendingPathComponent("failed-save-pending-\(id2.uuidString)-g1.json")
        try JSONSerialization.data(withJSONObject: markerJSON).write(to: markerURL)

        // Cap index strictly above entry 1 alone, but TOO SMALL for even compacted entry 1 + entry 2!
        let tightLimit = existingIndexData.count + 50
        GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = tightLimit

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var recon1Done = false
        store.reconcilePersistedFailedSavesOnLaunch { recon1Done = true }
        XCTAssertTrue(waitUntil { recon1Done })

        XCTAssertTrue(store.hasIncompleteFailedSaveInventory, "H33-18: Oversized startup promotion must expose incomplete inventory")
        XCTAssertEqual(try Data(contentsOf: indexURL), existingIndexData, "H33-18: Prior readable index must stay untouched on disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path), "H33-18: Pending marker must be preserved when index cannot fit")

        // Now raise limit enough for stripped entry 1 + entry 2 (still smaller than unstripped with 800B notes!) ->
        // startup compacts notes, writes a bounded index <= limit, and retires the marker cleanly!
        let strippedLimit = existingIndexData.count * 2 + 250
        GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = strippedLimit
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var recon2Done = false
        store2.reconcilePersistedFailedSavesOnLaunch { recon2Done = true }
        XCTAssertTrue(waitUntil { recon2Done })

        XCTAssertFalse(store2.hasIncompleteFailedSaveInventory)
        let writtenIndex = try Data(contentsOf: indexURL)
        XCTAssertLessThanOrEqual(writtenIndex.count, strippedLimit, "Compacted startup index must stay within maxFailedSaveIndexBytes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path), "Marker must retire after bounded index commit")
        XCTAssertEqual(Set(store2.failedReportSaves.map(\.id)), Set([id1, id2]))
    }

    // MARK: - H-19 (P2) & H-20 (P2): First saved alternate announces once; switching drafts clears prior ZIP banner

    @MainActor
    func testH33_19_and_H33_20_alternateAnnouncementFiresOnceAndSwitchingClearsPriorZIPBanner() throws {
        let tmp = try makeIsolatedTempDir("h19-h20")
        FeedbackMaterialWindow.spillDirectoryForTesting = tmp.appendingPathComponent("materials", isDirectory: true)

        let doc1 = tmp.appendingPathComponent("d1.md")
        let doc2 = tmp.appendingPathComponent("d2.md")
        let doc3 = tmp.appendingPathComponent("d3.md")
        try writeUTF8("# Alpha\n", to: doc1)
        try writeUTF8("# Beta\n", to: doc2)
        try writeUTF8("# Gamma\n", to: doc3)

        var announcements: [String] = []
        FeedbackMaterialWindow.accessibilityNotificationObserverForTesting = { _, notification, userInfo in
            if notification == .announcementRequested,
               let text = userInfo?[.announcement] as? String {
                announcements.append(text)
            }
        }

        let incident = ErrorFeedback.capture(.general, stage: "r33-h19-h20")
        let draft = IncidentDraft(incident)
        let matWin = FeedbackMaterialWindow(draft)
        matWin.window?.isReleasedWhenClosed = false
        openedMaterialWindows.append(matWin)
        XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })
        XCTAssertFalse(matWin.isSwitchAlternateSnapshotVisibleForTesting)

        // Choose 3 distinct documents -> third selection creates the first saved alternate!
        matWin.beginChooseDocumentForTesting(doc1)
        XCTAssertTrue(waitUntil { !matWin.isChoosingDocumentForTesting && matWin.documentTextForTesting == "# Alpha\n" })
        matWin.beginChooseDocumentForTesting(doc2)
        XCTAssertTrue(waitUntil { !matWin.isChoosingDocumentForTesting && matWin.documentTextForTesting == "# Beta\n" })
        XCTAssertTrue(announcements.isEmpty)

        matWin.beginChooseDocumentForTesting(doc3)
        XCTAssertTrue(waitUntil { !matWin.isChoosingDocumentForTesting && matWin.hasAlternateSnapshotForTesting })
        XCTAssertTrue(matWin.isSwitchAlternateSnapshotVisibleForTesting)
        XCTAssertEqual(
            announcements.filter { $0 == ErrorFeedback.text("Switch Saved Draft") }.count,
            1,
            "H33-20: First saved alternate must trigger accessibility announcement exactly once; got \(announcements)"
        )

        // Save a ZIP for active document (doc3) so Show ZIP is enabled and success banner is shown.
        let zipURL = tmp.appendingPathComponent("doc3.zip")
        let pkg = try FeedbackReproduction.prepare(
            source: "# Gamma\n",
            mode: "document",
            diagnostics: "",
            incident: incident.id,
            originalURL: doc3,
            resources: [],
            provenance: "document"
        )
        let ticket = DestinationPublicationQueue.shared.reserveTicket(for: zipURL)
        matWin.writePackageAsync(
            to: zipURL,
            package: pkg,
            expectedSelectionRevision: matWin.resourceSelectionRevisionForTesting,
            ticket: ticket
        )
        XCTAssertTrue(waitUntil { matWin.isShowZIPEnabledForTesting && matWin.packageURLForTesting == zipURL })
        let preSwitchStatus = matWin.statusTextForTesting
        XCTAssertFalse(preSwitchStatus.isEmpty)

        // Switch saved draft -> MUST clear prior ZIP URL, disable Show ZIP, AND replace prior ZIP attachment banner!
        matWin.switchToAlternateSnapshotForTesting()
        XCTAssertNil(matWin.packageURLForTesting)
        XCTAssertFalse(matWin.isShowZIPEnabledForTesting)
        XCTAssertNotEqual(matWin.statusTextForTesting, preSwitchStatus, "H33-19: Prior ZIP attachment banner must be replaced on switch")
        XCTAssertEqual(
            matWin.statusTextForTesting,
            ErrorFeedback.text("Selection changed. Save a new ZIP before attaching it on GitHub.")
        )
        // Switching between existing alternates must NOT spam duplicate "Switch Saved Draft" visibility announcements.
        XCTAssertEqual(announcements.filter { $0 == ErrorFeedback.text("Switch Saved Draft") }.count, 1)
    }

    // MARK: - H-21 (P3): Successful copy retry clears prior clipboard error while preserving unrelated warnings

    @MainActor
    func testH33_21_successfulCopyRetryClearsPriorClipboardErrorOnly() throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let rowID = UUID()
        store.failedReportSaves = [
            GeneralFeedbackDraftStore.FailedReportSave(
                id: rowID,
                originIncidentID: store.trackingIncident.id,
                originNotesRevision: 0,
                originDiagnosticsRevision: 0,
                originDiagnosticsContentRevision: 0,
                originSaveRequestID: 0,
                snapshot: "Incident: \(store.trackingIncident.id.uuidString)\nBody\n",
                defaultFilename: "r.md",
                isArchivedOldestDraft: false,
                needsMaterialReassembly: false,
                lastRetryErrorKey: nil,
                error: nil
            ),
        ]

        // Fail first copy -> sets clipboard error.
        XCTAssertFalse(store.copyFailedReportSnapshot(rowID, using: { _ in false }))
        XCTAssertEqual(store.failedReportSaves.first?.lastRetryErrorKey, "Could not copy the report. Select the text or save it instead.")

        // Succeed second copy -> clears clipboard error!
        XCTAssertTrue(store.copyFailedReportSnapshot(rowID, using: { _ in true }))
        XCTAssertNil(store.failedReportSaves.first?.lastRetryErrorKey, "H33-21: Successful copy retry must clear prior clipboard error")

        // Unrelated save warning must NOT be cleared by a successful copy!
        store.failedReportSaves[0].lastRetryErrorKey = "Could not save the report. You can copy it instead."
        XCTAssertTrue(store.copyFailedReportSnapshot(rowID, using: { _ in true }))
        XCTAssertEqual(
            store.failedReportSaves.first?.lastRetryErrorKey,
            "Could not save the report. You can copy it instead.",
            "H33-21: Independent save warning must be preserved"
        )
    }

    // MARK: - H-22 (P3): Dock badge updates immediately after opening last reply even if persistence fails

    @MainActor
    func testH33_22_dockBadgeUpdatesImmediatelyOnOpenEvenWhenHistoryPersistenceFails() throws {
        let tmp = try makeIsolatedTempDir("h22")
        let readOnlyDir = tmp.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
        let storeURL = readOnlyDir.appendingPathComponent("follow-up.json")

        let defaults = makeIsolatedFollowUpDefaults("h22")
        defaults.set(false, forKey: "feedback.followReplies")
        defaults.set(false, forKey: "feedbackFollowReplies")
        let incidentID = UUID()
        let issue = FeedbackIssue(
            number: 404,
            title: "Test issue",
            body: "Incident: \(incidentID.uuidString)",
            author: "tester",
            createdAt: Date()
        )
        let reply = FeedbackReply(
            id: 404,
            author: "maintainer",
            body: "Fixed!",
            createdAt: Date()
        )
        var initial = FeedbackFollowUpState()
        initial.register(incident: incidentID, date: Date())
        try initial.associate(incident: incidentID, candidates: [issue], manual: true)
        initial.merge(number: issue.number, replies: [reply])
        try initial.save(to: storeURL)

        // Make parent directory read-only so background persistence fails on open.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round33HostMockProtocol.self]
        Round33HostMockProtocol.setHandler { req in
            XCTFail("H33-22 must remain offline and never issue a transport request: \(req.url?.absoluteString ?? "nil")")
            return (500, [:], Data())
        }
        let session = URLSession(configuration: cfg)

        let controller = FeedbackFollowUpController(
            file: storeURL,
            session: session,
            openURL: { _ in true },
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )
        controller.start()
        XCTAssertTrue(waitUntil { controller.unreadCount == 1 })

        var badgeUpdates: [String?] = []
        controller.onDockBadgeUpdatedForTesting = { badgeUpdates.append($0) }
        var persistFinished = false
        var persistSucceeded: Bool?
        controller.onPersistWriteCompletedForTesting = { ok in
            persistSucceeded = ok
            persistFinished = true
        }

        let item = try XCTUnwrap(controller.state.unread.first)
        XCTAssertTrue(controller.open(item))
        XCTAssertEqual(controller.unreadCount, 0)
        XCTAssertFalse(badgeUpdates.isEmpty, "H33-22: Dock badge update must fire immediately on open")
        let lastBadgeBeforePersist: String? = badgeUpdates.last ?? nil
        XCTAssertNil(lastBadgeBeforePersist, "H33-22: Dock badge must clear immediately on open before persistence")

        XCTAssertTrue(waitUntil { persistFinished })
        XCTAssertEqual(persistSucceeded, false, "History write was expected to fail in read-only directory")
        XCTAssertEqual(controller.unreadCount, 0)
        let lastBadgeAfterPersist: String? = badgeUpdates.last ?? nil
        XCTAssertNil(lastBadgeAfterPersist, "H33-22: Dock badge must remain cleared even after persistence failure")
    }

    // MARK: - H-23 (P3): Exclusion overflow shows manual-link state and avoids misleading Replies checked status

    @MainActor
    func testH33_23_exclusionOverflowSurfacesManualLinkRequiredAndAvoidsMisleadingCheckedStatus() throws {
        let tmp = try makeIsolatedTempDir("h23")
        let storeURL = tmp.appendingPathComponent("follow-up-overflow.json")
        let defaults = makeIsolatedFollowUpDefaults("h23")
        defaults.set(true, forKey: "feedbackFollowReplies")

        let incidentID = UUID()
        var state = FeedbackFollowUpState()
        state.register(incident: incidentID, date: Date())
        for num in 1...65 {
            let issue = FeedbackIssue(
                number: num,
                title: "Issue \(num)",
                body: "",
                author: "u",
                createdAt: Date()
            )
            try state.associate(incident: incidentID, candidates: [issue], manual: true)
            XCTAssertTrue(state.unlinkIssue(incident: incidentID, expectedIssueNumber: num))
        }
        let report = try XCTUnwrap(state.reports.first { $0.incident == incidentID })
        XCTAssertTrue(report.isAutomaticDiscoveryDisabledByExclusionOverflow)
        try state.save(to: storeURL)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round33HostMockProtocol.self]
        Round33HostMockProtocol.setHandler { _ in
            (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }
        let session = URLSession(configuration: cfg)

        let controller = FeedbackFollowUpController(
            file: storeURL,
            session: session,
            openURL: { _ in true },
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )
        controller.start()
        XCTAssertTrue(waitUntil { controller.state.reports.count == 1 })

        controller.refresh(force: true)
        XCTAssertTrue(waitUntil { !controller.isRefreshingForTesting && !controller.status.isEmpty })
        XCTAssertNotEqual(
            controller.status,
            ErrorFeedback.text("Replies checked. Unread reminders stay until you click them."),
            "H33-23: Must NOT show generic Replies checked when only exclusion-overflow reports exist"
        )
        XCTAssertEqual(
            controller.status,
            ErrorFeedback.text("Automatic matching is disabled for reports with many unlinked Issues; paste the Issue link below.")
        )
    }
}
