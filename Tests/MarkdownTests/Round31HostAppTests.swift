import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round31HostMockProtocol: URLProtocol {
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

/// Isolated regression tests for Round 31 Wave R31-3 (Host App & CLI: H-01..H-09).
final class Round31HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r31-host")
        Round31HostMockProtocol.lock.lock()
        Round31HostMockProtocol.handler = nil
        Round31HostMockProtocol.lock.unlock()
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: Round31HostAppTests.self) }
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
        Round31HostMockProtocol.lock.lock()
        Round31HostMockProtocol.handler = nil
        Round31HostMockProtocol.lock.unlock()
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
        let suite = "flux.test.r31.host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeMockURLSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round31HostMockProtocol.self]
        return URLSession(configuration: cfg)
    }

    // MARK: - H-01 (P0): Materials window diagnostics toggle cannot leak diagnostics through an unchecked open report window

    @MainActor
    func testH31_01_MaterialsDiagnosticsToggleDoesNotLeakDiagnosticsThroughUncheckedOpenReportWindow() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }
        let spillDir = isolation.rootDirectory.appendingPathComponent("h01-spill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let incident = ErrorFeedback.capture(.reload, stage: "h31-01-reload", useCachedPreferences: true)
        let notice = IncidentNotice.attach(to: hostView, incident: incident, recoveryTitle: "Reload", recovery: {})
        let sharedNoticeDraft = notice.draftForTesting

        var openedURLs: [URL] = []
        ErrorFeedback.defaultOpenURLForTesting = { url in
            openedURLs.append(url)
            return true
        }
        ErrorFeedback.materialPresenter = { incoming in
            FeedbackMaterialWindow.show(incoming)
        }

        // Step 1: Choose Review Feedback… -> open IncidentReportWindow and uncheck Include diagnostics!
        notice.triggerReviewForTesting()
        let reportWin = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(reportWin)
        reportWin.setIncludeDiagnosticsForTesting(false)
        reportWin.notesTextForTesting = "Short description without diagnostics"
        XCTAssertFalse(reportWin.includeDiagnosticsStateForTesting)

        // Step 2: From the SAME notice, open Attach Reproduction Materials… and check Include diagnostics there!
        ErrorFeedback.prepareMaterials(sharedNoticeDraft)
        let materialWin = try XCTUnwrap(FeedbackMaterialWindow.retainedForTesting(incidentID: incident.id))
        defer { materialWin.close() }
        materialWin.setIncludeDiagnosticsForTesting(true)
        XCTAssertTrue(materialWin.draft.includeDiagnostics)

        // Step 3: Return directly to the open report WITHOUT handing off materials and click Continue Without Attachment…
        XCTAssertFalse(reportWin.includeDiagnosticsStateForTesting,
                       "H31-01: Report window checkbox must remain unchecked")
        reportWin.clickSubmitForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { openedURLs.count == 1 })
        let capturedURL = try XCTUnwrap(openedURLs.first)
        let body = URLComponents(url: capturedURL, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertFalse(body.contains("### Diagnostics"),
                       "H31-01: GitHub URL must NOT contain diagnostics while report checkbox is unchecked: \(body)")
        XCTAssertFalse(body.contains("Diagnostics included:"),
                       "H31-01: Diagnostics metadata must be omitted when unchecked")

        // Step 4: Even if an external path mutates `reportWin`'s draft directly, openPage MUST refuse
        // to send until controls are synced and refreshed!
        let priorURLCount = openedURLs.count
        reportWin.draft.includeDiagnostics = true
        reportWin.draft.diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: incident.id)
        reportWin.clickSubmitForTesting()
        XCTAssertEqual(openedURLs.count, priorURLCount,
                       "H31-01: Submission must refuse stale unchecked checkbox and refresh controls first")
        XCTAssertTrue(reportWin.includeDiagnosticsStateForTesting,
                      "H31-01: Refusal must sync the displayed checkbox so the user sees diagnostics are now checked")
    }

    // MARK: - H-02 (P1): Save Oldest Draft keeps excluded user-edited diagnostics recoverable instead of evicting them

    @MainActor
    func testH31_02_SaveOldestDraftRetainsExcludedUserEditedDiagnosticsInNormalAndActiveChangedSaves() throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        _ = store.applyGeneratedDiagnostics("## Generated diagnostics baseline\n")
        // Edit diagnostics, leave notes empty, attach NO materials, then turn diagnostics OFF.
        store.diagnostics = "## Generated diagnostics baseline\nUSER_UNIQUE_DIAGNOSTIC_NOTE_H31_02\n"
        store.includeDiagnostics = false
        let oldestID = store.trackingIncident.id
        XCTAssertTrue(store.hasUnsavedEditableContent)

        // Archive it and fill all 10 previous-draft slots, then edit the active draft.
        for i in 2...11 {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "Draft \(i)"
        }
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == oldestID }))

        // Case A: Normal Save Oldest Draft succeeds -> exported file omits excluded diagnostics, so
        // the oldest draft MUST NOT be evicted!
        let exportURL1 = isolation.rootDirectory.appendingPathComponent("h02-normal.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL1 }
        var normalResult: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in normalResult = ok }
        XCTAssertTrue(waitUntil { normalResult != nil })
        XCTAssertEqual(normalResult, false,
                       "H31-02: Save Oldest Draft must NOT evict when unique excluded diagnostic edits were omitted")
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == oldestID }),
                      "H31-02: Oldest archived draft must remain recoverable in previousDrafts")
        let exported1 = try String(contentsOf: exportURL1, encoding: .utf8)
        XCTAssertFalse(exported1.contains("USER_UNIQUE_DIAGNOSTIC_NOTE_H31_02"),
                       "H31-02: Exported file must respect diagnostic opt-out")

        // Case B: Slow write during which the active draft changes -> STILL must NOT evict the oldest draft!
        let exportURL2 = isolation.rootDirectory.appendingPathComponent("h02-changed-active.md")
        let writeStarted = DispatchSemaphore(value: 0)
        let allowWriteFinish = DispatchSemaphore(value: 0)
        defer { allowWriteFinish.signal() }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL2 }
        store.archivedDraftWriterForTesting = { text, url in
            writeStarted.signal()
            _ = allowWriteFinish.wait(timeout: .now() + 5.0)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        var changedActiveResult: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in changedActiveResult = ok }
        XCTAssertEqual(writeStarted.wait(timeout: .now() + 3.0), .success)
        store.notes = "Active draft edited while oldest save was in flight"
        allowWriteFinish.signal()
        XCTAssertTrue(waitUntil { changedActiveResult != nil })
        XCTAssertEqual(changedActiveResult, false)
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == oldestID }),
                      "H31-02: Even when active draft changes mid-save, oldest draft with excluded diagnostic edits must stay recoverable")
    }

    // MARK: - H-03 (P1): Failed/timed-out document replacement never restores an upload link invalidated by toggling diagnostics off

    @MainActor
    func testH31_03_FailedOrTimedOutDocumentReplacementDoesNotRestoreInvalidatedPublicReceipt() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }

        let oldDoc = isolation.rootDirectory.appendingPathComponent("h03-old.md")
        let slowDoc = isolation.rootDirectory.appendingPathComponent("h03-slow.md")
        try "# Original Doc H31-03\n".write(to: oldDoc, atomically: true, encoding: .utf8)
        try "# Slow Doc\n".write(to: slowDoc, atomically: true, encoding: .utf8)

        let publicLink = URL(string: "https://attachments.example.test/public/diag-zip-h31-03")!

        func runCase(simulateTimeout: Bool) throws {
            let incident = ErrorFeedback.capture(.renderer, stage: "h31-03-\(simulateTimeout ? "timeout" : "fail")", useCachedPreferences: true)
            let draft = IncidentDraft(incident)
            draft.includeDiagnostics = true
            draft.includeDocument = true
            draft.shareAttachment = true
            draft.restoredUpload = true
            draft.restoreNotes(String(repeating: "Long note text for H31-03. ", count: 30))
            draft.materialContext = .captured(document: "# Original Doc H31-03\n", url: oldDoc, first: nil, last: nil)
            let initialZip = try draft.prepareDocumentAttachment()
            draft.uploadedAttachment = publicLink
            draft.uploadedAttachmentReference = nil
            draft.uploadedAttachmentFingerprint = draft.attachmentFingerprint
            draft.uploadedAttachmentVisibility = "public"
            draft.preparedAttachmentJobKey = "job-key-h31-03"
            XCTAssertTrue(draft.finalReportText.contains(publicLink.absoluteString), "Precondition: public link initially included")

            let win = IncidentReportWindow(draft: draft)
            openedWindows.append(win)
            XCTAssertTrue(waitUntil { !win.isPreparingForTesting })

            let enteredRead = DispatchSemaphore(value: 0)
            let releaseRead = DispatchSemaphore(value: 0)
            defer { releaseRead.signal() }
            if simulateTimeout {
                win.documentReplaceTimeoutForTesting = 0.12
            }
            win.documentReaderForTesting = { _ in
                enteredRead.signal()
                _ = releaseRead.wait(timeout: .now() + 5.0)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }

            // Start replacing document -> while read is pending, toggle diagnostics OFF!
            win.applyChosenDocumentAsyncForTesting(slowDoc)
            XCTAssertEqual(enteredRead.wait(timeout: .now() + 2.0), .success)
            win.setIncludeDiagnosticsForTesting(false)
            XCTAssertFalse(win.includeDiagnosticsStateForTesting)

            if !simulateTimeout {
                releaseRead.signal()
            }
            XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isReplacingDocumentForTesting && !win.isPreparingForTesting })
            releaseRead.signal()

            // Verify: prior source doc is kept, diagnostics stays OFF, old public link is GONE,
            // and finalReportText (used by Copy Report & Save Report…) does NOT include the stale link!
            XCTAssertFalse(win.includeDiagnosticsStateForTesting)
            XCTAssertFalse(draft.shareAttachment, "H31-03: Public sharing must stay off after receipt invalidation")
            XCTAssertNil(draft.uploadedAttachment, "H31-03: Invalidated public attachment URL must NOT be restored")
            XCTAssertFalse(draft.finalReportText.contains(publicLink.absoluteString),
                           "H31-03 (\(simulateTimeout ? "timeout" : "failure")): Copied/saved report text must NOT include invalidated public link")
            XCTAssertEqual(draft.materialContext?.document, "# Original Doc H31-03\n",
                           "H31-03: Original document content must remain available for rebuilding")
            XCTAssertNotNil(draft.attachmentURL, "H31-03: Fresh private package should be prepared for review")
            XCTAssertNotEqual(draft.attachmentURL, initialZip)
        }

        try runCase(simulateTimeout: false)
        try runCase(simulateTimeout: true)
    }

    // MARK: - H-04 (P1): Copy Current Version and Save Current Version succeed on unchanged open materials editor, and require review after a genuine edit

    @MainActor
    func testH31_04_CurrentVersionRecoverySucceedsOnUnchangedOpenMaterialsEditorAndRequiresReviewAfterGenuineEdit() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h04-spill-\(UUID().uuidString)", isDirectory: true)
        let failedSpillDir = isolation.rootDirectory.appendingPathComponent("h04-failed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: failedSpillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedSpillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let oldestID = store.trackingIncident.id
        store.notes = "Oldest draft notes H31-04"

        // Open a live materials editor with edited local sample AND a disk spill file.
        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        defer { matWin.close() }
        XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })
        matWin.setSourceTextForTesting("LIVE_SAMPLE_V1_H31_04")

        // Create a disk spill file that fails transiently during Save Oldest Draft.
        let spillFile = spillDir.appendingPathComponent("\(oldestID.uuidString).json")
        let diskState = """
        {"sampleSlot":{"text":"DISK_SPILL_V1","provenance":"user","displayName":"sample.md","resources":[],"sourceFormat":"markdown","windowScope":"full","startLineOffset":0,"startLineUnknown":false},"activeModeIndex":0,"includeDiagnostics":true,"diagnosticsEditRevision":1,"diagnosticsContentRevision":1,"explicitDiagnosticsChoice":false,"notes":"","textEditRevision":1}
        """
        try Data(diskState.utf8).write(to: spillFile)
        var seededSpill = false
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID, forceDiskScan: true) { _ in seededSpill = true }
        XCTAssertTrue(waitUntil { seededSpill })

        // Archive oldestID and fill 10 slots.
        for i in 2...11 {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "Filler \(i)"
        }

        // Inject transient disk read failure on Save Oldest Draft -> unverifiable baseline!
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in self.isolation.rootDirectory.appendingPathComponent("h04-fail.md") }
        var evicted = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { _ in evicted = true }
        XCTAssertTrue(waitUntil { evicted && store.failedReportSaves.first != nil })
        let failedID = try XCTUnwrap(store.failedReportSaves.first?.id)

        // Disk I/O recovers while the materials editor stays open and UNCHANGED!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil

        // Two consecutive supplement reads on the unchanged open editor MUST produce the exact same persistent digest!
        var d1: String?
        var d2: String?
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID, forceDiskScan: true) { res in
            if case .success(let s) = res { d1 = s.persistentMaterialVersionDigest }
        }
        XCTAssertTrue(waitUntil { d1 != nil })
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID, forceDiskScan: true) { res in
            if case .success(let s) = res { d2 = s.persistentMaterialVersionDigest }
        }
        XCTAssertTrue(waitUntil { d2 != nil })
        XCTAssertEqual(d1, d2, "H31-04: Consecutive reads of an unchanged open materials editor must produce identical digests")

        // Retry 1 (Copy) triggers drift review and records lastReviewedMaterialVersionDigest.
        var copiedPayloads: [String] = []
        var copy1Done: Bool?
        _ = store.copyFailedReportSnapshot(failedID, allowChangedMaterials: false, using: { text in
            copiedPayloads.append(text); return true
        }) { ok in copy1Done = ok }
        XCTAssertTrue(waitUntil { copy1Done != nil })
        XCTAssertEqual(copy1Done, false, "Precondition: first retry requires review of unverifiable baseline")
        XCTAssertNotNil(store.failedReportSaves.first(where: { $0.id == failedID })?.lastReviewedMaterialVersionDigest)

        // Retry 2 (Copy Current Version) with NO edits MUST SUCCEED!
        var copy2Done: Bool?
        _ = store.copyFailedReportSnapshot(failedID, allowChangedMaterials: true, using: { text in
            copiedPayloads.append(text); return true
        }) { ok in copy2Done = ok }
        XCTAssertTrue(waitUntil { copy2Done != nil })
        XCTAssertEqual(copy2Done, true, "H31-04: Copy Current Version must succeed on unchanged open materials editor")
        XCTAssertTrue(copiedPayloads.last?.contains("LIVE_SAMPLE_V1_H31_04") == true)

        // Now make ONE genuine edit in the open editor -> Save Current Version MUST require a fresh review!
        matWin.setSourceTextForTesting("LIVE_SAMPLE_V2_EDITED_H31_04")
        let saveOut = isolation.rootDirectory.appendingPathComponent("h04-saved-current.md")
        var save1Done: Bool?
        store.retrySaveFailedReportSnapshot(failedID, to: saveOut, allowChangedMaterials: true, completion: { ok in save1Done = ok })
        XCTAssertTrue(waitUntil { save1Done != nil })
        XCTAssertEqual(save1Done, false, "H31-04: Genuine edit after review must require fresh review before saving")
        XCTAssertFalse(FileManager.default.fileExists(atPath: saveOut.path))

        // Confirming Save Current Version again with NO further edits MUST SUCCEED and write V2!
        var save2Done: Bool?
        store.retrySaveFailedReportSnapshot(failedID, to: saveOut, allowChangedMaterials: true, completion: { ok in save2Done = ok })
        XCTAssertTrue(waitUntil { save2Done != nil })
        XCTAssertEqual(save2Done, true, "H31-04: Confirmed Save Current Version after review must succeed")
        let savedText = try String(contentsOf: saveOut, encoding: .utf8)
        XCTAssertTrue(savedText.contains("LIVE_SAMPLE_V2_EDITED_H31_04"))
    }

    // MARK: - H-05 (P2): Automatic discovery defers while a manual Link Issue verification is in flight

    @MainActor
    func testH31_05_AutomaticDiscoveryDoesNotSupersedePendingManualLinkChoice() async throws {
        let storageURL = isolation.rootDirectory.appendingPathComponent("h05-follow.json")
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "followFeedbackReplies")
        let incident = ErrorFeedback.capture(.renderer, stage: "h31-05", useCachedPreferences: true)
        let session = makeMockURLSession()

        final class AtomicFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.lock(); value = true; lock.unlock() }
            var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let listEntered = AtomicFlag()
        let issueBEntered = AtomicFlag()
        let releaseList = DispatchSemaphore(value: 0)
        let releaseIssueB = DispatchSemaphore(value: 0)
        defer { releaseList.signal(); releaseIssueB.signal() }

        let issueBShouldFail = AtomicFlag()
        Round31HostMockProtocol.setHandler { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues/202") {
                issueBEntered.set()
                _ = releaseIssueB.wait(timeout: .now() + 5.0)
                if issueBShouldFail.isSet {
                    return (404, ["Content-Type": "application/json"], Data("{\"message\":\"Not Found\"}".utf8))
                }
                let body = """
                {"number":202,"title":"Manual Issue B","html_url":"https://github.com/xykong/flux-markdown/issues/202","body":"manual target","user":{"login":"reporter"},"created_at":"2026-12-24T00:00:00Z"}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            if path.hasSuffix("/issues") {
                listEntered.set()
                _ = releaseList.wait(timeout: .now() + 5.0)
                let body = """
                [{"number":101,"title":"Auto Issue A","html_url":"https://github.com/xykong/flux-markdown/issues/101","body":"Incident: \(incident.id.uuidString)","user":{"login":"reporter"},"created_at":"2026-12-24T00:00:00Z","updated_at":"2026-12-24T01:00:00Z"}]
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: isolation.rootDirectory.appendingPathComponent("h05-prefs.plist"), alwaysReload: false),
            localStore: defaults,
            migrateFromAppGroup: false
        )
        prefs.feedbackFollowRepliesEnabled = true
        let controller = FeedbackFollowUpController(
            file: storageURL,
            session: session,
            defaults: defaults,
            attachmentJobsProvider: { [] },
            sharedPreference: prefs
        )
        controller.register(incident)

        // Start automatic refresh (holds on /issues list returning Issue A).
        controller.refresh(force: true)
        let enteredList = await waitUntilAsync(timeout: 3.0) { listEntered.isSet }
        XCTAssertTrue(enteredList, "Precondition: automatic discovery request must reach /issues")

        // While list is in flight, user pastes Issue B (#202) and clicks Link Issue!
        controller.link("https://github.com/xykong/flux-markdown/issues/202", incident: incident.id)
        let enteredB = await waitUntilAsync(timeout: 3.0) { issueBEntered.isSet }
        XCTAssertTrue(enteredB, "Precondition: manual Link Issue B request must reach /issues/202")

        // Let automatic discovery complete FIRST -> MUST defer and NOT link Issue A!
        releaseList.signal()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(controller.state.reports.first(where: { $0.incident == incident.id })?.issue,
                     "H31-05: Automatic discovery must defer while manual Link Issue B is verifying")

        // Now let manual Issue B verification succeed -> Issue B MUST win!
        releaseIssueB.signal()
        let linkedB = await waitUntilAsync(timeout: 3.0) {
            controller.state.reports.first(where: { $0.incident == incident.id })?.issue?.number == 202
        }
        XCTAssertTrue(linkedB, "H31-05: Delayed manual Issue B must link cleanly without being superseded by Issue A")

        // Separate check: when manual lookup FAILS (404), manual failure guidance is still presented!
        let incident2 = ErrorFeedback.capture(.renderer, stage: "h31-05-fail", useCachedPreferences: true)
        controller.register(incident2)
        issueBShouldFail.set()
        releaseIssueB.signal()
        controller.link("https://github.com/xykong/flux-markdown/issues/202", incident: incident2.id)
        let failedPresented = await waitUntilAsync(timeout: 3.0) {
            !controller.verifyingLinkIncidents.contains(incident2.id)
                && controller.scopedFailures[.manualLink(incident2.id)] != nil
        }
        XCTAssertTrue(failedPresented, "H31-05: Failed manual lookup must still present its actionable failure")
    }

    // MARK: - H-06 (P2): Delayed viewer takeover when initial viewer was nil is detected and restored, preserving third-party choices

    func testH31_06_QuickLookRepairRestoresDelayedViewerTakeoverWhenInitialViewerWasNil() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h06-ql-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)
        let ledgerURL = dir.appendingPathComponent("ql-ledger.json")

        let orderSnapshot = QuickLookRegistration.OrderPreferencesSnapshot(
            displayOrder: .valid([QuickLookRegistration.identifier]),
            userHasOrdered: .valid(true)
        )

        // Part A: Initial `.all == A`, `.editor == A`, `.viewer == nil`.
        // First restore pass sees unchanged state; THEN after `qlmanage -r` (before delayed scan),
        // `.viewer` becomes `com.xykong.Markdown` while `.all` & `.editor` stay A!
        var liveViewer: String? = nil
        var viewerRestoreTargets: [String] = []
        let delayedViewerHijackRunner: QuickLookRegistration.Runner = { exe, args in
            if exe.hasSuffix("pluginkit") {
                return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(extURL.path)\n")
            }
            if exe.hasSuffix("qlmanage") && args == ["-r"] {
                // Delayed takeover lands AFTER initial restore pass!
                liveViewer = "com.xykong.Markdown"
            }
            return RegistrationCommandResult(status: 0, output: "")
        }

        let r1 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: delayedViewerHijackRunner,
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: "com.other.A", viewer: liveViewer, editor: "com.other.A")
            },
            setRoleHandlerProvider: { _, role, target in
                if role == .viewer {
                    viewerRestoreTargets.append(target)
                    liveViewer = target
                }
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r1.succeeded, "H31-06: Delayed viewer takeover from nil must be detected and restored cleanly: \(r1.errors)")
        XCTAssertEqual(liveViewer, "com.other.A")
        XCTAssertFalse(viewerRestoreTargets.isEmpty, "H31-06: Fallback setter for A must be invoked for delayed viewer takeover")

        // Part B: If `.viewer` instead became a NEW third-party handler C, repair MUST preserve C!
        var thirdPartyViewer: String? = nil
        var wroteOverThirdParty = false
        let thirdPartyRunner: QuickLookRegistration.Runner = { exe, args in
            if exe.hasSuffix("pluginkit") {
                return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(extURL.path)\n")
            }
            if exe.hasSuffix("qlmanage") && args == ["-r"] {
                thirdPartyViewer = "com.thirdparty.C"
            }
            return RegistrationCommandResult(status: 0, output: "")
        }
        let r2 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: thirdPartyRunner,
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: "com.other.A", viewer: thirdPartyViewer, editor: "com.other.A")
            },
            setRoleHandlerProvider: { _, role, target in
                if role == .viewer {
                    wroteOverThirdParty = true
                    thirdPartyViewer = target
                }
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r2.succeeded, "H31-06: Newly selected third-party viewer C must succeed: \(r2.errors)")
        XCTAssertFalse(wroteOverThirdParty, "H31-06: Repair must NOT overwrite a newly selected third-party viewer")
        XCTAssertEqual(thirdPartyViewer, "com.thirdparty.C")
    }

    // MARK: - H-07 (P2): Successful position jump retires prior failed position notice while preserving independent Find failures, and stale Try Again is a no-op

    @MainActor
    func testH31_07_SuccessfulPositionJumpRetiresPriorFailedPositionNoticeAndGuardsStaleTryAgain() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h07.md")
        try "# Heading\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: docURL)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        coord.setCanonicalFilePathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        // Step 1: First position jump to `#missing` returns `false` -> mounts Find… position notice.
        var navCalls: [DocumentPosition] = []
        var nextNavResult: Result<Any, Error> = .success(false)
        coord.positionNavigatorForTesting = { pos, cb in
            navCalls.append(pos)
            cb(nextNavResult)
        }
        coord.navigateToExplicitPosition(.anchor("missing"), in: webView, for: docURL, canonicalPath: canon, pendingID: nil)
        XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.count, 1)

        // Mount an independent explicit Find failure (no position-jump noticeGroupKey) to verify it survives!
        coord.showFailure(.search, guidance: "Independent Find failure", recoveryTitle: "Find...", recovery: {})
        XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.count, 2)

        // Step 2: Second position jump to `line=1` returns `true` -> retires ONLY the position-jump notice!
        nextNavResult = .success(true)
        coord.navigateToExplicitPosition(.line(1), in: webView, for: docURL, canonicalPath: canon, pendingID: nil)
        let remainingAfterSuccess = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(remainingAfterSuccess.count, 1,
                       "H31-07: Successful position jump must retire prior failed position notice while keeping independent Find failure")
        XCTAssertNil(remainingAfterSuccess.first?.noticeGroupKey)

        // Step 3: Failed/timed-out position jump creates a Try Again notice; after a newer jump succeeds,
        // invoking the old Try Again closure MUST NOT jump back to the stale target!
        nextNavResult = .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
        coord.navigateToExplicitPosition(.anchor("timed-out-old"), in: webView, for: docURL, canonicalPath: canon, pendingID: nil)
        let timedOutNotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.first(where: { $0.noticeGroupKey != nil }))

        // Newer jump supersedes the timed-out attempt.
        nextNavResult = .success(true)
        coord.navigateToExplicitPosition(.line(2), in: webView, for: docURL, canonicalPath: canon, pendingID: nil)
        let callsBeforeStaleRetry = navCalls.count
        timedOutNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(navCalls.count, callsBeforeStaleRetry,
                       "H31-07: Stale Try Again closure must not navigate back to an obsolete target")
    }

    // MARK: - H-08 (P2): Automatic discovery respects excludedIssueOverflow after 65th unlink while explicit manual link remains available

    @MainActor
    func testH31_08_AutomaticDiscoveryRespectsExclusionOverflowAfter65thUnlinkWhileManualLinkStillWorks() async throws {
        let storageURL = isolation.rootDirectory.appendingPathComponent("h08-follow.json")
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "followFeedbackReplies")
        let incident = ErrorFeedback.capture(.renderer, stage: "h31-08", useCachedPreferences: true)

        // Seed state with 65 unlinked Issues in ascending order (1..65) -> #1 is dropped from the
        // 64-entry set and `excludedIssueOverflow` becomes `true`!
        var seed = FeedbackFollowUpState()
        seed.register(incident: incident.id, date: Date().addingTimeInterval(-3600))
        for num in 1...65 {
            let issue = FeedbackIssue(number: num, title: "Issue \(num)", body: "Incident: \(incident.id.uuidString)", author: "reporter", createdAt: Date().addingTimeInterval(-3000))
            try seed.associate(incident: incident.id, candidates: [issue], manual: true, allowExcluded: true, compact: false)
            XCTAssertTrue(seed.unlinkIssue(incident: incident.id, expectedIssueNumber: num))
        }
        XCTAssertEqual(seed.reports.first?.excludedIssueOverflow, true)
        XCTAssertFalse(seed.reports.first?.effectiveExcludedIssueNumbers.contains(1) ?? true)
        try seed.save(to: storageURL)

        var listRequests = 0
        Round31HostMockProtocol.setHandler { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues") {
                listRequests += 1
                // Return dropped Issue #1 with exact matching incident marker!
                let body = """
                [{"number":1,"title":"Dropped Issue 1","html_url":"https://github.com/xykong/flux-markdown/issues/1","body":"Incident: \(incident.id.uuidString)","user":{"login":"reporter"},"created_at":"2026-12-24T00:00:00Z","updated_at":"2026-12-24T01:00:00Z"}]
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            if path.hasSuffix("/issues/1") {
                let body = """
                {"number":1,"title":"Dropped Issue 1","html_url":"https://github.com/xykong/flux-markdown/issues/1","body":"Incident: \(incident.id.uuidString)","user":{"login":"reporter"},"created_at":"2026-12-24T00:00:00Z"}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        // Direct state-level check: `manual: false, bodyAlreadyVerified: true, allowExcluded: false` MUST throw!
        var stateCheck = try FeedbackFollowUpState.load(from: storageURL)
        let droppedIssue = FeedbackIssue(number: 1, title: "Issue 1", body: "", author: "reporter", createdAt: Date())
        XCTAssertThrowsError(try stateCheck.associate(incident: incident.id, candidates: [droppedIssue], manual: false, bodyAlreadyVerified: true, allowExcluded: false),
                             "H31-08: Automatic association with bodyAlreadyVerified must still enforce excludedIssueOverflow")

        // Controller-level check: automatic refresh MUST NOT re-link #1 AND must omit overflowed report from automatic scans!
        let prefs8 = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: isolation.rootDirectory.appendingPathComponent("h08-prefs.plist"), alwaysReload: false),
            localStore: defaults,
            migrateFromAppGroup: false
        )
        prefs8.feedbackFollowRepliesEnabled = true
        let controller = FeedbackFollowUpController(
            file: storageURL,
            session: makeMockURLSession(),
            defaults: defaults,
            attachmentJobsProvider: { [] },
            sharedPreference: prefs8
        )
        controller.refresh(force: true)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(controller.state.reports.first(where: { $0.incident == incident.id })?.issue,
                     "H31-08: Automatic discovery must never re-associate dropped Issue #1 when excludedIssueOverflow is true")
        XCTAssertEqual(listRequests, 0, "H31-08: Overflowed reports must be omitted from automatic discovery scans")

        // Explicit manual linking of #1 MUST STILL SUCCEED!
        controller.link("https://github.com/xykong/flux-markdown/issues/1", incident: incident.id)
        let manuallyLinked = await waitUntilAsync(timeout: 3.0) {
            controller.state.reports.first(where: { $0.incident == incident.id })?.issue?.number == 1
        }
        XCTAssertTrue(manuallyLinked, "H31-08: Explicit manual linking must remain available despite excludedIssueOverflow")
    }

    // MARK: - H-09 (P2): Persisted comment cursor at Int.max or Int.max - 1 loads and refreshes without trapping

    @MainActor
    func testH31_09_MalformedAndNearLimitCommentCursorGenerationsLoadAndRefreshWithoutTrapping() async throws {
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "followFeedbackReplies")

        Round31HostMockProtocol.setHandler { _ in
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        func runGenerationCase(_ generation: Int, label: String) async throws {
            let storageURL = isolation.rootDirectory.appendingPathComponent("h09-\(label).json")
            let incidentID = UUID()
            // Write JSON directly with `scanGeneration` set to `generation`, `nextPage = 2`,
            // and `lastPageLastCommentID` & `overLimit` absent (exact H-09 trigger!).
            let rawJSON = """
            {
              "reports": [
                {
                  "incident": "\(incidentID.uuidString)",
                  "date": 756777600,
                  "issue": {
                    "number": 77,
                    "title": "Linked H31-09",
                    "url": "https://github.com/xykong/flux-markdown/issues/77",
                    "body": "",
                    "author": "reporter",
                    "createdAt": 756777600
                  },
                  "replies": [],
                  "acknowledged": [],
                  "commentCursor": {
                    "sinceISO": "2026-12-24T00:00:00Z",
                    "nextPage": 2,
                    "scanGeneration": \(generation)
                  }
                }
              ]
            }
            """
            try Data(rawJSON.utf8).write(to: storageURL)

            let loaded = try FeedbackFollowUpState.load(from: storageURL)
            XCTAssertEqual(loaded.reports.count, 1, "H31-09 (\(label)): Linked report must be preserved")
            XCTAssertEqual(loaded.reports.first?.issue?.number, 77)
            if generation > FeedbackCommentCursor.maxScanGeneration {
                XCTAssertNil(loaded.reports.first?.commentCursor,
                             "H31-09 (\(label)): Unusable Int.max cursor must be reset to nil on load")
            } else {
                XCTAssertEqual(loaded.reports.first?.commentCursor?.scanGeneration, generation)
            }

            let prefs9 = AppearancePreference(
                sharedStore: SharedPreferenceStore(fileURL: isolation.rootDirectory.appendingPathComponent("h09-prefs-\(label).plist"), alwaysReload: false),
                localStore: defaults,
                migrateFromAppGroup: false
            )
            prefs9.feedbackFollowRepliesEnabled = true
            let controller = FeedbackFollowUpController(
                file: storageURL,
                session: makeMockURLSession(),
                defaults: defaults,
                attachmentJobsProvider: { [] },
                sharedPreference: prefs9
            )
            controller.refresh(force: true)
            let finished = await waitUntilAsync(timeout: 3.0) { !controller.isRefreshingForTesting }
            XCTAssertTrue(finished, "H31-09 (\(label)): Refresh must complete cleanly without trapping")
            XCTAssertEqual(controller.state.reports.first?.issue?.number, 77)
        }

        // Case 1: Exact Int.max (9223372036854775807)
        try await runGenerationCase(Int.max, label: "int-max")
        // Case 2: Immediately below limit (Int.max - 1) -> hits `nextPage > 1 && lastPageLastCommentID == nil` restart!
        try await runGenerationCase(Int.max - 1, label: "int-max-minus-1")
    }
}
