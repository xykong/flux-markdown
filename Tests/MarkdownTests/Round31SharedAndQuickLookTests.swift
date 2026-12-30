import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 31 Wave R31-2 (Quick Look & Shared Core: Q-01..Q-16).
final class Round31SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r31-shared")
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.apply(languageCode: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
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

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.test.r31.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedPreviewController(
        defaults: UserDefaults? = nil,
        store: SharedPreferenceStore? = nil,
        frame: NSRect = NSRect(x: 0, y: 0, width: 900, height: 640)
    ) -> PreviewViewController {
        let d = defaults ?? makeIsolatedDefaults()
        let sharedStore = store ?? SharedPreferenceStore(
            fileURL: isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist"),
            alwaysReload: false
        )
        let prefs = AppearancePreference(sharedStore: sharedStore, localStore: d, migrateFromAppGroup: false)
        let prev = PreviewViewController.defaultAppearancePreferencesProvider
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        let vc = PreviewViewController()
        PreviewViewController.defaultAppearancePreferencesProvider = prev
        vc.appearancePreferences = prefs
        vc.view.frame = frame
        return vc
    }

    // MARK: - Q-01 (P1): Late Find size-check timeout does not clobber a completed reload's `.stable` size

    func testQ31_01_LateUnknownFindSizeTimeoutReevaluatesAgainstCompletedReload() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q01.md")
        try "# Hello Q31-01\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        var searchLaunches = 0
        vc.searchDocumentOutcomeOpener = { _, cb in
            searchLaunches += 1
            cb(.confirmed)
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Trigger a transient refresh failure so previewFileSizeState becomes `.unknown`.
        var failReadOnce = true
        vc.reloadFileReaderForTesting = { url, limit, _, _, _, _, rejectSymlink, _ in
            if failReadOnce {
                failReadOnce = false
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSymlink)
        }
        let failReloadExp = expectation(description: "transient reload fail")
        vc.triggerManualReloadForTesting { _ in failReloadExp.fulfill() }
        wait(for: [failReloadExp], timeout: 5.0)

        // Start Cmd-F while `.unknown` with a stalled metadata probe.
        let enteredProbe = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        vc.fileReadTimeoutIntervalForTesting = 0.25
        vc.searchSizeRecheckForTesting = { _ in
            enteredProbe.signal()
            _ = releaseProbe.wait(timeout: .now() + 5.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(enteredProbe.wait(timeout: .now() + 2.0), .success)

        // Complete a successful reload BEFORE the stalled size probe times out!
        let okReloadExp = expectation(description: "reload succeeds")
        vc.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            okReloadExp.fulfill()
        }
        wait(for: [okReloadExp], timeout: 5.0)

        // When the old probe times out, it MUST re-evaluate against the reloaded `.stable` state
        // and launch Search (NOT overwrite state to `.failed`!).
        XCTAssertTrue(waitUntil(timeout: 3.0) { searchLaunches == 1 },
                      "Q31-01: Late .unknown Find timeout must re-evaluate against the successful reload instead of failing")
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains { $0.failureKind == .search })
    }

    // MARK: - Q-02 (P1): Retrying a materials handoff reuses the single live materials draft/window

    func testQ31_02_RetryingMaterialsHandoffReusesLiveMaterialsDraftWithoutDuplicateWindow() throws {
        let handoffDir = isolation.rootDirectory.appendingPathComponent("q02-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: handoffDir, withIntermediateDirectories: true)

        var presentedDrafts: [IncidentDraft] = []
        ErrorFeedback.materialPresenter = { draft in
            presentedDrafts.append(draft)
        }

        let opID = UUID()
        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        var req = IncidentFeedbackRequest(incident: incident, includeDiagnostics: true, notes: "Q31-02 notes")
        req.materialReview = true
        req.sample = "sample line"
        req.operationID = opID
        let handoff = IncidentFeedbackHandoff(request: req, createdAt: Date())

        let token1 = try handoff.persist(in: handoffDir)
        let url1 = URL(string: "markdownpreview://report-error?handoff=\(token1.uuidString)")!
        XCTAssertTrue(ErrorFeedback.receive(url1, handoffDirectory: handoffDir))
        ErrorFeedback.waitForHandoffReceiveQueueForTesting()
        XCTAssertTrue(waitUntil { presentedDrafts.count == 1 })

        // Simulate user editing notes in the open materials window (held via `presentedDrafts[0]`,
        // NOT in `ErrorFeedback.drafts` or `ErrorFeedback.windows`!).
        let liveFirstDraft = presentedDrafts[0]
        liveFirstDraft.notes = "User unsaved materials edit"
        XCTAssertFalse(ErrorFeedback.hasCachedDraftForTesting(incidentID: liveFirstDraft.incident.id))

        // Deliver a second handoff token with the SAME operationID (simulating broker restart retry).
        let token2 = try handoff.persist(in: handoffDir)
        let url2 = URL(string: "markdownpreview://report-error?handoff=\(token2.uuidString)")!
        XCTAssertTrue(ErrorFeedback.receive(url2, handoffDirectory: handoffDir))
        ErrorFeedback.waitForHandoffReceiveQueueForTesting()
        XCTAssertTrue(waitUntil { presentedDrafts.count == 2 })

        XCTAssertTrue(presentedDrafts[1] === liveFirstDraft,
                      "Q31-02: Duplicate operationID must reuse the exact live materials IncidentDraft")
        XCTAssertEqual(presentedDrafts[1].notes, "User unsaved materials edit")

        // Also verify production wiring (`FeedbackMaterialWindow.show` + `liveMaterialDraftProvider`),
        // where `FeedbackMaterialWindow` isolates its working draft (H31-01) so the weak reference
        // to the original incoming draft is freed while `retained` keeps the live window alive!
        let spillDir = isolation.rootDirectory.appendingPathComponent("q02-spill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        MainActor.assumeIsolated {
            FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        }
        defer {
            MainActor.assumeIsolated {
                for w in FeedbackMaterialWindow.allRetainedForTesting { w.close() }
                FeedbackMaterialWindow.spillDirectoryForTesting = nil
                FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            }
        }
        ErrorFeedback.materialPresenter = { FeedbackMaterialWindow.show($0) }
        ErrorFeedback.liveMaterialDraftProvider = { FeedbackMaterialWindow.liveDraft(for: $0) }
        let opIDProd = UUID()
        let prodIncident = ErrorIncident(kind: .renderer, source: .quicklook)
        var prodReq = IncidentFeedbackRequest(incident: prodIncident, includeDiagnostics: true, notes: "Q31-02 prod notes")
        prodReq.materialReview = true
        prodReq.sample = "prod initial sample"
        prodReq.operationID = opIDProd
        let prodHandoff = IncidentFeedbackHandoff(request: prodReq, createdAt: Date())

        let prodTok1 = try prodHandoff.persist(in: handoffDir)
        XCTAssertTrue(ErrorFeedback.receive(URL(string: "markdownpreview://report-error?handoff=\(prodTok1.uuidString)")!, handoffDirectory: handoffDir))
        ErrorFeedback.waitForHandoffReceiveQueueForTesting()
        XCTAssertTrue(waitUntil { MainActor.assumeIsolated { FeedbackMaterialWindow.retainedCountForTesting == 1 } })

        let firstWin: FeedbackMaterialWindow = try MainActor.assumeIsolated {
            let win = try XCTUnwrap(FeedbackMaterialWindow.allRetainedForTesting.first)
            win.setSourceTextForTesting("prod unsaved user edit")
            return win
        }

        // Deliver a second handoff token with the SAME operationID -> MUST reuse `firstWin` without spawning a second window!
        let prodTok2 = try prodHandoff.persist(in: handoffDir)
        XCTAssertTrue(ErrorFeedback.receive(URL(string: "markdownpreview://report-error?handoff=\(prodTok2.uuidString)")!, handoffDirectory: handoffDir))
        ErrorFeedback.waitForHandoffReceiveQueueForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        MainActor.assumeIsolated {
            XCTAssertEqual(FeedbackMaterialWindow.retainedCountForTesting, 1,
                           "Q31-02 + H31-01: Production materials retry must NOT open a duplicate window")
            XCTAssertTrue(FeedbackMaterialWindow.allRetainedForTesting.first === firstWin)
            XCTAssertEqual(firstWin.editorTextForTesting, "prod unsaved user edit",
                           "Q31-02 + H31-01: Production materials retry must preserve live unsaved edits")
        }
    }

    // MARK: - Q-03 (P2): Rebuilding WebView clears expired activeSearchSizeRecheckToken and coalesce key

    func testQ31_03_WebViewRebuildClearsExpiredSearchSizeRecheckAndAllowsSubsequentFind() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q03.md")
        try "# Hello Q31-03\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        var searchLaunches = 0
        vc.searchDocumentOutcomeOpener = { _, cb in
            searchLaunches += 1
            cb(.confirmed)
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Make size `.unknown` via a failed reload.
        var failOnce = true
        vc.reloadFileReaderForTesting = { url, limit, _, _, _, _, rejectSymlink, _ in
            if failOnce {
                failOnce = false
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSymlink)
        }
        let failExp = expectation(description: "fail reload")
        vc.triggerManualReloadForTesting { _ in failExp.fulfill() }
        wait(for: [failExp], timeout: 5.0)

        // Start a non-Follow Find size check and hold it while renderer terminates and rebuilds!
        let probeStarted = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        var allowNextProbeFast = false
        vc.searchSizeRecheckForTesting = { _ in
            if !allowNextProbeFast {
                probeStarted.signal()
                _ = releaseProbe.wait(timeout: .now() + 5.0)
            }
            return 256
        }
        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(probeStarted.wait(timeout: .now() + 2.0), .success)

        // Simulate renderer termination -> manual Reload rebuilds WebView via cleanupWebView()!
        vc.webViewWebContentProcessDidTerminate(vc.webView!)
        allowNextProbeFast = true
        let rebuildExp = expectation(description: "rebuild reload")
        vc.triggerManualReloadForTesting { _ in rebuildExp.fulfill() }
        vc.deliverRendererReadyHandshakeForTesting()
        wait(for: [rebuildExp], timeout: 5.0)
        releaseProbe.signal()

        // Identical Cmd-F after rebuild MUST NOT be dropped by a stale coalesce key / recheck token!
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { searchLaunches == 1 },
                      "Q31-03: Subsequent Cmd-F after WebView rebuild must not be suppressed by expired size-recheck markers")
    }

    // MARK: - Q-04 (P2): Timed-out image scans obey bounded physical cap across reloads

    func testQ31_04_TimedOutImageScansRespectBoundedPhysicalWorkerCapAcrossReloads() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q04.md")
        try "# Q04\n![img](missing.png)\n".write(to: doc, atomically: true, encoding: .utf8)

        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = 1
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = 1

        let vc = makeIsolatedPreviewController()
        vc.imageAnalysisTimeoutIntervalForTesting = 0.08
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let countLock = NSLock()
        var startedScans = 0
        vc.imageAnalysisRunnerForTesting = { url, _, _ in
            countLock.lock()
            startedScans += 1
            countLock.unlock()
            entered.signal()
            _ = release.wait(timeout: .now() + 5.0)
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: url.deletingLastPathComponent(),
                prefixAliases: []
            )
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        // Wait for text-only fallback render to commit after 80ms timeout.
        XCTAssertTrue(waitUntil(timeout: 3.0) { vc.hasCommittedUsableRenderForTesting })

        // Force 3 additional reloads while the original physical scan is STILL blocked!
        for _ in 0..<3 {
            let relExp = expectation(description: "fallback reload")
            vc.triggerManualReloadForTesting { outcome in
                XCTAssertEqual(outcome, .succeeded)
                relExp.fulfill()
            }
            wait(for: [relExp], timeout: 3.0)
        }

        countLock.lock()
        let totalStarted = startedScans
        countLock.unlock()
        XCTAssertEqual(totalStarted, 1, "Q31-04: Blocked image scan must cap physical workers instead of spawning new scans per reload")
        XCTAssertEqual(PreviewViewController.activePhysicalImageAnalysesCountForTesting, 1)

        // Release blocked scan -> physical slot returns cleanly to 0!
        release.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { PreviewViewController.activePhysicalImageAnalysesCountForTesting == 0 })

        // Verify healthy overlapping reload waits for the finishing scan and succeeds without a spurious `.images` timeout!
        let healthyDoc = isolation.rootDirectory.appendingPathComponent("q04-healthy.md")
        try "# Healthy Q04\n![img](missing.png)\n".write(to: healthyDoc, atomically: true, encoding: .utf8)
        let vc2 = makeIsolatedPreviewController()
        vc2.imageAnalysisTimeoutIntervalForTesting = 1.5
        vc2.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc2.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }
        let scan1Entered = DispatchSemaphore(value: 0)
        let releaseScan1 = DispatchSemaphore(value: 0)
        defer { releaseScan1.signal() }
        let hLock = NSLock()
        var healthyScans = 0
        vc2.imageAnalysisRunnerForTesting = { url, _, _ in
            hLock.lock()
            healthyScans += 1
            let isFirst = (healthyScans == 1)
            hLock.unlock()
            if isFirst {
                scan1Entered.signal()
                _ = releaseScan1.wait(timeout: .now() + 5.0)
            }
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: url.deletingLastPathComponent(),
                prefixAliases: []
            )
        }
        let prep2 = expectation(description: "healthy prep")
        vc2.preparePreviewOfFile(at: healthyDoc) { _ in prep2.fulfill() }
        wait(for: [prep2], timeout: 5.0)
        vc2.webView?.stopLoading()
        vc2.deliverRendererReadyHandshakeForTesting()
        XCTAssertEqual(scan1Entered.wait(timeout: .now() + 2.0), .success)

        // Start an overlapping manual reload while healthy Scan #1 is still running (NOT timed out), then let Scan #1 finish!
        let reload2 = expectation(description: "overlapping healthy reload")
        vc2.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            reload2.fulfill()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            releaseScan1.signal()
        }
        wait(for: [reload2], timeout: 3.0)
        hLock.lock(); let totalHealthy = healthyScans; hLock.unlock()
        XCTAssertEqual(totalHealthy, 2, "Healthy overlapping reload must wait for finishing scan and execute its own scan")
        XCTAssertFalse(vc2.currentAllNoticesForTesting().contains { $0.failureKind == .images },
                       "Healthy overlapping reload must NOT emit a spurious ETIMEDOUT image notice")
    }

    // MARK: - Q-05 (P2): Saving a diagram from paused Follow preflights fresh size and offers Copy PNG if >32 MiB

    func testQ31_05_DiagramSavePreflightRejectsPausedFollowOversizedGrowthAndOffersCopyPNG() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q05.md")
        try "# Diagram doc\n".write(to: doc, atomically: true, encoding: .utf8)

        let bridge = DiagramExportBridge()
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let webView = WKWebView(frame: hostView.bounds)
        hostView.addSubview(webView)

        var hostOpened = false
        bridge.openForReadingWithOutcome = { _, cb in
            hostOpened = true
            cb(.confirmed)
        }
        var replies: [String] = []
        bridge.replyObserver = { _, _, status in replies.append(status) }

        let req = DiagramExportRequest(
            id: "1",
            generation: UUID().uuidString,
            action: "png",
            svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\"><rect width=\"20\" height=\"20\"/></svg>"
        )
        bridge.handleRequest(
            req,
            webView: webView,
            generation: req.generation,
            fileURL: doc,
            quickLook: true,
            canOpenInHostApp: true,
            preflightOpenForReading: { _, finish in
                finish(.oversized)
            },
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )

        XCTAssertFalse(hostOpened, "Q31-05: Diagram save must NOT launch host app when preflight detects growth past 32 MiB")
        XCTAssertEqual(replies, ["acknowledged", "failed"])
        let notices = hostView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertTrue(notices.contains { $0.failureKind == .previewLimitBeyondApp && $0.primaryRecoveryTitleForTesting == ErrorFeedback.text("Copy PNG") },
                      "Q31-05: Oversized preflight must offer local Copy PNG recovery")
    }

    // MARK: - Q-06 (P2): Successful preview refresh preserves unresolved open-document / preflight-size notices

    func testQ31_06_PreviewRefreshPreservesUnresolvedOpenDocumentAndPreflightSizeNotices() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q06.md")
        try "# Initial Q06\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // 1. Verify unresolved `open-document` notice survives preview reload.
        let openInc = ErrorFeedback.capture(.fileRead, phase: .failed, stage: "open-document", useCachedPreferences: true)
        IncidentNotice.attachDocumentHandoffFailure(to: vc.view, incident: openInc, fileURL: doc, isOversized: false, unconfirmed: false)

        try "# Updated Q06 (1)\n".write(to: doc, atomically: true, encoding: .utf8)
        let relExp1 = expectation(description: "reload 1")
        vc.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            relExp1.fulfill()
        }
        wait(for: [relExp1], timeout: 5.0)
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "open-document" },
                      "Q31-06: Preview refresh must preserve unresolved open-document notice")

        // 2. Verify unresolved `preflight-size` notice ALSO survives preview reload.
        let preflightInc = ErrorFeedback.capture(.fileRead, phase: .failed, stage: "preflight-size", useCachedPreferences: true)
        _ = IncidentNotice.attach(to: vc.view, incident: preflightInc, guidance: "Size check failed", recoveryTitle: "Try Again", recovery: {}, preserveOtherKinds: true)

        try "# Updated Q06 (2)\n".write(to: doc, atomically: true, encoding: .utf8)
        let relExp2 = expectation(description: "reload 2")
        vc.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            relExp2.fulfill()
        }
        wait(for: [relExp2], timeout: 5.0)
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "preflight-size" },
                      "Q31-06: Preview refresh must preserve unresolved preflight-size notice")
    }

    // MARK: - Q-07 (P2): Deferred replacement read preserves queued image warning for still-visible page

    func testQ31_07_DeferredReplacementReadPreservesQueuedImageWarningUntilCommit() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q07.md")
        try "# Visible Page\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        var holdSecondRender = false
        var heldRenderCallback: ((Result<Any, Error>) -> Void)?
        vc.asyncScriptRunnerForTesting = { _, cb in
            if holdSecondRender {
                heldRenderCallback = cb
            } else {
                cb(.success(["status": ["status": "completed"]]))
            }
        }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Mount a higher-priority notice, then trigger an image failure on the displayed generation -> queues deferred image incident!
        let higherInc = ErrorFeedback.capture(.previewLimit, stage: "limit-test", useCachedPreferences: true)
        let higherNotice = IncidentNotice.attach(to: vc.view, incident: higherInc, guidance: "Truncated", recoveryTitle: "Open", recovery: {})
        vc.simulateImageReadFailureForTesting(generation: vc.activeImageResourceGenerationForTesting)
        XCTAssertTrue(vc.hasPendingDeferredImageIncidentForTesting,
                      "Precondition: image incident must be queued behind higher-priority notice")
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains { $0.failureKind == .images },
                       "Precondition: image notice is queued behind higher-priority notice")

        // Now edit the file and start a replacement read whose render stays uncommitted (selection deferred)!
        holdSecondRender = true
        try "# Replacement Page\n".write(to: doc, atomically: true, encoding: .utf8)
        vc.triggerManualReloadForTesting()
        XCTAssertTrue(waitUntil { heldRenderCallback != nil })
        XCTAssertTrue(vc.hasPendingDeferredImageIncidentForTesting,
                      "Q31-07: Deferred replacement read must keep queued image incident until commit")

        // Dismiss the higher-priority notice while the old page is STILL displayed -> queued image warning MUST appear!
        higherNotice.removeFromSuperview()
        XCTAssertTrue(waitUntil(timeout: 2.0) { vc.currentAllNoticesForTesting().contains { $0.failureKind == .images } },
                      "Q31-07: Dismissing higher-priority notice during uncommitted replacement must surface queued image warning")

        // Clean up held render callback
        heldRenderCallback?(.success(["status": ["status": "completed"]]))
    }

    // MARK: - Q-08 (P2): Document picker rejects exact 20 MiB document that overflows with manifest.json while preserving prior selection

    func testQ31_08_DocumentPickerRejectsOversizedPackageWithManifestAndKeepsPriorSelection() throws {
        let exactLimitFile = isolation.rootDirectory.appendingPathComponent("exact-20mib.md")
        // Create an exact 20 MiB ASCII payload (readable by FeedbackReproduction.document, but
        // exceeds FeedbackReproduction.inputLimit once manifest.json is added!).
        let exact20MiB = String(repeating: "a", count: FeedbackReproduction.inputLimit)
        try Data(exact20MiB.utf8).write(to: exactLimitFile)

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = false
        draft.includeDocument = true
        draft.materialContext = FeedbackMaterialContext.captured(document: "# Prior Usable Doc\n", url: nil, first: nil, last: nil)

        let panel = IncidentReportWindow(draft: draft)
        openedWindows.append(panel)
        panel.window?.isReleasedWhenClosed = false
        XCTAssertTrue(waitUntil(timeout: 5.0) { !panel.isPreparingForTesting })
        let priorZip = draft.attachmentURL
        XCTAssertNotNil(priorZip)

        panel.applyChosenDocumentAsyncForTesting(exactLimitFile)
        XCTAssertTrue(waitUntil(timeout: 10.0) { !panel.isReplacingDocumentForTesting && !panel.isPreparingForTesting })

        // Prior usable selection MUST remain active and status MUST report the 20 MB limit!
        XCTAssertEqual(draft.materialContext?.document, "# Prior Usable Doc\n",
                       "Q31-08: Rejecting an over-budget replacement must preserve the prior usable document")
        XCTAssertTrue(draft.includeDocument)
        XCTAssertTrue(panel.statusTextForTesting.contains("20 MB"),
                      "Q31-08: Status must report the 20 MB limit, got: \(panel.statusTextForTesting)")
    }

    // MARK: - Q-09 (P2): Escaped-notes metadata overflow does not offer Continue Without Fragment or discard excerpt

    func testQ31_09_EscapedNotesMetadataOverflowKeepsSampleAndDoesNotOfferContinueWithoutFragment() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(
            document: "# Doc\nBody\n",
            sample: "EXCERPT_MUST_SURVIVE_Q31_09",
            originalURL: nil,
            provenance: "captured",
            displayName: "doc.md"
        )
        draft.includeDocument = true
        // 4,000 ASCII ESC bytes = 4,000 UTF-8 bytes (<= 8,000), but JSON-escaping each `\u001b`
        // expands to 6 bytes -> 24,000 bytes in request metadata alone (> 16,384 byte limit)!
        draft.notes = String(repeating: "\u{001B}", count: 4000)
        XCTAssertLessThanOrEqual(draft.notes.utf8.count, 8000)

        XCTAssertFalse(ErrorFeedback.canResolvePayloadOverflowByDroppingSample(draft, transport: .hostDocumentReview),
                       "Q31-09: Removing sample cannot shrink metadata-only overflow in hostDocumentReview")
        XCTAssertFalse(ErrorFeedback.canResolvePayloadOverflowByDroppingSample(draft, transport: .hostMaterials),
                       "Q31-09: Removing sample cannot shrink notes that alone exceed 16 KB")
        XCTAssertEqual(
            ErrorFeedback.quickLookFeedbackRequestLimitViolation(draft, review: true, materialReview: false),
            .encodedPayloadExceeded
        )

        ErrorFeedback.report(draft, review: true)
        let panel = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(panel)
        panel.window?.isReleasedWhenClosed = false

        XCTAssertEqual(draft.materialContext?.sample, "EXCERPT_MUST_SURVIVE_Q31_09",
                       "Q31-09: Excerpt must remain intact when metadata alone overflows")
        XCTAssertTrue(panel.isHostHandoffRetryButtonHiddenForTesting,
                      "Q31-09: Continue Without Fragment must NOT be offered when dropping sample cannot make the request fit")
    }

    // MARK: - Q-10 (P2): Quick Look Report and Review use distinct transport pending keys and do not suppress each other

    func testQ31_10_QuickLookReportAndReviewDoNotSuppressEachOther() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = { false }

        var sentTransports: [ErrorFeedback.QuickLookFeedbackTransport] = []
        var completions: [(SearchLaunchOutcome) -> Void] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, finish in
            sentTransports.append(transport)
            completions.append(finish)
        }

        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        let draft = IncidentDraft(incident)

        // Start Report This Problem (.directGitHub) and leave it pending.
        ErrorFeedback.report(draft, review: false)
        XCTAssertEqual(sentTransports, [.directGitHub])

        // Duplicate Report click while pending still coalesces!
        ErrorFeedback.report(draft, review: false)
        XCTAssertEqual(sentTransports, [.directGitHub])

        // Distinct Review Feedback click MUST NOT be suppressed by pending directGitHub!
        ErrorFeedback.report(draft, review: true)
        XCTAssertEqual(sentTransports, [.directGitHub, .hostReview],
                       "Q31-10: Quick Look Review Feedback must not be silently dropped while Report This Problem is pending")

        // Settle both cleanly
        for cb in completions { cb(.confirmed) }
    }

    // MARK: - Q-11 (P2): Replacement Quick Look editor receives late report failure from closed earlier editor

    func testQ31_11_ReplacementQuickLookEditorReceivesLateReportFailure() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = { false }

        var capturedDirectFinish: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, finish in
            if transport == .directGitHub {
                capturedDirectFinish = finish
            } else {
                finish(.failed)
            }
        }

        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        let draft = IncidentDraft(incident)

        // Start direct report from an editor whose handler declines delivery (simulating closed editor).
        ErrorFeedback.report(draft, review: false, onDeliveryFailureHandled: { _, _ in false })
        XCTAssertNotNil(capturedDirectFinish)

        // Open replacement Quick Look fallback editor via failed My Feedback handoff for the SAME incident!
        ErrorFeedback.openFollowUp(incident)
        let replacement = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(replacement)
        replacement.window?.isReleasedWhenClosed = false
        XCTAssertFalse(replacement.isBrowserLaunchFailedForTesting)

        // Now deliver the late failure from the closed earlier report -> replacement MUST receive it!
        capturedDirectFinish?(.failed)
        XCTAssertTrue(replacement.isBrowserLaunchFailedForTesting,
                      "Q31-11: Live replacement Quick Look editor must receive late browser-launch failure")
    }

    // MARK: - Q-12 (P2): Late preference refresh after timeout applies cached dark theme on poll

    func testQ31_12_LatePreferenceRefreshAfterTimeoutAppliesCachedDarkTheme() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q12.md")
        try "# Theme Q12\n".write(to: doc, atomically: true, encoding: .utf8)

        let prefsFile = isolation.rootDirectory.appendingPathComponent("q12-prefs.plist")
        let store = SharedPreferenceStore(fileURL: prefsFile, alwaysReload: false)
        // Seed initial light cache, then write dark externally on disk and update cache (simulating late read completing after 2s timeout).
        store.set("light", forKey: "preferredAppearanceMode")
        store.synchronize()

        let vc = makeIsolatedPreviewController(store: store)
        var evaluatedJS: [String] = []
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { js, cb in
            evaluatedJS.append(js)
            cb(true, nil)
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })
        XCTAssertEqual(vc.effectiveAppearanceModeForTesting, .light)

        // Simulate late disk refresh updating SharedPreferenceStore cache to "dark" WITHOUT firing
        // AppearancePreference's timed-out callback!
        let externalStore = SharedPreferenceStore(fileURL: prefsFile, alwaysReload: false)
        externalStore.set("dark", forKey: "preferredAppearanceMode")
        externalStore.synchronize()
        let refreshExp = expectation(description: "cache updated")
        store.refreshAsyncWithRevision(timeout: 2.0) { _, _, _, _ in refreshExp.fulfill() }
        wait(for: [refreshExp], timeout: 3.0)

        // Unchanged poll reconciles cached preferences -> MUST update effectiveAppearanceMode to .dark!
        vc.triggerPollForChangesForTesting()
        XCTAssertEqual(vc.effectiveAppearanceModeForTesting, .dark,
                       "Q31-12: Reconciling cached snapshot after timed-out cold read must update appearance mode to dark")
    }

    // MARK: - Q-13 (P3): Confirmed font-only update updates settings for FUTURE incidents while keeping earlier incidents immutable

    func testQ31_13_FontOnlyUpdateUpdatesFutureIncidentsWhileKeepingEarlierIncidentImmutable() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q13.md")
        try "# Font Q13\n".write(to: doc, atomically: true, encoding: .utf8)

        let prefsFile = isolation.rootDirectory.appendingPathComponent("q13-prefs.plist")
        let store = SharedPreferenceStore(fileURL: prefsFile, alwaysReload: false)
        store.set(14.0, forKey: "baseFontSize")
        store.synchronize()

        let vc = makeIsolatedPreviewController(store: store)
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Record incident #1 BEFORE font change -> reports baseFontSize 14.
        let scopeGen = vc.currentFeedbackScopeForTesting
        XCTAssertTrue(vc.receiveErrorFeedbackForTesting([
            "action": "record", "kind": "math", "generation": scopeGen, "id": "101"
        ]))
        let beforeInc = ErrorFeedback.store.incidents.last(where: { $0.kind == .math })
        XCTAssertEqual(beforeInc?.settings["baseFontSize"], "14")

        // Change baseFontSize externally to 18 and reconcile cached preferences -> in-place setFontSize(18) succeeds!
        let ext = SharedPreferenceStore(fileURL: prefsFile, alwaysReload: false)
        ext.set(18.0, forKey: "baseFontSize")
        ext.synchronize()
        let refExp = expectation(description: "refresh cache")
        store.refreshAsyncWithRevision(timeout: 2.0) { _, _, _, _ in refExp.fulfill() }
        wait(for: [refExp], timeout: 3.0)
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil { vc.lastSubmittedRenderingPreferencesForTesting?.fontSize == 18.0 })

        // Record incident #2 AFTER font change -> reports baseFontSize 18 while #1 stays 14!
        XCTAssertTrue(vc.receiveErrorFeedbackForTesting([
            "action": "record", "kind": "mermaid", "generation": scopeGen, "id": "102"
        ]))
        let afterInc = ErrorFeedback.store.incidents.last(where: { $0.kind == .mermaid })
        XCTAssertEqual(afterInc?.settings["baseFontSize"], "18",
                       "Q31-13: New incident after confirmed font-only update must report updated font size")
        XCTAssertEqual(beforeInc?.settings["baseFontSize"], "14",
                       "Q31-13: Earlier incident must remain immutable")
    }

    // MARK: - Q-14 (P3): Selection-deferred diagnostics retain preview's session theme override

    func testQ31_14_SelectionDeferredIncidentRetainsSessionThemeOverride() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q14.md")
        try "# Initial Q14\n".write(to: doc, atomically: true, encoding: .utf8)

        let prefsFile = isolation.rootDirectory.appendingPathComponent("q14-prefs.plist")
        let store = SharedPreferenceStore(fileURL: prefsFile, alwaysReload: false)
        store.set("system", forKey: "preferredAppearanceMode")

        let vc = makeIsolatedPreviewController(store: store)
        var holdReplacement = false
        vc.asyncScriptRunnerForTesting = { _, cb in
            if !holdReplacement {
                cb(.success(["status": ["status": "completed"]]))
            }
        }
        vc.evalScriptRunnerForTesting = { js, cb in
            if js.contains("quickLookFollowStatus") {
                cb(["active": false, "paused": false, "selected": true, "copying": false], nil)
            } else if js.contains("cancelPendingRender") {
                cb(["cancelled": true, "committed": false], nil)
            } else {
                cb(true, nil)
            }
        }
        vc.renderTimeoutIntervalForTesting = 0.05
        vc.maxSelectionDeferralCyclesForTesting = 1

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Switch session theme from system -> light -> dark!
        vc.toggleThemeForTesting() // light
        vc.toggleThemeForTesting() // dark
        XCTAssertEqual(vc.effectiveAppearanceModeForTesting, .dark)

        // Trigger selection-deferred update and wait for `selection-deferred` notice!
        holdReplacement = true
        try "# Changed Q14\n".write(to: doc, atomically: true, encoding: .utf8)
        vc.triggerManualReloadForTesting()

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "selection-deferred" }
        })
        let deferredNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.incidentForTesting.stage == "selection-deferred" })
        XCTAssertEqual(deferredNotice.incidentForTesting.settings["preferredAppearanceMode"], "dark",
                       "Q31-14: selection-deferred incident must report the preview's session dark theme, not saved system")
    }

    // MARK: - Q-15 (P3): Zero-origin window with pending observed bytes shows pending-bytes status and hides once caught up

    func testQ31_15_ZeroOriginWindowWithObservedPendingBytesShowsStatusAndHidesWhenCaughtUp() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q15.md")
        try "Line 1\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let initialRev = try PreviewFileReader.revision(at: doc)
        var returnPending = true
        vc.prepareFileReaderForTesting = { _, _, _ in
            let text = "Line 1\n"
            let len = UInt64(text.utf8.count)
            return PreviewFileReader.Snapshot(
                content: text,
                isTruncated: false,
                revision: initialRev,
                startByte: 0,
                startLine: 0,
                tailCheckpoint: nil,
                prefixScanBounded: false,
                hasIncompleteTrailingSequence: false,
                changedDuringRead: false,
                observedPostReadSize: returnPending ? (len + 32) : len
            )
        }

        let prepExp = expectation(description: "prepare with pending bytes")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        XCTAssertFalse(vc.isTruncationNoticeHiddenForTesting,
                       "Q31-15: Zero-origin window with observedPostReadSize > displayedEndByte must show pending-bytes status")

        // Now deliver caught-up reload -> status hides cleanly!
        returnPending = false
        let updatedText = "Line 1\nLine 2 appended!\n"
        try updatedText.write(to: doc, atomically: true, encoding: .utf8)
        let rev2 = try PreviewFileReader.revision(at: doc)
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            let len = UInt64(updatedText.utf8.count)
            return PreviewFileReader.Snapshot(
                content: updatedText,
                isTruncated: false,
                revision: rev2,
                startByte: 0,
                startLine: 0,
                tailCheckpoint: nil,
                prefixScanBounded: false,
                hasIncompleteTrailingSequence: false,
                changedDuringRead: false,
                observedPostReadSize: len
            )
        }
        let relExp = expectation(description: "caught up reload")
        vc.triggerManualReloadForTesting { _ in relExp.fulfill() }
        wait(for: [relExp], timeout: 5.0)
        XCTAssertTrue(vc.isTruncationNoticeHiddenForTesting,
                      "Q31-15: Pending-bytes status must hide once zero-origin window catches up")
    }

    // MARK: - Q-16 (P3): ShortcutProbe scanner counts AX error on the node that exhausts the deadline

    func testQ31_16_ShortcutProbeCountsAXErrorOnNodeThatExhaustsDeadline() {
        var deadlineHit = false
        let report = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 16,
            maxDepth: 4,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { deadlineHit },
            checkFocus: { .unchanged },
            inspectNode: { _, _ in
                // Simulate an AX read failing right as the deadline expires on this node.
                deadlineHit = true
                return QuickLookShortcutProbeScanner.NodeResult(
                    children: [1, 2],
                    axErrorOccurred: true
                )
            },
            authenticatePID: { _ in (false, "", false) }
        )

        XCTAssertTrue(report.truncatedByDeadline)
        XCTAssertTrue(report.incompleteScan)
        XCTAssertEqual(report.axErrorCount, 1,
                       "Q31-16: AX error on the node that exhausted the deadline must be counted in axErrorCount")
        XCTAssertEqual(report.visitedNodes, 1,
                       "Q31-16: No additional children may be processed after deadline expiry")
        XCTAssertEqual(report.status, "inconclusive-scan")
        XCTAssertEqual(report.exitCode, 5)
    }
}
