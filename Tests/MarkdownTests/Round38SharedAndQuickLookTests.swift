import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class QS38AttachmentURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> (Int, Data))?

    static func setHandler(_ handler: ((URLRequest) -> (Int, Data))?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> (Int, Data))? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let (code, data) = handler?(request) ?? (404, Data())
        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: code,
            httpVersion: nil,
            headerFields: [:]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 38 Wave R38-2 (Quick Look Extension, XPC Broker,
/// ShortcutProbe & Shared Core: QS-01..QS-12).
final class Round38SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r38-shared")
        QS38AttachmentURLProtocol.setHandler(nil)
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        ReadingJourneyStore.onSynchronousPathResolveForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        QS38AttachmentURLProtocol.setHandler(nil)
        for win in openedWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        ReadingJourneyStore.onSynchronousPathResolveForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedController(sharedStore: SharedPreferenceStore? = nil) -> (PreviewViewController, AppearancePreference, SharedPreferenceStore) {
        let suite = "com.xykong.Markdown.test.r38.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let store = sharedStore ?? SharedPreferenceStore(
            fileURL: isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist"),
            alwaysReload: false
        )
        let prefs = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)
        let prev = PreviewViewController.defaultAppearancePreferencesProvider
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        let controller = PreviewViewController()
        PreviewViewController.defaultAppearancePreferencesProvider = prev
        controller.loadView()
        controller.viewDidLoad()
        return (controller, prefs, store)
    }

    private func makeStubAttachmentClient() -> FeedbackAttachmentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QS38AttachmentURLProtocol.self]
        return FeedbackAttachmentClient(configuration: config)
    }

    // MARK: - QS-01 (P0): Failed PDF replacement preserves displaced concurrent save when rollback & recovery move both fail

    func testQS01_FailedPDFReplacementPreservesDisplacedSaveWhenRollbackAndPreserveMoveFail() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs01", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("report.pdf")
        let staging = dir.appendingPathComponent(".flux-pdf-staging.pdf")
        let originalA = Data("%PDF-1.4 ORIGINAL-A".utf8)
        let concurrentB = Data("%PDF-1.4 CONCURRENT-INDEPENDENT-SAVE-B".utf8)
        let exportedPDF = Data("%PDF-1.4 NEW-EXPORTED-PDF".utf8)

        try originalA.write(to: dest)
        let approvedRev = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: dest))
        try exportedPDF.write(to: staging)

        // Inject concurrent save B right before RENAME_SWAP, and force BOTH rollback swap-back
        // AND preservation move to fail while cleanup itself would succeed if called!
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { dst in
            try? concurrentB.write(to: dst, options: .atomic)
        }
        PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in
            errno = EIO
            return -1
        }
        PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in
            return false
        }

        var cleanupRemovedURLs: [URL] = []
        let cleanupLock = NSLock()
        PDFPrintOperationRunner.removeStagingItemForTesting = { url in
            cleanupLock.withLock { cleanupRemovedURLs.append(url) }
            try? FileManager.default.removeItem(at: url)
        }

        let dummyOp = NSPrintOperation(view: NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100)))
        var runnerOutcome: Bool?
        let runner = PDFPrintOperationRunner(
            stagingURL: staging,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "qs01.io"),
            arbiter: PDFPublicationArbiter(),
            destinationExpectation: .replaceExisting(approvedRev),
            beginCommit: { true },
            completion: { ok in runnerOutcome = ok }
        )
        runner.printOperationDidRun(dummyOp, success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil(timeout: 5.0) { runnerOutcome != nil })
        XCTAssertEqual(runnerOutcome, false, "QS-01: Conflicting replacement must report failure")
        XCTAssertTrue(
            cleanupLock.withLock { cleanupRemovedURLs.isEmpty },
            "QS-01: PDF cleanup hook must NEVER delete staging when it holds displaced save B"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path), "QS-01: Displaced save B must survive on disk")
        XCTAssertEqual(try Data(contentsOf: staging), concurrentB, "QS-01: Displaced save B must survive byte-for-byte")

        // Positive control: an ordinary failed export (mustNotExist conflict before swap) STILL cleans up staging!
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        let staging2 = dir.appendingPathComponent(".flux-pdf-ordinary-fail.pdf")
        try exportedPDF.write(to: staging2)
        var outcome2: Bool?
        let runner2 = PDFPrintOperationRunner(
            stagingURL: staging2,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "qs01.io2"),
            arbiter: PDFPublicationArbiter(),
            destinationExpectation: .mustNotExist,
            beginCommit: { true },
            completion: { ok in outcome2 = ok }
        )
        runner2.printOperationDidRun(dummyOp, success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil(timeout: 5.0) { outcome2 != nil })
        XCTAssertEqual(outcome2, false)
        XCTAssertTrue(
            cleanupLock.withLock { cleanupRemovedURLs.contains(staging2) },
            "QS-01: Ordinary failed export must still clean up its own staging file"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging2.path))
    }

    // MARK: - QS-02 (P1): Disabling diagnostics updates untouched default notes in editor, copy, GitHub URL, review, and Quick Look handoff

    func testQS02_DisablingDiagnosticsRemovesGeneratedAppVersionAcrossWindowReviewAndHandoff() throws {
        let uniqueVersion = "9.88.7777"
        let inc = ErrorIncident(
            kind: .mermaid,
            source: .app,
            environment: ["appVersion": uniqueVersion],
            stage: "render-markdown"
        )
        let draft = IncidentDraft(inc)
        draft.prepareDefaultContent()
        XCTAssertTrue(draft.notes.contains(uniqueVersion))

        // 1. Open report window, toggle diagnostics OFF without editing notes -> editor, Copy Report,
        // and prefilled GitHub URL must all omit the app version!
        var openedURL: URL?
        var copiedPayloads: [String] = []
        let win = IncidentReportWindow(draft: draft)
        win.openFeedback = { d in
            openedURL = d.incident.feedbackURL(
                includeDiagnostics: d.includeDiagnostics,
                notes: d.notes,
                attachment: d.effectiveUploadedAttachmentURL,
                attachmentReference: d.effectiveUploadedAttachmentReference,
                customDiagnostics: d.customDiagnostics
            )
        }
        win.copyToPasteboard = { text in
            copiedPayloads.append(text)
            return true
        }
        openedWindows.append(win)
        win.setIncludeDiagnosticsForTesting(false)
        XCTAssertFalse(win.notesTextForTesting.contains(uniqueVersion), "QS-02: Editor text must drop generated App version when diagnostics toggled off")

        win.clickCopyReportForTesting()
        XCTAssertEqual(copiedPayloads.count, 1)
        XCTAssertFalse(copiedPayloads[0].contains(uniqueVersion), "QS-02: Copied report must not contain App version after opt-out")

        win.triggerContinueForTesting()
        let url1 = try XCTUnwrap(openedURL)
        let body1 = URLComponents(url: url1, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertFalse(body1.contains(uniqueVersion), "QS-02: Prefilled GitHub URL body must not contain App version after opt-out")

        // Toggling back ON restores App version since notes stayed untouched default summary!
        win.setIncludeDiagnosticsForTesting(true)
        XCTAssertTrue(win.notesTextForTesting.contains(uniqueVersion), "QS-02: Toggling back ON should restore generated App version on untouched summary")

        // 2. Untouched alert review preserves the auto-generated marker so disabling diagnostics still drops version.
        let inc2 = ErrorIncident(
            kind: .mermaid,
            source: .app,
            environment: ["appVersion": uniqueVersion],
            stage: "render-markdown"
        )
        let draft2 = IncidentDraft(inc2)
        draft2.prepareDefaultContent()
        let controls = IncidentFeedbackControls(draft: draft2)
        controls.applyReviewedNotesForTesting(draft2.notes) // untouched Done
        XCTAssertTrue(draft2.isUsingAutoGeneratedDefaultNotes)
        draft2.includeDiagnostics = false
        XCTAssertFalse(draft2.notes.contains(uniqueVersion), "QS-02: Untouched review must keep auto-generated marker")

        // 3. Edited and explicitly cleared notes remain untouched across toggles!
        draft2.restoreNotes("")
        draft2.includeDiagnostics = true
        XCTAssertEqual(draft2.notes, "", "QS-02: Explicitly cleared empty notes must remain empty")
        draft2.restoreNotes("Custom user text")
        draft2.includeDiagnostics = false
        XCTAssertEqual(draft2.notes, "Custom user text", "QS-02: Custom user notes must stay intact")

        // 4. Quick Look handoff preserves the auto-generated marker across serialization & host receive!
        let handoffDir = isolation.rootDirectory.appendingPathComponent("qs02-handoff", isDirectory: true)
        try FileManager.default.createDirectory(at: handoffDir, withIntermediateDirectories: true)
        let qlInc = ErrorIncident(
            kind: .mermaid,
            source: .quicklook,
            environment: ["appVersion": uniqueVersion],
            stage: "render-markdown"
        )
        let qlDraft = IncidentDraft(qlInc)
        qlDraft.prepareDefaultContent()
        var req = IncidentFeedbackRequest(incident: qlDraft.incident, includeDiagnostics: true, notes: qlDraft.notes)
        req.review = true
        req.notesAreAutoGeneratedDefault = qlDraft.isUsingAutoGeneratedDefaultNotes ? true : nil
        let token = try IncidentFeedbackHandoff(request: req, createdAt: Date()).persist(in: handoffDir)
        let handoffURL = IncidentFeedbackHandoff.hostURL(for: token)

        var receivedDraft: IncidentDraft?
        XCTAssertTrue(ErrorFeedback.receive(handoffURL, handoffDirectory: handoffDir, reportHandler: { d, _ in
            receivedDraft = d
        }))
        XCTAssertTrue(waitUntil(timeout: 3.0) { receivedDraft != nil })
        let hostDraft = try XCTUnwrap(receivedDraft)
        XCTAssertTrue(hostDraft.notes.contains(uniqueVersion))
        hostDraft.includeDiagnostics = false
        XCTAssertFalse(hostDraft.notes.contains(uniqueVersion), "QS-02: Quick Look handoff must preserve auto-generated marker on untouched summary")
    }

    // MARK: - QS-03 (P1): Receipt-less uploaded journal loads as unconfirmed and retires cleanly on Delete

    func testQS03_ReceiptlessUploadedJobLoadsAsUnconfirmedAndRetiresWithoutRetryLoop() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs03-att", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = dir

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "load-renderer")
        let key = String(repeating: "a", count: 64)
        let zipBytes = Data("PK\u{03}\u{04}qs03-zip-fixture".utf8)
        let zipSHA = FeedbackAttachmentClient.digest(zipBytes)
        let folder = dir.appendingPathComponent(inc.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try zipBytes.write(to: folder.appendingPathComponent("attachment.zip"))
        try "sample doc".write(to: folder.appendingPathComponent("document.txt"), atomically: true, encoding: .utf8)

        let inconsistentJob = FeedbackAttachmentJob(
            incident: inc,
            notes: "test",
            includeDiagnostics: true,
            document: "",
            displayName: "doc.md",
            fingerprint: String(repeating: "b", count: 64),
            key: key,
            receipt: nil,
            sharePublic: false,
            opened: false,
            linked: false,
            created: Date(timeIntervalSince1970: 1_700_000_000),
            zipSHA256: zipSHA,
            zipSize: zipBytes.count,
            uploadState: .uploaded,
            revision: 1,
            lastAttemptAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try PrivateFileWriter.writeAtomic(try JSONEncoder().encode(inconsistentJob), to: folder.appendingPathComponent("job.json"))

        let loaded = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(inc.id))
        XCTAssertEqual(loaded.effectiveUploadState, .uncertain, "QS-03: Receipt-less .uploaded must load as .uncertain")
        XCTAssertEqual(loaded.statusLabelKey, "Upload unconfirmed")

        // Persisting `.uploaded` without a receipt via CAS must be rejected!
        do {
            _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: inc.id, expectedKey: key) { cur in
                cur.receipt = nil
                cur.uploadState = .uploaded
                return true
            }
            XCTFail("QS-03: Persisting .uploaded without a receipt must fail validation")
        } catch FeedbackAttachmentError.invalid {
            // Expected
        }

        // Stub client returning 404 on lookup: first Delete records pending deletion (NOT `.busy` loop!),
        // second Delete after grace period retires cleanly as `.absentOnServerDiscarded`!
        QS38AttachmentURLProtocol.setHandler { _ in (404, Data()) }
        let client = makeStubAttachmentClient()
        let firstOutcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: inc.id,
            expectedKey: key,
            client: client,
            now: { Date(timeIntervalSince1970: 1_700_010_000) }
        )
        XCTAssertEqual(firstOutcome, .pendingConfirmation, "QS-03: First 404 Delete must persist pendingConfirmation, not loop into busy")
        let afterFirst = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(inc.id))
        XCTAssertNotNil(afterFirst.uncertainDeletionRequestedAt)
        XCTAssertEqual(afterFirst.effectiveUploadState, .uncertain)

        let secondOutcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: inc.id,
            expectedKey: key,
            client: client,
            now: { Date(timeIntervalSince1970: 1_700_010_000) }
        )
        XCTAssertEqual(secondOutcome, .absentOnServerDiscarded, "QS-03: Second Delete after grace period must retire cleanly")
        XCTAssertNil(try FeedbackAttachmentJob.loadMetadataIfPresent(inc.id))
    }

    // MARK: - QS-04 (P2): Search never accepts a superseded size result when retry budget is exhausted

    func testQS04_SearchRejectsSupersededSmallSizeResultWhenRetryBudgetExhaustedInAllThreeBranches() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs04", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("growing.md")
        try "# Small initially\n".write(to: file, atomically: true, encoding: .utf8)
        let oversized = UInt64(BoundedFileReader.documentLimit) + 1_048_576

        // Branch 1: Paused Follow
        do {
            let (vc, _, _) = makeIsolatedController()
            vc.setWebViewLoadedForTesting(true)
            vc.currentURL = file
            vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)
            vc.maxSearchSizeRecheckAttemptsForTesting = 0

            var launches = 0
            vc.searchDocumentOutcomeOpener = { _, cb in launches += 1; cb(.confirmed) }
            let probeStarted = DispatchSemaphore(value: 0)
            let releaseProbe = DispatchSemaphore(value: 0)
            defer { releaseProbe.signal() }
            vc.searchSizeRecheckForTesting = { _ in
                probeStarted.signal()
                _ = releaseProbe.wait(timeout: .now() + 5.0)
                return 1024
            }

            vc.triggerSearchRequestForTesting()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + 3.0), .success)
            vc.recordObservedFileSizeForTesting(oversized)
            releaseProbe.signal()

            XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isSearchSizeRecheckInFlightForTesting })
            XCTAssertEqual(launches, 0, "QS-04 (paused Follow): Must NOT launch host Search using superseded 1024-byte result")
            XCTAssertEqual(vc.previewFileSizeForTesting, oversized, "QS-04 (paused Follow): Newer 33 MiB observation must survive")
            vc.viewWillDisappear()
        }

        // Branch 2: Unknown/failed size
        do {
            let (vc, _, _) = makeIsolatedController()
            vc.setWebViewLoadedForTesting(true)
            vc.currentURL = file
            vc.setPreviewFileSizeStateFailedForTesting()
            vc.maxSearchSizeRecheckAttemptsForTesting = 0

            var launches = 0
            vc.searchDocumentOutcomeOpener = { _, cb in launches += 1; cb(.confirmed) }
            let probeStarted = DispatchSemaphore(value: 0)
            let releaseProbe = DispatchSemaphore(value: 0)
            defer { releaseProbe.signal() }
            vc.searchSizeRecheckForTesting = { _ in
                probeStarted.signal()
                _ = releaseProbe.wait(timeout: .now() + 5.0)
                return 512
            }

            vc.triggerSearchRequestForTesting()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + 3.0), .success)
            vc.recordObservedFileSizeForTesting(oversized)
            releaseProbe.signal()

            XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isSearchSizeRecheckInFlightForTesting })
            XCTAssertEqual(launches, 0, "QS-04 (unknown size): Must NOT launch host Search using superseded 512-byte result")
            XCTAssertEqual(vc.previewFileSizeForTesting, oversized, "QS-04 (unknown size): Newer 33 MiB observation must survive")
            vc.viewWillDisappear()
        }

        // Branch 3: Unstable with suppressed content reload failure
        do {
            let (vc, _, _) = makeIsolatedController()
            vc.setWebViewLoadedForTesting(true)
            vc.currentURL = file
            vc.setPreviewFileSizeStateForTesting(
                size: 4096,
                unstable: true,
                suppressedRevision: PreviewFileRevision.syntheticForTesting(size: 4096)
            )
            vc.maxSearchSizeRecheckAttemptsForTesting = 0

            var launches = 0
            vc.searchDocumentOutcomeOpener = { _, cb in launches += 1; cb(.confirmed) }
            let probeStarted = DispatchSemaphore(value: 0)
            let releaseProbe = DispatchSemaphore(value: 0)
            defer { releaseProbe.signal() }
            vc.searchSizeRecheckForTesting = { _ in
                probeStarted.signal()
                _ = releaseProbe.wait(timeout: .now() + 5.0)
                return 256
            }

            vc.triggerSearchRequestForTesting()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + 3.0), .success)
            vc.recordObservedFileSizeForTesting(oversized)
            releaseProbe.signal()

            XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isSearchSizeRecheckInFlightForTesting })
            XCTAssertEqual(launches, 0, "QS-04 (suppressed reload): Must NOT launch host Search using superseded 256-byte result")
            XCTAssertEqual(vc.previewFileSizeForTesting, oversized, "QS-04 (suppressed reload): Newer 33 MiB observation must survive")
            vc.viewWillDisappear()
        }
    }

    // MARK: - QS-05 (P2): Deferred preference change does not flush a non-Follow redraw or clear linesWaiting while paused

    func testQS05_DeferredPreferenceChangeWhileFollowPausesRetainsLinesWaitingWithoutExtraRender() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs05", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("tail.md")
        try "# Line 1\n".write(to: file, atomically: true, encoding: .utf8)

        let (vc, prefs, store) = makeIsolatedController()
        vc.setWebViewLoadedForTesting(true)

        var pendingRenderCallback: ((Result<Any, Error>) -> Void)?
        var renderCallCount = 0
        vc.asyncScriptRunnerForTesting = { _, cb in
            renderCallCount += 1
            if renderCallCount == 1 {
                cb(.success(["status": ["status": "completed"]]))
            } else {
                pendingRenderCallback = cb
            }
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting && renderCallCount == 1 })

        // Enable Follow and kick off an automatic tail update held in `pendingRenderCallback`.
        vc.setFollowPausedForTesting(enabled: true, paused: false, linesWaiting: false)
        try "# Line 1\nLine 2\n".write(to: file, atomically: true, encoding: .utf8)
        vc.triggerAutoPollReloadForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { pendingRenderCallback != nil && renderCallCount == 2 })

        // While automatic tail render is in flight, deliver a refreshed non-font preference snapshot
        // so `pendingPreferenceReRenderNeeded` becomes true!
        store.set(false, forKey: "enableMermaid")
        _ = store.synchronize()
        vc.triggerReconcileRefreshedPreferencesForTesting(store.cachedSnapshot(), revision: 99)

        // Now complete the in-flight automatic tail render with `pausedWhileWaiting: true`!
        let cb = try XCTUnwrap(pendingRenderCallback)
        pendingRenderCallback = nil
        cb(.success(["result": ["pausedWhileWaiting": true]]))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        XCTAssertEqual(renderCallCount, 2, "QS-05: Paused Follow must NOT immediately flush a full preference redraw")
        XCTAssertTrue(vc.isFollowLinesWaitingForTesting, "QS-05: linesWaiting flag must remain set after pausedWhileWaiting")
        XCTAssertTrue(vc.isFollowPausedForTesting, "QS-05: Follow must remain paused")
        _ = prefs
        vc.viewWillDisappear()
    }

    // MARK: - QS-06 (P2): Stale reading-position callback never resolves the next file synchronously on main

    func testQS06_StaleReadingPositionCallbackDoesNotResolveNextFileOnMainThread() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        let prepA = expectation(description: "prepA")
        vc.preparePreviewOfFile(at: fileA) { _ in prepA.fulfill() }
        wait(for: [prepA], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })
        let genA = vc.currentFeedbackScopeForTesting

        // Start preparing B while holding B's metadataLookup off-main so currentURL == B and canonicalPath == nil!
        let lookupStateLock = NSLock()
        var lookupEntered = false
        let releaseLookup = DispatchSemaphore(value: 0)
        defer { releaseLookup.signal() }
        vc.metadataLookupForTesting = { url in
            lookupStateLock.withLock { lookupEntered = true }
            _ = releaseLookup.wait(timeout: .now() + 5.0)
            return (false, url.resolvingSymlinksInPath().path)
        }

        let prepB = expectation(description: "prepB")
        vc.preparePreviewOfFile(at: fileB) { _ in prepB.fulfill() }
        XCTAssertTrue(waitUntil(timeout: 3.0) { lookupStateLock.withLock { lookupEntered } })

        var syncPathResolveCount = 0
        ReadingJourneyStore.onSynchronousPathResolveForTesting = { _ in
            if Thread.isMainThread { syncPathResolveCount += 1 }
        }

        // Deliver a stale readingJourney save callback from A AND a current-gen callback before B's lookup finishes!
        let staleBody: [String: Any] = [
            "action": "save",
            "generation": genA,
            "documentId": ReadingJourneyStore.documentID(canonicalPath: fileA.resolvingSymlinksInPath().path),
            "state": ["scrollY": 120.0, "zoom": 1.0, "progress": 0.5]
        ]
        ReadingJourneyBridge.handleBody(
            staleBody,
            webView: nil,
            url: fileB,
            canonicalPath: nil,
            generation: vc.currentFeedbackScopeForTesting,
            allowNavigation: false,
            allowSave: true,
            allowSynchronousPathResolution: false
        )
        let earlyCurrentBody: [String: Any] = [
            "action": "save",
            "generation": vc.currentFeedbackScopeForTesting,
            "documentId": ReadingJourneyStore.documentID(canonicalPath: fileB.resolvingSymlinksInPath().path),
            "state": ["scrollY": 120.0, "zoom": 1.0, "progress": 0.5]
        ]
        ReadingJourneyBridge.handleBody(
            earlyCurrentBody,
            webView: nil,
            url: fileB,
            canonicalPath: nil,
            generation: vc.currentFeedbackScopeForTesting,
            allowNavigation: false,
            allowSave: true,
            allowSynchronousPathResolution: false
        )
        XCTAssertEqual(syncPathResolveCount, 0, "QS-06: ReadingJourneyBridge must NEVER resolve file B synchronously on the main thread")

        releaseLookup.signal()
        wait(for: [prepB], timeout: 5.0)
        vc.viewWillDisappear()
    }

    // MARK: - QS-07 (P2): Diagram fallback does not resurrect a dismissed file-size notice on compact resize

    func testQS07_DiagramFallbackDoesNotResurrectDismissedFileSizeNoticeOnCompactResize() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs07", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bigFile = dir.appendingPathComponent("huge.md")
        try "# Big\n".write(to: bigFile, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        vc.setWebViewLoadedForTesting(true)
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let beyondAppBytes = UInt64(BoundedFileReader.documentLimit) + 2_097_152
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Big\n",
                isTruncated: true,
                revision: PreviewFileRevision.syntheticForTesting(size: beyondAppBytes)
            )
        }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        let prep = expectation(description: "prep")
        vc.preparePreviewOfFile(at: bigFile) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Dismiss the file-size notice.
        let fileSizeNotice = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.first {
            $0.failureKind == .previewLimitBeyondApp && $0.noticeGroupKey != "diagram-export"
        })
        fileSizeNotice.triggerCloseForTesting()
        XCTAssertTrue(vc.view.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.noticeGroupKey != "diagram-export" }.isEmpty)

        // Mount a diagram-export fallback notice that shares `.previewLimitBeyondApp` with Copy PNG action.
        let diagramIncident = ErrorIncident(kind: .previewLimitBeyondApp, source: .quicklook, stage: "export-diagram")
        let diagramNotice = IncidentNotice(
            draft: IncidentDraft(diagramIncident),
            recoveryTitle: "Copy PNG",
            recovery: {},
            noticeGroupKey: "diagram-export"
        )
        vc.view.addSubview(diagramNotice)

        // Resize into compact mode -> MUST preserve Copy PNG and MUST NOT resurrect dismissed file-size notice!
        vc.triggerCompactModeLimitRefreshForTesting()

        let remainingNotices = vc.view.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(remainingNotices.count, 1, "QS-07: Only the diagram-export fallback notice should be mounted")
        XCTAssertEqual(remainingNotices.first?.noticeGroupKey, "diagram-export")
        XCTAssertEqual(remainingNotices.first?.primaryRecoveryTitleForTesting, "Copy PNG")
        vc.viewWillDisappear()
    }

    // MARK: - QS-08 (P2): Async preference save does not hold cache queue across slow directory probe or probe disk on failure capture

    func testQS08_AsyncPreferenceSaveDoesNotBlockCacheReadsEditsOrRefreshTimeoutDuringSlowDirProbe() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs08", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let suite = "com.xykong.Markdown.test.qs08.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let prefs = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)

        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        store.directoryWritabilityProbeForTesting = { _ in
            probeEntered.signal()
            _ = releaseProbe.wait(timeout: .now() + 5.0)
            return false
        }

        store.set("dark", forKey: "appearanceMode")
        var saveResult: Bool?
        store.synchronizeAsync(timeout: 5.0) { ok in saveResult = ok }
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 3.0), .success)

        // While the directory writability probe is blocked on ioQueue:
        // 1. Cached read completes immediately!
        let snap = store.cachedSnapshot()
        XCTAssertEqual(snap["appearanceMode"] as? String, "dark")
        // 2. A fresh write completes immediately!
        store.set(true, forKey: "enableMermaid")
        XCTAssertEqual(store.cachedSnapshot()["enableMermaid"] as? Bool, true)
        // 3. A fast async refresh completes immediately (without stalling behind ioQueue's directory probe)!
        var fastRefreshDone = false
        store.refreshAsyncWithRevision(timeout: 1.0) { _, _, _, timedOut in
            XCTAssertFalse(timedOut)
            fastRefreshDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 1.0) { fastRefreshDone }, "QS-08: Fast refresh must complete while dir probe is blocked")

        // 4. Even when disk refresh itself stalls, its timeout callback fires on time without hanging behind cache queue!
        let releaseSlowRead = DispatchSemaphore(value: 0)
        defer { releaseSlowRead.signal() }
        store.diskDataReaderForTesting = { _ in
            _ = releaseSlowRead.wait(timeout: .now() + 5.0)
            return Data()
        }
        var refreshTimedOut = false
        store.refreshAsyncWithRevision(timeout: 0.08) { _, _, _, timedOut in
            refreshTimedOut = timedOut
        }
        XCTAssertTrue(waitUntil(timeout: 1.0) { refreshTimedOut }, "QS-08: Slow refresh timeout must complete on time while dir probe is blocked")
        releaseSlowRead.signal()

        // Release probe -> save fails (probe returned false) and dirty writes remain pending!
        releaseProbe.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { saveResult != nil })
        XCTAssertEqual(saveResult, false)
        XCTAssertTrue(store.hasPendingDirtyWrites, "QS-08: Dirty edits must be retained after failed save")

        // Verify failure capture on AppearancePreference uses cached preferences without blocking main thread.
        prefs.recordSyncFailureForTesting()
        XCTAssertNotNil(prefs.lastSaveFailureIncident)
        XCTAssertEqual(prefs.lastSaveFailureIncident?.stage, "preference-save")
    }

    // MARK: - QS-09 (P2): Attachment deletion does not mistake unreadable local metadata for absence

    func testQS09_AttachmentDeletionDoesNotMistakeUnreadableRecordForAbsence() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs09-att", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = dir

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "load-renderer")
        let key = String(repeating: "c", count: 64)
        let zipBytes = Data("PK\u{03}\u{04}qs09-zip".utf8)
        let zipSHA = FeedbackAttachmentClient.digest(zipBytes)
        let folder = dir.appendingPathComponent(inc.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try zipBytes.write(to: folder.appendingPathComponent("attachment.zip"))
        try "sample".write(to: folder.appendingPathComponent("document.txt"), atomically: true, encoding: .utf8)

        let receipt = FeedbackAttachmentReceipt(
            id: String(repeating: "d", count: 64),
            url: URL(string: "https://t.xykong.cc/feedback/files/\(String(repeating: "d", count: 64)).zip"),
            size: zipBytes.count,
            sha256: zipSHA,
            delete_token: String(repeating: "f", count: 64),
            expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
            visibility: "private"
        )
        let job = FeedbackAttachmentJob(
            incident: inc,
            notes: "test",
            includeDiagnostics: true,
            document: "",
            displayName: "doc.md",
            fingerprint: String(repeating: "e", count: 64),
            key: key,
            receipt: receipt,
            sharePublic: false,
            opened: false,
            linked: false,
            created: Date(),
            zipSHA256: zipSHA,
            zipSize: zipBytes.count,
            uploadState: .uploaded,
            revision: 1
        )
        let metaFile = folder.appendingPathComponent("job.json")
        try PrivateFileWriter.writeAtomic(try JSONEncoder().encode(job), to: metaFile)

        // When client.delete(receipt) runs, simulate another process making job.json unreadable!
        QS38AttachmentURLProtocol.setHandler { req in
            if req.httpMethod == "DELETE" {
                try? Data("{corrupt-unreadable-json".utf8).write(to: metaFile, options: .atomic)
                return (200, Data())
            }
            return (404, Data())
        }
        let client = makeStubAttachmentClient()
        do {
            let outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
                incident: inc.id,
                expectedKey: key,
                client: client
            )
            XCTFail("QS-09: Unreadable local metadata after CAS miss must throw, NOT return \(outcome)")
        } catch {
            // Expected error propagated instead of claiming absence/serverRevoked!
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: metaFile.path), "QS-09: Newer/unreadable local record must remain preserved")
    }

    // MARK: - QS-10 (P2): Unchanged session never rolls back newer same-page follow-up scan progress

    func testQS10_UnchangedSessionPreservesNewerSamePageCommentAndDiscoveryProgress() throws {
        let id1 = UUID()
        let id2 = UUID()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let issue1 = FeedbackIssue(
            number: 101,
            title: "Issue 101",
            body: "Incident: \(id1.uuidString)",
            author: "reporter",
            createdAt: now
        )
        let reply77 = FeedbackReply(id: 77, author: "maintainer", body: "Fixed", createdAt: now)

        // Baseline loaded by session A: page 4, gen 2, overLimit=false, no pending boundary check.
        let baseCommentCursor = FeedbackCommentCursor(
            sinceISO: "2026-12-01T00:00:00Z",
            nextPage: 4,
            scanGeneration: 2,
            overLimit: false,
            pendingBoundaryCheckPage: nil,
            pendingBoundaryCheckExpectedID: nil
        )
        let baseDiscovery = FeedbackDiscoveryProgress(
            sinceISO: "2026-12-01T00:00:00Z",
            nextPage: 3,
            overLimit: false,
            firstIssueNumber: 50,
            firstIssueUpdatedAt: "2026-12-01T01:00:00Z",
            scanGeneration: 2,
            pendingBoundaryPage: nil
        )

        // Disk was updated by session B at the SAME page/gen with overLimit=true and pending boundary check!
        var diskCommentCursor = baseCommentCursor
        diskCommentCursor.overLimit = true
        diskCommentCursor.pendingBoundaryCheckPage = 4
        diskCommentCursor.pendingBoundaryCheckExpectedID = 999

        var diskDiscovery = baseDiscovery
        diskDiscovery.overLimit = true
        diskDiscovery.pendingBoundaryPage = 3
        diskDiscovery.pendingBoundaryLastIssueNumber = 42

        var diskState = FeedbackFollowUpState()
        diskState.register(incident: id1, date: now)
        try diskState.associate(incident: id1, candidates: [issue1])
        diskState.merge(number: 101, replies: [reply77])
        diskState.updateCommentCursor(incident: id1, issueNumber: 101, cursor: diskCommentCursor)
        diskState.register(incident: id2, date: now)
        diskState.updateDiscoveryProgress(incident: id2, progress: diskDiscovery)

        // Session A still holds unchanged baseline cursors and merges an unrelated acknowledgement on id1!
        var localState = FeedbackFollowUpState()
        localState.register(incident: id1, date: now)
        try localState.associate(incident: id1, candidates: [issue1])
        localState.merge(number: 101, replies: [reply77])
        localState.updateCommentCursor(incident: id1, issueNumber: 101, cursor: baseCommentCursor)
        if let unread = localState.unread.first {
            _ = localState.activate(unread, open: { _ in true })
        }
        localState.register(incident: id2, date: now)
        localState.updateDiscoveryProgress(incident: id2, progress: baseDiscovery)

        try diskState.mergeAtomicDelta(
            from: localState,
            loadedFromDisk: [id1, id2],
            untracked: [],
            loadedPrimariesFromDisk: [id1: 101],
            loadedCommentCursorsFromDisk: [id1: baseCommentCursor],
            loadedDiscoveryProgressFromDisk: [id2: baseDiscovery]
        )

        let merged1 = try XCTUnwrap(diskState.reports.first(where: { $0.incident == id1 }))
        XCTAssertTrue(merged1.acknowledged.contains(77))
        XCTAssertEqual(merged1.commentCursor?.overLimit, true, "QS-10: Unchanged session must preserve disk overLimit=true")
        XCTAssertEqual(merged1.commentCursor?.pendingBoundaryCheckPage, 4, "QS-10: Unchanged session must preserve disk pendingBoundaryCheckPage")

        let merged2 = try XCTUnwrap(diskState.reports.first(where: { $0.incident == id2 }))
        XCTAssertEqual(merged2.discoveryProgress?.overLimit, true, "QS-10: Unchanged session must preserve disk discovery overLimit=true")
        XCTAssertEqual(merged2.discoveryProgress?.pendingBoundaryPage, 3, "QS-10: Unchanged session must preserve disk discovery pendingBoundaryPage")

        // Verify newer scan generation still advances cleanly!
        var gen3Cursor = baseCommentCursor
        gen3Cursor.scanGeneration = 3
        gen3Cursor.nextPage = 1
        var newerLocal = diskState
        newerLocal.updateCommentCursor(incident: id1, issueNumber: 101, cursor: gen3Cursor)
        try diskState.mergeAtomicDelta(
            from: newerLocal,
            loadedFromDisk: [id1, id2],
            untracked: [],
            loadedPrimariesFromDisk: [id1: 101],
            loadedCommentCursorsFromDisk: [id1: diskCommentCursor],
            loadedDiscoveryProgressFromDisk: [id2: diskDiscovery]
        )
        XCTAssertEqual(diskState.reports.first(where: { $0.incident == id1 })?.commentCursor?.effectiveScanGeneration, 3)
    }

    // MARK: - QS-11 (P3): Per-incident bookkeeping stays bounded and rejects stale handoff callbacks

    func testQS11_PerIncidentBookkeepingStaysBoundedAndRejectsDelayedStaleCallbacks() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.confirmPrepareMaterialsForTesting = { true }

        // Drive 150 distinct incidents through edit revisions and Quick Look follow-up handoffs.
        var lastRev: UInt64 = 0
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in
            finish(.confirmed)
        }
        for _ in 0..<150 {
            let inc = ErrorIncident(kind: .renderer, source: .quicklook, stage: "load-renderer")
            let nextRev = ErrorFeedback.nextEditRevision(for: inc.id)
            XCTAssertGreaterThan(nextRev, lastRev)
            lastRev = nextRev
            ErrorFeedback.openFollowUp(inc)
        }
        XCTAssertEqual(
            ErrorFeedback.hostHandoffAttemptCountForTesting,
            0,
            "QS-11: Completed handoff tokens must be pruned so map stays bounded to in-flight attempts"
        )

        // Deliver a delayed older callback AFTER a newer attempt completed -> must NOT reopen fallback or corrupt state!
        let raceInc = ErrorIncident(kind: .renderer, source: .quicklook, stage: "load-renderer")
        var capturedCallbacks: [(SearchLaunchOutcome) -> Void] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in
            capturedCallbacks.append(finish)
        }
        ErrorFeedback.openFollowUp(raceInc) // attempt 1 (held)
        ErrorFeedback.openFollowUp(raceInc) // attempt 2 (supersedes 1)
        XCTAssertEqual(capturedCallbacks.count, 2)
        XCTAssertEqual(ErrorFeedback.hostHandoffAttemptCountForTesting, 1)

        // Complete attempt 2 -> prunes key.
        capturedCallbacks[1](.confirmed)
        XCTAssertEqual(ErrorFeedback.hostHandoffAttemptCountForTesting, 0)
        // Now deliver delayed failure for attempt 1 -> MUST be ignored!
        capturedCallbacks[0](.failed)
        XCTAssertNil(ErrorFeedback.windowForTesting(incidentID: raceInc.id), "QS-11: Delayed older failure must stay ignored after newer attempt pruned key")
    }

    // MARK: - QS-12 (P3): Documented Quick Look read & image limits match implementation constants

    func testQS12_DocumentedQuickLookLimitsMatchImplementationConstants() throws {
        XCTAssertEqual(MarkdownPreviewPolicy.previewLimit, 2 * 1024 * 1024)
        XCTAssertEqual(PreviewFileReader.previewLimit, 500 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxImageCount, 32)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxImageBytes, 8 * 1024 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxTotalBytes, 8 * 1024 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.hostApp.maxImageCount, 256)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.hostApp.maxImageBytes, 32 * 1024 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.hostApp.maxTotalBytes, 256 * 1024 * 1024)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let arch = try String(contentsOf: repoRoot.appendingPathComponent("docs/dev/ARCHITECTURE.md"), encoding: .utf8)
        let images = try String(contentsOf: repoRoot.appendingPathComponent("docs/features/IMAGES.md"), encoding: .utf8)
        let compat = try String(contentsOf: repoRoot.appendingPathComponent("docs/dev/BUILD_COMPATIBILITY.md"), encoding: .utf8)
        XCTAssertTrue(arch.contains("8 MiB"), "QS-12: ARCHITECTURE.md must document Quick Look 8 MiB image budget")
        XCTAssertTrue(arch.contains("500 KiB"), "QS-12: ARCHITECTURE.md must document Quick Look 500 KiB TSV limit")
        XCTAssertTrue(arch.contains("256 MiB"), "QS-12: ARCHITECTURE.md must document Host App 256 MiB total image budget")
        XCTAssertTrue(images.contains("8 MiB"), "QS-12: IMAGES.md must document Quick Look 8 MiB per-image limit")
        XCTAssertTrue(images.contains("2 MiB"), "QS-12: IMAGES.md must document Quick Look 2 MiB Markdown limit")
        XCTAssertTrue(compat.contains("2,097,152"), "QS-12: BUILD_COMPATIBILITY.md must document exact Markdown read limit")
        XCTAssertTrue(compat.contains("512,000"), "QS-12: BUILD_COMPATIBILITY.md must document exact TSV read limit")
    }
}
