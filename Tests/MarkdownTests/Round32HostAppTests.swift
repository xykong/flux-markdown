import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round32HostMockProtocol: URLProtocol {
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

private final class Round32WebNavigationDelegate: NSObject, WKNavigationDelegate {
    var onFinish: (() -> Void)?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onFinish?()
    }
}

/// Isolated regression tests for Round 32 Wave R32-3 (Host App & CLI: H-01..H-10).
final class Round32HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r32-host")
        Round32HostMockProtocol.setHandler(nil)
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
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
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
        Round32HostMockProtocol.setHandler(nil)
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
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

    private func makeIsolatedAttachmentClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round32HostMockProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func makeIsolatedTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r32-host-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func writeUTF8(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func readAllFromPipe(_ readFD: Int32) -> Data {
        var result = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(readFD, &buf, buf.count)
            if n > 0 {
                result.append(buf, count: n)
            } else {
                break
            }
        }
        return result
    }

    // MARK: - H-01 (P0): Failed document change must preserve prior review record & resource digests

    func testH32_01_failedDocumentChangePreservesReviewDigestsAndBlocksModifiedResourceUpload() throws {
        let tmp = try makeIsolatedTempDir("h01")
        let jobDir = tmp.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobDir

        let docURL = tmp.appendingPathComponent("report.md")
        let chartURL = tmp.appendingPathComponent("chart.png")
        let hugeURL = tmp.appendingPathComponent("huge.md")
        try writeUTF8("# Report\n\n![Chart](chart.png)\n", to: docURL)
        try Data("PNG-ORIGINAL-V1".utf8).write(to: chartURL)
        try writeUTF8("# Placeholder\n", to: hugeURL)

        for sharePublic in [false, true] {
            var uploadRequestCount = 0
            Round32HostMockProtocol.setHandler { _ in
                uploadRequestCount += 1
                return (200, [:], Data())
            }

            let incident = ErrorFeedback.capture(.renderer, stage: "r32-h01-\(sharePublic)")
            let draft = IncidentDraft(incident)
            draft.materialContext = .selectedAtReportTime(
                document: "# Report\n\n![Chart](chart.png)\n",
                url: docURL
            )
            draft.attachmentResources = [chartURL]
            draft.includeDocument = true
            draft.shareAttachment = sharePublic

            let client = makeIsolatedAttachmentClient()
            let win = IncidentReportWindow(draft: draft)
            win.openFeedback = { _ in }
            win.attachmentClient = { client }
            win.window?.isReleasedWhenClosed = false
            openedWindows.append(win)
            win.metadataInspectorForTesting = { _ in .absent }
            win.documentReaderForTesting = { chosen in
                if chosen == hugeURL {
                    throw CocoaError(.fileReadTooLarge)
                }
                return try FeedbackReproduction.document(chosen)
            }

            // Wait for initial reviewed ZIP preparation with original chart bytes.
            XCTAssertTrue(
                waitUntil(timeout: 5.0) { !win.isPreparingForTesting && draft.attachmentURL != nil && win.isRevealEnabledForTesting },
                "Initial local ZIP must prepare cleanly (sharePublic=\(sharePublic))"
            )
            let initialSHA = try XCTUnwrap(draft.attachmentZipSHA256)
            XCTAssertEqual(win.shareAttachmentStateForTesting, sharePublic)

            // Trigger failed replacement (> 20 MiB) while leaving report text unchanged.
            win.beginChooseDocumentForTesting(hugeURL)
            XCTAssertTrue(
                waitUntil(timeout: 5.0) { !win.isReplacingDocumentForTesting && !win.isPreparingForTesting },
                "Failed document replacement must settle (sharePublic=\(sharePublic))"
            )
            XCTAssertEqual(draft.materialContext?.originalURL, docURL)
            XCTAssertEqual(draft.attachmentResources, [chartURL])
            XCTAssertEqual(draft.shareAttachment, sharePublic)
            XCTAssertEqual(draft.attachmentZipSHA256, initialSHA)
            XCTAssertTrue(win.isRevealEnabledForTesting)

            // Modify chart.png on disk at the same path BEFORE clicking Upload Attachment and Continue.
            try Data("PNG-MODIFIED-UNREVIEWED-V2-\(sharePublic)".utf8).write(to: chartURL)

            var verifyCompleted = false
            win.onVerifyMainPathCompletedForTesting = { verifyCompleted = true }
            win.clickSubmitForTesting()

            XCTAssertTrue(
                waitUntil(timeout: 5.0) { verifyCompleted && !win.isUploadingOrDeletingForTesting },
                "Verification must run and catch modified resource on disk (sharePublic=\(sharePublic))"
            )
            XCTAssertEqual(uploadRequestCount, 0, "Modified unreviewed image MUST NOT be uploaded (sharePublic=\(sharePublic))")
            XCTAssertTrue(
                win.statusTextForTesting.contains("Referenced files changed since review"),
                "Must require fresh review after resource change (sharePublic=\(sharePublic)); got: \(win.statusTextForTesting)"
            )
            XCTAssertNotEqual(draft.attachmentZipSHA256, initialSHA, "Fresh local ZIP should be rebuilt for review")

            // Restore original chart bytes for next iteration.
            try Data("PNG-ORIGINAL-V1".utf8).write(to: chartURL)
        }
    }

    // MARK: - H-02 (P1): First manual diagnostic edit after Restore Saved Materials survives history clear, in-flight save, and sync

    @MainActor
    func testH32_02_restoreSavedMaterialsManualDiagnosticEditSurvivesHistoryClearSaveAndSync() throws {
        let tmp = try makeIsolatedTempDir("h02")
        let spillDir = tmp.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let originID = UUID()
        let seedIncident = ErrorIncident.restoredGeneralDraft(id: originID, environment: DiagnosticEnvironment.current(languagePreference: "en"))
        let seedDraft = IncidentDraft(seedIncident)
        seedDraft.customDiagnostics = "Restored spill diagnostic v1"
        seedDraft.diagnosticsContentRevision = 5
        seedDraft.restoreNotes("Restored spill notes")
        seedDraft.textEditRevision = 4
        seedDraft.includeDiagnostics = false
        seedDraft.diagnosticsEditRevision = 3
        seedDraft.explicitDiagnosticsChoice = true

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4 * 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024
        let mat = FeedbackMaterialWindow(seedDraft)
        FeedbackMaterialWindow.registerRetainedForTesting(mat)
        XCTAssertTrue(waitUntil(timeout: 5.0) { mat.hasCompletedInitialSpillProbeForTesting })
        mat.setSourceTextForTesting(String(repeating: "a", count: 8 * 1024))
        XCTAssertTrue(mat.startSpillSaveIfNeededForTermination())
        XCTAssertTrue(waitUntil(timeout: 5.0) { !mat.isSpillSaveInFlightForTesting })
        mat.close()
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

        var reconciled = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { reconciled = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { reconciled })
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [originID])

        // 1. Restore Saved Materials (sets hasInitializedDiagnostics = false) without refreshing parent.
        store.openMaterialsWindowHandlerForTesting = { _ in }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(originID))
        // R42 Host F-14: Complete the mocked materials-window load state (still leaving
        // hasInitializedDiagnostics = false and diagnostics empty) so saveReportAsyncDetailed
        // enters the in-flight write path instead of refusing an incomplete loading draft.
        store.markRecoveredDraftLoadCompleted(for: originID)

        // Start a save BEFORE the first manual diagnostic edit to verify in-flight save detects the edit.
        let saveDest = tmp.appendingPathComponent("out.md")
        let writeStarted = DispatchSemaphore(value: 0)
        let allowWriteFinish = DispatchSemaphore(value: 0)
        defer { allowWriteFinish.signal() }
        GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = { _ in
            writeStarted.signal()
            _ = allowWriteFinish.wait(timeout: .now() + 5.0)
        }
        var saveCompleted = false
        var saveDraftUnchanged: Bool?
        store.saveReportAsyncDetailed(to: saveDest) { ok, unchanged in
            XCTAssertTrue(ok)
            saveDraftUnchanged = unchanged
            saveCompleted = true
        }
        XCTAssertEqual(writeStarted.wait(timeout: .now() + 5.0), .success)

        // Type custom diagnostic text in parent immediately after restore.
        let customText = "Hand-edited diagnostic after Restore Saved Materials"
        store.diagnostics = customText
        XCTAssertTrue(store.hasUserEditedDiagnostics, "First manual diagnostic edit after restore must set userEditedDiagnostics")
        XCTAssertGreaterThan(store.diagnosticsContentRevision, 0, "First manual edit must advance diagnosticsContentRevision")
        XCTAssertGreaterThan(store.userDiagnosticsEditRevision, 0, "First manual edit must advance userDiagnosticsEditRevision")

        // Let earlier in-flight save finish -> MUST NOT say "Report saved." or claim draftUnchanged!
        allowWriteFinish.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { saveCompleted })
        XCTAssertEqual(saveDraftUnchanged, false, "In-flight save must detect manual diagnostic edit after restore")
        XCTAssertEqual(store.statusKey, "Saved an earlier snapshot of your report. Save again to include your latest edits.")

        // Clear Settings History -> MUST preserve hand-edited diagnostics and NOT regenerate!
        var regenerated = false
        let reqID = store.beginClearSettingsHistoryRequest()
        store.applyClearSettingsHistoryResult(
            cleared: true,
            expectingIncidentID: store.trackingIncident.id,
            requestID: reqID,
            expectingUserDiagnosticsEditRevision: store.userDiagnosticsEditRevision,
            regenerate: {
                regenerated = true
                store.applyGeneratedDiagnostics("GENERATED-OVERWRITE")
            }
        )
        XCTAssertFalse(regenerated, "Clear Settings History must not overwrite manual diagnostic edits after restore")
        XCTAssertEqual(store.diagnostics, customText)

        // 2. Verify recovered spill metadata synchronizes into an unedited restored parent and rebases revisions!
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rec2 = false
        store2.reconcileRecoveredUnsentMaterialDraftsOnLaunch { rec2 = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { rec2 })
        store2.openMaterialsWindowHandlerForTesting = { _ in }
        XCTAssertTrue(store2.restoreRecoveredUnsentDraft(originID))
        store2.adoptRecoveredMaterialMetadataIfUnedited(from: seedDraft)
        XCTAssertEqual(store2.notes, "Restored spill notes")
        XCTAssertEqual(store2.includeDiagnostics, false)
        XCTAssertEqual(store2.diagnostics, "Restored spill diagnostic v1")
        XCTAssertEqual(store2.diagnosticsContentRevision, 5)
        // Subsequent manual edit in parent must outrank persisted revision 5!
        store2.diagnostics = "Newer parent diagnostic v2"
        XCTAssertGreaterThan(store2.diagnosticsContentRevision, 5)
    }

    // MARK: - H-03 (P1): Text-only failed report save must not hide separately saved reproduction materials

    @MainActor
    func testH32_03_textOnlyFailedReportSaveDoesNotHideSavedMaterialsAcrossRestartAndOverflow() throws {
        let tmp = try makeIsolatedTempDir("h03")
        let spillDir = tmp.appendingPathComponent("material-spills", isDirectory: true)
        let failedDir = tmp.appendingPathComponent("failed-saves", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: failedDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedDir

        // 1. Spill reproduction materials for incidentA (text-only failed save) and incidentB (material-reassembling failed save).
        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store1.notes = "Report A notes"
        let incidentA = store1.trackingIncident.id

        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4 * 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024
        let matA = FeedbackMaterialWindow(store1.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matA)
        XCTAssertTrue(waitUntil(timeout: 5.0) { matA.hasCompletedInitialSpillProbeForTesting })
        matA.setSourceTextForTesting(String(repeating: "x", count: 8 * 1024))
        XCTAssertTrue(matA.startSpillSaveIfNeededForTermination())
        XCTAssertTrue(waitUntil(timeout: 5.0) { !matA.isSpillSaveInFlightForTesting })
        matA.close()

        // Fail saving report A (produces needsMaterialReassembly == false).
        var failedSaveA = false
        store1.saveReportAsync(
            to: tmp.appendingPathComponent("fail-a.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        ) { ok in
            XCTAssertFalse(ok)
            failedSaveA = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { failedSaveA })

        // Create 8 more text-only failed saves so incidentA moves into overflowFailedReportSaves!
        for i in 0..<8 {
            store1.startNewReport(preserveCurrent: false)
            store1.notes = "Filler \(i)"
            var done = false
            store1.saveReportAsync(
                to: tmp.appendingPathComponent("fail-\(i).md"),
                writer: { _, _ in throw CocoaError(.fileWriteNoPermission) }
            ) { _ in done = true }
            XCTAssertTrue(waitUntil(timeout: 5.0) { done })
        }
        XCTAssertTrue(
            waitUntil(timeout: 5.0) {
                store1.overflowFailedReportSaves.contains { $0.originIncidentID == incidentA && !$0.needsMaterialReassembly }
            },
            "incidentA's text-only failed save must be in overflow queue"
        )

        // Create incidentB with spilled materials AND a needsMaterialReassembly == true failed archive save!
        store1.startNewReport(preserveCurrent: false)
        store1.notes = "Oldest draft B with materials"
        let incidentB = store1.trackingIncident.id
        let matB = FeedbackMaterialWindow(store1.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matB)
        XCTAssertTrue(waitUntil(timeout: 5.0) { matB.hasCompletedInitialSpillProbeForTesting })
        matB.setSourceTextForTesting(String(repeating: "y", count: 8 * 1024))
        XCTAssertTrue(matB.startSpillSaveIfNeededForTermination())
        XCTAssertTrue(waitUntil(timeout: 5.0) { !matB.isSpillSaveInFlightForTesting })
        matB.close()

        // Archive incidentB as the oldest of 10 drafts, then trigger saveAndDiscardOldest with an unreadable spill reader so it records needsMaterialReassembly == true.
        store1.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        for i in 1...9 {
            store1.notes = "Archive filler \(i)"
            store1.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        }
        store1.notes = "Active 11th draft"
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadNoPermission) }
        store1.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store1.saveArchivedDraftDestinationProviderForTesting = { _ in tmp.appendingPathComponent("oldest-b.md") }
        var evictDone = false
        store1.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
            XCTAssertFalse(ok)
            evictDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { evictDone })
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        XCTAssertTrue(
            waitUntil(timeout: 5.0) {
                store1.allFailedReportSaves.contains { $0.originIncidentID == incidentB && $0.needsMaterialReassembly }
                    && !store1.hasPendingRecoveryPersistence
            }
        )
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

        // 2. Simulate relaunch: incidentA (text-only failed save in overflow!) MUST surface in recoveredUnsentDrafts,
        // while incidentB (needsMaterialReassembly == true) remains owned by its failed-save row until dismissed!
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconciled = false
        store2.reconcilePersistedFailedSavesOnLaunch { reconciled = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { reconciled })

        XCTAssertTrue(store2.allFailedReportSaves.contains { $0.originIncidentID == incidentA })
        XCTAssertTrue(
            store2.recoveredUnsentDrafts.contains { $0.incidentID == incidentA },
            "H32-03: Text-only failed report save (even in overflow) must NOT hide separately saved materials"
        )
        XCTAssertFalse(
            store2.recoveredUnsentDrafts.contains { $0.incidentID == incidentB },
            "Material-reassembling failed save still owns incidentB while present"
        )

        // 3. Dismissing incidentB's reassembly row rescans and immediately surfaces incidentB's saved materials!
        let rowBID = try XCTUnwrap(store2.allFailedReportSaves.first(where: { $0.originIncidentID == incidentB })?.id)
        var dismissedB = false
        store2.dismissFailedReportSave(rowBID) { dismissedB = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { dismissedB })
        XCTAssertTrue(
            store2.recoveredUnsentDrafts.contains { $0.incidentID == incidentB },
            "H32-03: Dismissing a material-reassembling row must rescan and surface remaining spill materials"
        )
    }

    // MARK: - H-04 (P2): Late Source View binding supplies NSNull() for absent saved snapshot and verifies JS return

    @MainActor
    func testH32_04_lateSourceViewBindingSuppliesNullSavedArgumentAndChecksReturnValue() throws {
        let tmp = try makeIsolatedTempDir("h04")
        let docA = tmp.appendingPathComponent("fresh-\(UUID().uuidString).md")
        try writeUTF8("# Fresh File\n", to: docA)
        let canonA = DocumentOpenSupport.canonicalPhysicalPath(for: docA)
        let expectedDocIDA = ReadingJourneyStore.documentID(canonicalPath: canonA)
        XCTAssertNil(ReadingJourneyStore.shared.state(canonicalPath: canonA))

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let navDelegate = Round32WebNavigationDelegate()
        var pageLoaded = false
        navDelegate.onFinish = { pageLoaded = true }
        webView.navigationDelegate = navDelegate
        let html = """
        <!doctype html><html><body><script>
        window.__bindCalls = [];
        window.__bindShouldSucceed = true;
        window.bindReadingDocumentIdentity = function(docId, generation, saved) {
            window.__bindCalls.push({
                docId: docId,
                generation: generation,
                savedIsNull: saved === null,
                argCount: arguments.length
            });
            return window.__bindShouldSucceed;
        };
        </script></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
        XCTAssertTrue(waitUntil(timeout: 5.0) { pageLoaded }, "Headless WKWebView must load stub page")

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.setCanonicalFilePathForTesting(nil)
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        coord.canonicalPathResolverForTesting = { url in
            if url == docA {
                _ = gate.wait(timeout: .now() + 5.0)
                return canonA
            }
            return DocumentOpenSupport.canonicalPhysicalPath(for: url)
        }
        var renderDone = false
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderDone = true
        }

        coord.render(
            webView: webView,
            content: "# Fresh File\n",
            fileURL: docA,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { renderDone && coord.isDOMMountedForTesting })
        XCTAssertNil(coord.committedDOMCanonicalPathForTesting)

        // Release delayed canonical lookup with no reading record -> JS MUST be called with saved === null (no ReferenceError!).
        gate.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { coord.lastLateReadingIdentityBindResultForTesting != nil })
        XCTAssertEqual(coord.lastLateReadingIdentityBindResultForTesting?.bound, true)
        XCTAssertEqual(coord.committedDOMCanonicalPathForTesting, canonA)

        var jsCalls: [[String: Any]]?
        webView.evaluateJavaScript("window.__bindCalls") { value, err in
            XCTAssertNil(err)
            jsCalls = value as? [[String: Any]]
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { jsCalls != nil })
        XCTAssertEqual(jsCalls?.count, 1)
        XCTAssertEqual(jsCalls?.first?["docId"] as? String, expectedDocIDA)
        XCTAssertEqual(jsCalls?.first?["savedIsNull"] as? Bool, true)
        XCTAssertEqual(jsCalls?.first?["argCount"] as? Int, 3)

        // Negative control: when window.bindReadingDocumentIdentity returns false, native must NOT mark bound!
        var flipped = false
        webView.evaluateJavaScript("window.__bindShouldSucceed = false; true;") { _, _ in flipped = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { flipped })

        let coordReject = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coordReject.setCanonicalFilePathForTesting(nil)
        coordReject.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)
        var renderDone2 = false
        coordReject.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderDone2 = true
        }
        let gate2 = DispatchSemaphore(value: 0)
        defer { gate2.signal() }
        coordReject.canonicalPathResolverForTesting = { _ in
            _ = gate2.wait(timeout: .now() + 5.0)
            return canonA
        }
        coordReject.render(
            webView: webView,
            content: "# Fresh File\n",
            fileURL: docA,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { renderDone2 && coordReject.isDOMMountedForTesting })
        gate2.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { coordReject.lastLateReadingIdentityBindResultForTesting != nil })
        XCTAssertEqual(coordReject.lastLateReadingIdentityBindResultForTesting?.bound, false)
        XCTAssertNil(coordReject.committedDOMCanonicalPathForTesting, "Rejected JS bind must not mark native canonical path bound")
    }

    // MARK: - H-05 (P2): PDF failure notice becomes Export Again after same-file reload and never exports another file

    @MainActor
    func testH32_05_pdfChooseAnotherFolderBecomesExportAgainAfterReloadAndGuardsOtherFile() throws {
        let tmp = try makeIsolatedTempDir("h05")
        let docA = tmp.appendingPathComponent("a.md")
        let docB = tmp.appendingPathComponent("b.md")
        try writeUTF8("# Doc A\n", to: docA)
        try writeUTF8("# Doc B\n", to: docB)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = webView
        defer { hostWindow.close() }
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)
        let originalScope = coord.errorRegistry.scope

        var savePanelRequests = 0
        var reopenedURLs: [URL] = []
        coord.pdfSavePanelProviderForTesting = { _, _, completion in
            savePanelRequests += 1
            completion(nil, 1.0) // User cancelled panel after verifying one-click open
        }
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
        }

        // 1. Deliver terminal PDF failure on docA (scope S1).
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "a.pdf",
            expectedFileURL: docA,
            exportScope: originalScope,
            frozenSettings: ["testMarker": "frozen-s1"],
            attemptSequence: 1,
            coordinator: coord,
            stage: "print-pdf",
            reopenOriginalDocument: { url in reopenedURLs.append(url) }
        )
        let initialNotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.first)
        XCTAssertEqual(initialNotice.recoveryTitleKeyForTesting, "Choose Another Folder")
        XCTAssertEqual(initialNotice.incidentScope, originalScope)

        // 2. Reload the SAME file (promotes a new incident scope S2).
        _ = coord.errorRegistry.rotateScopeForSameDocument()
        let reloadedScope = coord.errorRegistry.scope
        XCTAssertNotEqual(reloadedScope, originalScope)
        coord.render(
            webView: webView,
            content: "# Doc A Reloaded\n",
            fileURL: docA,
            viewMode: .preview,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { initialNotice.recoveryTitleKeyForTesting == "Export Again" })
        XCTAssertEqual(initialNotice.incidentScope, originalScope, "Failed incident diagnostics/scope must stay frozen")

        // 3. One click on Export Again must open the PDF save panel directly instead of reopening docA!
        initialNotice.performRecoveryForTesting()
        XCTAssertEqual(savePanelRequests, 1, "H32-05: One click after same-file reload must open PDF save panel")
        XCTAssertTrue(reopenedURLs.isEmpty, "Must not take reopen-document fallback when same file is still open")

        // 4. Switching to docB and clicking a notice from docA must NEVER export docB!
        let scopeForDocA = coord.errorRegistry.scope
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "a.pdf",
            expectedFileURL: docA,
            exportScope: scopeForDocA,
            frozenSettings: [:],
            attemptSequence: 2,
            coordinator: coord,
            stage: "print-pdf",
            reopenOriginalDocument: { url in reopenedURLs.append(url) }
        )
        let docANotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.first)
        coord.bindForTesting(webView: webView, fileURL: docB, rendererReady: true)
        docANotice.performRecoveryForTesting()
        XCTAssertEqual(savePanelRequests, 1, "Must NEVER export docB when clicking docA's notice")
        XCTAssertEqual(reopenedURLs, [docA], "Must reopen docA instead of exporting docB")
    }

    // MARK: - H-06 (P2): Timed-out position jump Try Again works after reload & later position always wins

    @MainActor
    func testH32_06_timedOutPositionJumpTryAgainWorksAfterReloadAndLaterPositionWins() throws {
        let tmp = try makeIsolatedTempDir("h06")
        let docA = tmp.appendingPathComponent("pos.md")
        try writeUTF8("# Top\n\nline 42\n", to: docA)
        let canonA = DocumentOpenSupport.canonicalPhysicalPath(for: docA)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.setCanonicalFilePathForTesting(canonA)
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)
        coord.positionNavigationTimeoutForTesting = 0.08
        var renderCompletions = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderCompletions += 1
        }

        // First render mounts DOM cleanly.
        coord.render(
            webView: webView,
            content: "# Top\n\nline 42\n",
            fileURL: docA,
            viewMode: .preview,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { renderCompletions == 1 && coord.isDOMMountedForTesting })

        // 1. Trigger a timed-out explicit position jump to line 42.
        var attemptedLines: [Int] = []
        var shouldAnswer = false
        coord.positionNavigatorForTesting = { pos, cb in
            if case .line(let n) = pos { attemptedLines.append(n) }
            if shouldAnswer {
                cb(.success(true))
            }
        }
        coord.navigateToExplicitPosition(.line(42), in: webView, for: docA, canonicalPath: canonA, pendingID: nil)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) {
                webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
            },
            "Timed-out position jump must show Try Again notice"
        )
        let timedOutNotice = try XCTUnwrap(
            webView.subviews.compactMap { $0 as? IncidentNotice }.first { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        )
        let preReloadScope = coord.errorRegistry.scope

        // 2. Reload same file -> promotes new scope S2!
        _ = coord.errorRegistry.rotateScopeForSameDocument()
        XCTAssertNotEqual(coord.errorRegistry.scope, preReloadScope)
        coord.render(
            webView: webView,
            content: "# Top\n\nline 42 updated\n",
            fileURL: docA,
            viewMode: .preview,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { renderCompletions == 2 && coord.isDOMMountedForTesting })

        // 3. Click Try Again on the pre-reload notice -> MUST retry line 42 and retire notice on success!
        shouldAnswer = true
        timedOutNotice.performRecoveryForTesting()
        XCTAssertTrue(
            waitUntil(timeout: 2.0) {
                attemptedLines == [42, 42]
                    && webView.subviews.compactMap { $0 as? IncidentNotice }.allSatisfy { !($0.noticeGroupKey?.hasPrefix("position-jump:") ?? false) }
            },
            "H32-06: Try Again after reload must retry line 42 and clear notice on success; attemptedLines=\(attemptedLines)"
        )

        // 4. Later explicit position always wins: time out line 10, reload, succeed line 99 -> stale line 10 notice is retired AND clicking it never jumps back to line 10!
        attemptedLines.removeAll()
        shouldAnswer = false
        coord.navigateToExplicitPosition(.line(10), in: webView, for: docA, canonicalPath: canonA, pendingID: nil)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) {
                webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
            }
        )
        let staleLine10Notice = try XCTUnwrap(
            webView.subviews.compactMap { $0 as? IncidentNotice }.first { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        )
        _ = coord.errorRegistry.rotateScopeForSameDocument()
        shouldAnswer = true
        coord.navigateToExplicitPosition(.line(99), in: webView, for: docA, canonicalPath: canonA, pendingID: nil)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) {
                attemptedLines == [10, 99]
                    && webView.subviews.compactMap { $0 as? IncidentNotice }.allSatisfy { !($0.noticeGroupKey?.hasPrefix("position-jump:") ?? false) }
            },
            "Later successful jump under new scope must retire earlier scope's position-jump notice"
        )
        // Clicking the detached stale notice must NOT navigate back to line 10.
        staleLine10Notice.performRecoveryForTesting()
        XCTAssertEqual(attemptedLines, [10, 99], "Stale superseded position notice must never overwrite later explicit position")
    }

    // MARK: - H-07 (P2): Successful attachment deletion clears earlier pending/failed delete warning

    func testH32_07_successfulAttachmentDeletionClearsPriorPendingAndFailedWarnings() throws {
        let tmp = try makeIsolatedTempDir("h07")
        let jobDir = tmp.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobDir

        let docURL = tmp.appendingPathComponent("del.md")
        try writeUTF8("# Delete test\n", to: docURL)

        // Transition 1: pendingConfirmation -> retry after grace -> absentOnServerDiscarded
        do {
            let incident = ErrorFeedback.capture(.renderer, stage: "r32-h07-pending")
            let draft = IncidentDraft(incident)
            draft.materialContext = .selectedAtReportTime(document: "# Delete test\n", url: docURL)
            draft.includeDocument = true
            try draft.prepareDocumentAttachment()
            let zipURL = try XCTUnwrap(draft.attachmentURL)
            let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)
            var job = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: zipSHA)
            job.uploadState = .uncertain
            job.lastAttemptAt = Date()
            try job.save()

            Round32HostMockProtocol.setHandler { _ in
                (404, ["Content-Type": "application/json"], Data("{\"error\":\"not_found\"}".utf8))
            }
            let client = makeIsolatedAttachmentClient()
            let win = IncidentReportWindow(draft: draft)
            win.openFeedback = { _ in }
            win.attachmentClient = { client }
            win.window?.isReleasedWhenClosed = false
            openedWindows.append(win)

            XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isDeleteAttachmentHiddenForTesting })
            win.clickDeleteForTesting()
            XCTAssertTrue(
                waitUntil(timeout: 5.0) {
                    !win.isUploadingOrDeletingForTesting
                        && win.statusTextForTesting.contains("Deletion pending confirmation")
                },
                "First 404 within commit grace must show pending-confirmation warning; got: \(win.statusTextForTesting)"
            )

            // Backdate lastAttemptAt past the commit grace window so retry completes `.absentOnServerDiscarded`.
            var agedJob = try FeedbackAttachmentJob.load(incident.id)
            agedJob.lastAttemptAt = Date().addingTimeInterval(-3600)
            try agedJob.save()

            win.clickDeleteForTesting()
            XCTAssertTrue(
                waitUntil(timeout: 5.0) {
                    !win.isUploadingOrDeletingForTesting && win.isDeleteAttachmentHiddenForTesting
                },
                "Second delete past grace must complete local removal and hide Delete"
            )
            XCTAssertTrue(win.attachmentInfoTextForTesting.contains("No server upload was found"))
            XCTAssertFalse(
                win.statusTextForTesting.contains("Deletion pending confirmation"),
                "H32-07: Pending-confirmation warning MUST be cleared on absentOnServerDiscarded; got: \(win.statusTextForTesting)"
            )
        }

        // Transition 2: failed delete (HTTP 500) -> retry -> serverRevoked (HTTP 200)
        do {
            let incident = ErrorFeedback.capture(.renderer, stage: "r32-h07-revoked")
            let draft = IncidentDraft(incident)
            draft.materialContext = .selectedAtReportTime(document: "# Delete test\n", url: docURL)
            draft.includeDocument = true
            try draft.prepareDocumentAttachment()
            let zipURL = try XCTUnwrap(draft.attachmentURL)
            let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)
            var job = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: zipSHA)
            job.uploadState = .uploaded
            job.receipt = FeedbackAttachmentReceipt(
                id: String(repeating: "a", count: 64),
                url: nil,
                size: job.zipSize ?? 128,
                sha256: job.zipSHA256 ?? zipSHA,
                delete_token: String(repeating: "b", count: 64),
                expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
                visibility: "private"
            )
            try job.save()

            var callIndex = 0
            Round32HostMockProtocol.setHandler { _ in
                callIndex += 1
                if callIndex == 1 {
                    return (500, ["Content-Type": "application/json"], Data("{\"error\":\"server_error\"}".utf8))
                }
                return (204, [:], Data())
            }
            let client = makeIsolatedAttachmentClient()
            let win = IncidentReportWindow(draft: draft)
            win.openFeedback = { _ in }
            win.attachmentClient = { client }
            win.window?.isReleasedWhenClosed = false
            openedWindows.append(win)

            XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isDeleteAttachmentHiddenForTesting })
            win.clickDeleteForTesting()
            XCTAssertTrue(
                waitUntil(timeout: 5.0) {
                    !win.isUploadingOrDeletingForTesting
                        && win.statusTextForTesting.contains("Could not delete attachment")
                },
                "First 500 must show delete retry warning; got: \(win.statusTextForTesting)"
            )

            win.clickDeleteForTesting()
            XCTAssertTrue(
                waitUntil(timeout: 5.0) {
                    !win.isUploadingOrDeletingForTesting && win.isDeleteAttachmentHiddenForTesting
                },
                "Second delete returning 200 must complete serverRevoked and hide Delete"
            )
            XCTAssertTrue(win.attachmentInfoTextForTesting.contains("Uploaded attachment deleted."))
            XCTAssertFalse(
                win.statusTextForTesting.contains("Could not delete attachment"),
                "H32-07: Failed delete warning MUST be cleared on serverRevoked; got: \(win.statusTextForTesting)"
            )
        }
    }

    // MARK: - H-08 (P2): Host disclosure banner reflects Include diagnostics toggle and matches generated GitHub URL

    func testH32_08_hostIncidentReportDisclosureReflectsIncludeDiagnosticsToggle() throws {
        let incident = ErrorFeedback.capture(.renderer, stage: "r32-h08")
        let draft = IncidentDraft(incident)
        draft.notes = "Short host note"
        draft.includeDiagnostics = true
        let win = IncidentReportWindow(draft: draft)
        win.openFeedback = { _ in }
        win.window?.isReleasedWhenClosed = false
        openedWindows.append(win)

        XCTAssertEqual(
            win.statusTextForTesting,
            ErrorFeedback.text("Opens GitHub with this error and system information. You confirm publication there.")
        )
        let urlOn = draft.incident.feedbackURL(includeDiagnostics: draft.includeDiagnostics, notes: draft.notes)
        let bodyOn = try XCTUnwrap(URLComponents(url: urlOn, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "body" })?.value)
        XCTAssertTrue(bodyOn.contains(draft.incident.report), "GitHub URL body with diagnostics ON must include full diagnostic report")

        draft.includeDiagnostics = false
        win.updateStatus(failed: nil, rebuildAttachmentIfNeeded: false)
        XCTAssertEqual(
            win.statusTextForTesting,
            ErrorFeedback.text("Opens GitHub with this error without system information. You confirm publication there.")
        )
        let urlOff = draft.incident.feedbackURL(includeDiagnostics: draft.includeDiagnostics, notes: draft.notes)
        let bodyOff = try XCTUnwrap(URLComponents(url: urlOff, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "body" })?.value)
        XCTAssertFalse(bodyOff.contains(draft.incident.report), "GitHub URL body with diagnostics OFF must omit diagnostic report")
    }

    // MARK: - H-09 (P3): Restore Saved Materials enforces the 10-draft archive cap

    @MainActor
    func testH32_09_restoreSavedMaterialsEnforcesTenDraftLimitAndPreservesStateOnCancelOrFailure() throws {
        let tmp = try makeIsolatedTempDir("h09")
        let spillDir = tmp.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4 * 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let recovered1 = UUID()
        let recovered2 = UUID()
        for id in [recovered1, recovered2] {
            let inc = ErrorIncident.restoredGeneralDraft(id: id, environment: DiagnosticEnvironment.current(languagePreference: "en"))
            let mat = FeedbackMaterialWindow(IncidentDraft(inc))
            FeedbackMaterialWindow.registerRetainedForTesting(mat)
            XCTAssertTrue(waitUntil(timeout: 5.0) { mat.hasCompletedInitialSpillProbeForTesting })
            mat.setSourceTextForTesting(String(repeating: "m", count: 8 * 1024))
            XCTAssertTrue(mat.startSpillSaveIfNeededForTermination())
            XCTAssertTrue(waitUntil(timeout: 5.0) { !mat.isSpillSaveInFlightForTesting })
            mat.close()
        }
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconciled = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { reconciled = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { reconciled })
        XCTAssertEqual(store.recoveredUnsentDrafts.count, 2)
        store.openMaterialsWindowHandlerForTesting = { _ in }

        // Fill archive to exactly 10 previous drafts + 1 active unsaved draft (10 + 1).
        for i in 1...10 {
            store.notes = "Archived draft #\(i)"
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        }
        store.notes = "Active 11th draft"
        let active11thID = store.trackingIncident.id
        XCTAssertEqual(store.previousDrafts.count, GeneralFeedbackDraftStore.maxPreviousDraftCount)

        // Direct unapproved restore must refuse to exceed the 10-draft limit.
        XCTAssertFalse(store.restoreRecoveredUnsentDraft(recovered1))
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertEqual(store.trackingIncident.id, active11thID)
        XCTAssertTrue(store.recoveredUnsentDrafts.contains { $0.incidentID == recovered1 })

        // Cancel on eviction check preserves BOTH active draft and recovery item!
        store.confirmOldestDraftEvictionForTesting = { _ in .cancel }
        var cancelResult: Bool?
        store.restoreRecoveredUnsentDraftWithEvictionCheck(recovered1) { cancelResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { cancelResult != nil })
        XCTAssertEqual(cancelResult, false)
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertEqual(store.trackingIncident.id, active11thID)
        XCTAssertTrue(store.recoveredUnsentDrafts.contains { $0.incidentID == recovered1 })

        // Failed save of oldest draft preserves BOTH active draft and recovery item!
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in tmp.appendingPathComponent("oldest-fail.md") }
        store.archivedDraftWriterForTesting = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        var failSaveResult: Bool?
        store.restoreRecoveredUnsentDraftWithEvictionCheck(recovered1) { failSaveResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { failSaveResult != nil })
        XCTAssertEqual(failSaveResult, false)
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertEqual(store.trackingIncident.id, active11thID)
        XCTAssertTrue(store.recoveredUnsentDrafts.contains { $0.incidentID == recovered1 })

        // Confirmed discard evicts oldest, archives active 11th draft, restores recovered1, and keeps count == 10!
        store.confirmOldestDraftEvictionForTesting = { _ in .discardOldest }
        var discardResult: Bool?
        store.restoreRecoveredUnsentDraftWithEvictionCheck(recovered1) { discardResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { discardResult != nil })
        XCTAssertEqual(discardResult, true)
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertEqual(store.trackingIncident.id, recovered1)
        XCTAssertTrue(store.previousDrafts.contains { $0.id == active11thID })

        // Repeated restore after editing restored draft MUST still enforce the 10-draft limit!
        store.notes = "Edited recovered1"
        var secondResult: Bool?
        store.restoreRecoveredUnsentDraftWithEvictionCheck(recovered2) { secondResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { secondResult != nil })
        XCTAssertEqual(secondResult, true)
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertEqual(store.trackingIncident.id, recovered2)
    }

    // MARK: - H-10 (P3): --default-md-state and --quicklook-diagnostics emit localized stderr notice on stdout pipe failure

    func testH32_10_readOnlyCLICommandsEmitLocalizedStderrNoticeWhenStdoutPipeFails() throws {
        CLITerminalIO.installPipePolicy()
        let locales = ["en", "zh-Hans", "de", "es", "fr", "ar"]

        for lang in locales {
            // 1. Closed stdout pipe + writable stderr pipe for --default-md-state
            do {
                var outPipe: [Int32] = [0, 0]
                var errPipe: [Int32] = [0, 0]
                XCTAssertEqual(Darwin.pipe(&outPipe), 0)
                XCTAssertEqual(Darwin.pipe(&errPipe), 0)
                Darwin.close(outPipe[0])
                defer {
                    Darwin.close(outPipe[1])
                    Darwin.close(errPipe[0])
                }
                let code = try CLITerminalIO.deliverDefaultMDStateResult(
                    state: ["net.daringfireball.markdown": "com.apple.TextEdit"],
                    languagePreference: lang,
                    stdoutFD: outPipe[1],
                    stderrFD: errPipe[1],
                    budgetSeconds: 1.0
                )
                Darwin.close(errPipe[1])
                let stderrText = String(decoding: readAllFromPipe(errPipe[0]), as: UTF8.self)
                XCTAssertEqual(code, 1, "Failed stdout delivery for --default-md-state must return 1 (lang=\(lang))")
                let expected = CLIErrorGuidance.localized(
                    "Default Markdown editor state could not be written to stdout. Redirect output to a writable destination and try again.",
                    languagePreference: lang
                )
                XCTAssertEqual(stderrText.trimmingCharacters(in: .whitespacesAndNewlines), expected, "Must emit localized notice (lang=\(lang))")
                if lang != "en" {
                    XCTAssertNotEqual(expected, "Default Markdown editor state could not be written to stdout. Redirect output to a writable destination and try again.", "Key must be translated for \(lang)")
                }
            }

            // 2. Closed stdout pipe + writable stderr pipe for --quicklook-diagnostics
            do {
                var outPipe: [Int32] = [0, 0]
                var errPipe: [Int32] = [0, 0]
                XCTAssertEqual(Darwin.pipe(&outPipe), 0)
                XCTAssertEqual(Darwin.pipe(&errPipe), 0)
                Darwin.close(outPipe[0])
                defer {
                    Darwin.close(outPipe[1])
                    Darwin.close(errPipe[0])
                }
                let code = CLITerminalIO.deliverQuickLookDiagnosticsResult(
                    summary: "QuickLook bundle=com.markdownquicklook.app.preview",
                    languagePreference: lang,
                    stdoutFD: outPipe[1],
                    stderrFD: errPipe[1],
                    budgetSeconds: 1.0
                )
                Darwin.close(errPipe[1])
                let stderrText = String(decoding: readAllFromPipe(errPipe[0]), as: UTF8.self)
                XCTAssertEqual(code, 1, "Failed stdout delivery for --quicklook-diagnostics must return 1 (lang=\(lang))")
                let expected = CLIErrorGuidance.localized(
                    "Quick Look diagnostics could not be written to stdout. Redirect output to a writable destination and try again.",
                    languagePreference: lang
                )
                XCTAssertEqual(stderrText.trimmingCharacters(in: .whitespacesAndNewlines), expected, "Must emit localized notice (lang=\(lang))")
                if lang != "en" {
                    XCTAssertNotEqual(expected, "Quick Look diagnostics could not be written to stdout. Redirect output to a writable destination and try again.", "Key must be translated for \(lang)")
                }
            }
        }

        // 3. Positive control: writable stdout keeps JSON clean and stderr empty with exit 0!
        do {
            var outPipe: [Int32] = [0, 0]
            var errPipe: [Int32] = [0, 0]
            XCTAssertEqual(Darwin.pipe(&outPipe), 0)
            XCTAssertEqual(Darwin.pipe(&errPipe), 0)
            defer {
                Darwin.close(outPipe[0])
                Darwin.close(errPipe[0])
            }
            let code = try CLITerminalIO.deliverDefaultMDStateResult(
                state: ["net.daringfireball.markdown": "com.apple.TextEdit"],
                languagePreference: "en",
                stdoutFD: outPipe[1],
                stderrFD: errPipe[1],
                budgetSeconds: 1.0
            )
            Darwin.close(outPipe[1])
            Darwin.close(errPipe[1])
            XCTAssertEqual(code, 0)
            let outData = readAllFromPipe(outPipe[0])
            let errData = readAllFromPipe(errPipe[0])
            XCTAssertTrue(errData.isEmpty)
            let decoded = try JSONSerialization.jsonObject(with: outData) as? [String: String]
            XCTAssertEqual(decoded, ["net.daringfireball.markdown": "com.apple.TextEdit"])
        }
    }
}
