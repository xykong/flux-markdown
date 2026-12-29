import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 32 Wave R32-2 (Quick Look & Shared Core: Q-01..Q-09).
final class Round32SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r32-shared")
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
        let suite = "com.xykong.Markdown.test.r32.\(UUID().uuidString)"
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

    // MARK: - Q-01 (P1): Concurrent Open in FluxMarkdown and diagram Save PNG share probe without dropping either callback

    func testQ32_01_ConcurrentOpenReadingAndDiagramPreflightBothDeliverAndClearPendingState() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q32-01.md")
        try "# Q32-01\n[rel](other.md)\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Pause Follow so BOTH Open in FluxMarkdown and Diagram Save run size preflight.
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: true)

        // Order A: Open in FluxMarkdown starts FIRST, then Diagram Save attaches to the SAME physical probe!
        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        let probeCountLock = NSLock()
        var physicalProbes = 0
        vc.readingLimitRecheckForTesting = { _ in
            probeCountLock.lock(); physicalProbes += 1; probeCountLock.unlock()
            probeEntered.signal()
            _ = releaseProbe.wait(timeout: .now() + 5.0)
            return 1024
        }

        var openCalls = 0
        vc.readingDocumentOutcomeOpener = { _, cb in
            openCalls += 1
            cb(.confirmed)
        }

        vc.triggerOpenInAppFromLinkFailureForTesting()
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(vc.hasActiveReadingLimitRecheckForTesting)

        var diagramOutcome: DiagramOpenPreflightOutcome?
        vc.triggerPreflightDiagramOpenForTesting { outcome in
            diagramOutcome = outcome
        }

        releaseProbe.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { openCalls == 1 && diagramOutcome != nil },
                      "Q32-01: Both open-reading and diagram preflight must receive the shared probe result")
        if case .allowHost = diagramOutcome {
            // expected
        } else {
            XCTFail("Expected .allowHost for diagram preflight, got \(String(describing: diagramOutcome))")
        }
        XCTAssertFalse(vc.hasActiveReadingLimitRecheckForTesting,
                       "Q32-01: Open-reading pending recheck token must be cleared cleanly")
        probeCountLock.lock(); let probesA = physicalProbes; probeCountLock.unlock()
        XCTAssertEqual(probesA, 1, "Q32-01: Both concurrent callers must coalesce onto one physical probe")

        // Order B: Diagram Save starts FIRST, then Open in FluxMarkdown attaches while stalled -> BOTH time out cleanly!
        vc.fileReadTimeoutIntervalForTesting = 0.12
        let stalledEntered = DispatchSemaphore(value: 0)
        let releaseStalled = DispatchSemaphore(value: 0)
        defer { releaseStalled.signal() }
        vc.readingLimitRecheckForTesting = { _ in
            stalledEntered.signal()
            _ = releaseStalled.wait(timeout: .now() + 5.0)
            return 1024
        }
        var diagramTimedOut = false
        vc.triggerPreflightDiagramOpenForTesting { outcome in
            if case .failed = outcome { diagramTimedOut = true }
        }
        XCTAssertEqual(stalledEntered.wait(timeout: .now() + 2.0), .success)
        vc.triggerOpenInAppFromLinkFailureForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { diagramTimedOut && !vc.hasActiveReadingLimitRecheckForTesting },
                      "Q32-01: Stalled shared probe must time out BOTH diagram and open-reading waiters and clear pending state")
        releaseStalled.signal()
    }

    // MARK: - Q-02 (P1): Replacement TSV overflowing 20 MiB due to draft.report + notes preserves prior capture

    @MainActor
    func testQ32_02_ReplacementAttachmentOverflowingWithFullReportPreservesOriginalCapture() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }

        let origDoc = isolation.rootDirectory.appendingPathComponent("q32-02-orig.md")
        try "# Original Captured Content Q32-02\n".write(to: origDoc, atomically: true, encoding: .utf8)

        let incident = ErrorFeedback.capture(.renderer, stage: "q32-02", useCachedPreferences: true)
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = true
        draft.includeDocument = true
        draft.restoreNotes(String(repeating: "N", count: 4096))
        draft.materialContext = .captured(document: "# Original Captured Content Q32-02\n", url: origDoc, first: nil, last: nil)

        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        XCTAssertTrue(waitUntil { !win.isPreparingForTesting })

        // Craft a plain ASCII `.tsv` of exact size `20 MiB - D - 2048` where `D = draft.diagnosticsText.utf8.count`:
        // it would pass if budgeting only `diagnosticsText`, yet overflows 20 MiB when packaging `draft.report` (with 4096-byte notes)!
        let diagOnlyBytes = draft.diagnosticsText.utf8.count
        let borderlineSize = FeedbackReproduction.inputLimit - diagOnlyBytes - 2048
        XCTAssertGreaterThan(borderlineSize, 0)
        XCTAssertGreaterThan(borderlineSize + draft.report.utf8.count, FeedbackReproduction.inputLimit)
        let tsvURL = isolation.rootDirectory.appendingPathComponent("borderline.tsv")
        let tsvPayload = String(repeating: "a", count: borderlineSize)

        win.documentReaderForTesting = { _ in
            FeedbackReproduction.Snapshot(source: tsvPayload)
        }
        win.applyChosenDocumentAsyncForTesting(tsvURL)
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isReplacingDocumentForTesting })

        XCTAssertEqual(draft.materialContext?.document, "# Original Captured Content Q32-02\n",
                       "Q32-02: Overflowing replacement TSV must preserve the original captured material")
        XCTAssertTrue(draft.includeDocument, "Q32-02: Original attachment selection must stay active")
        XCTAssertTrue(win.statusTextForTesting.contains("20 MB"),
                      "Q32-02: Must report the 20 MB package limit rather than 'Current document unavailable': \(win.statusTextForTesting)")
    }

    // MARK: - Q-03 (P2): Paused Follow diagram Save rechecks fresh size and succeeds after shrinking below 32 MiB

    func testQ32_03_PausedFollowDiagramSaveAllowsHostAfterShrinkingBelow32MiB() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q32-03.md")
        try "# Diagram doc\n".write(to: doc, atomically: true, encoding: .utf8)

        let bridge = DiagramExportBridge()
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let webView = WKWebView(frame: hostView.bounds)
        hostView.addSubview(webView)

        var hostOpened = 0
        bridge.openForReadingWithOutcome = { _, cb in
            hostOpened += 1
            cb(.confirmed)
        }
        var replies: [String] = []
        bridge.replyObserver = { _, _, status in replies.append(status) }

        // Even when cached `canOpenInHostApp == false` (stale >32 MiB from earlier paused check),
        // `preflightOpenForReading` MUST run first and open the host when fresh size shrunk back under 32 MiB!
        var preflightCalls = 0
        let gen = UUID().uuidString
        let req = DiagramExportRequest(
            id: "1",
            generation: gen,
            action: "png",
            svg: "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='20'></svg>"
        )
        bridge.handleRequest(
            req,
            webView: webView,
            generation: gen,
            fileURL: doc,
            quickLook: true,
            canOpenInHostApp: false,
            preflightOpenForReading: { _, cb in
                preflightCalls += 1
                cb(.allowHost)
            },
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { hostOpened == 1 && replies.contains("openApp") },
                      "Q32-03: Preflight must run before stale canOpenInHostApp and launch host after shrinkage")
        XCTAssertEqual(preflightCalls, 1)

        // Also verify PreviewViewController.preflightDiagramOpenForReading updates previewFileSize downward after growth -> shrink!
        let vc = makeIsolatedPreviewController()
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }
        let prepExp = expectation(description: "prep")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: true)

        var simulatedSize: UInt64 = UInt64(BoundedFileReader.documentLimit) + 4096
        vc.readingLimitRecheckForTesting = { _ in simulatedSize }

        var firstOutcome: DiagramOpenPreflightOutcome?
        vc.triggerPreflightDiagramOpenForTesting { firstOutcome = $0 }
        XCTAssertTrue(waitUntil { firstOutcome != nil })
        if case .oversized = firstOutcome {} else { XCTFail("Expected .oversized on growth") }

        // Now shrink file back under 32 MiB while still paused -> MUST allow host!
        simulatedSize = 2048
        var secondOutcome: DiagramOpenPreflightOutcome?
        vc.triggerPreflightDiagramOpenForTesting { secondOutcome = $0 }
        XCTAssertTrue(waitUntil { secondOutcome != nil })
        if case .allowHost = secondOutcome {} else { XCTFail("Q32-03: Expected .allowHost after shrinking below 32 MiB, got \(String(describing: secondOutcome))") }
        XCTAssertEqual(vc.previewFileSizeForTesting, 2048)
    }

    // MARK: - Q-04 (P2): Find retries bounded metadata probe after initial preview read timeout

    func testQ32_04_FindRetriesBoundedSizeProbeAfterInitialReadTimeout() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q32-04.md")
        try "# Q32-04\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        vc.fileReadTimeoutIntervalForTesting = 0.08
        let readBlock = DispatchSemaphore(value: 0)
        defer { readBlock.signal() }
        vc.prepareFileReaderForTesting = { _, _, _ in
            _ = readBlock.wait(timeout: .now() + 5.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }

        // Initial read times out -> previewFileSizeState becomes `.failed`, URL is retained!
        let prepExp = expectation(description: "timed out initial prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()

        // First Find while volume is still failing -> surfaces size-check failure (stage == preflight-size), NOT host refusal!
        vc.searchSizeRecheckForTesting = { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        var searchLaunches = 0
        vc.searchDocumentOutcomeOpener = { _, cb in
            searchLaunches += 1
            cb(.confirmed)
        }
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            vc.currentAllNoticesForTesting().contains { $0.failureKind == .search && $0.incidentForTesting.stage == "preflight-size" }
        }, "Q32-04: Failed Find size probe must surface preflight-size recovery separately from host refusal")
        XCTAssertEqual(searchLaunches, 0)

        // Volume recovers -> explicit Find re-probes and launches Search cleanly!
        vc.searchSizeRecheckForTesting = { _ in 512 }
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { searchLaunches == 1 },
                      "Q32-04: Explicit Find after initial read timeout must retry bounded probe and open Search")
    }

    // MARK: - Q-05 (P2): Reopening GitHub after confirmedTrackingPending mints a fresh operationID

    func testQ32_05_ConfirmedTrackingPendingRetiresDirectOpenOperationIDSoNextReportOpensTab() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = { true }

        var sentOpIDs: [UUID] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, cb in
            if transport == .directGitHub, let req = IncidentFeedbackRequest.decode(data), let op = req.operationID {
                sentOpIDs.append(op)
            }
            cb(sentOpIDs.count == 1 ? .confirmedTrackingPending : .confirmed)
        }
        var trackingRetryCalls = 0
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = { _, cb in
            trackingRetryCalls += 1
            cb(.confirmed)
        }

        let incident = ErrorFeedback.capture(.renderer, stage: "q32-05", useCachedPreferences: true)
        let draft = IncidentDraft(incident)

        // 1. Initial Report returns `.confirmedTrackingPending` (GitHub opened, marker pending).
        var trackingPendingCalled = false
        ErrorFeedback.report(draft, review: false, onTrackingPending: { _ in trackingPendingCalled = true })
        XCTAssertTrue(waitUntil { trackingPendingCalled })
        XCTAssertEqual(sentOpIDs.count, 1)

        // 2. Retry Reply Tracking uses dedicated registration call (0 new browser tabs!).
        var trackingConfirmed = false
        ErrorFeedback.retryReplyTracking(draft, onConfirmed: { _ in trackingConfirmed = true })
        XCTAssertTrue(waitUntil { trackingConfirmed })
        XCTAssertEqual(trackingRetryCalls, 1)
        XCTAssertEqual(sentOpIDs.count, 1, "Tracking retry must open zero browser tabs")

        // 3. Explicit second Report This Problem MUST mint a NEW operationID so the broker opens a fresh tab!
        var secondConfirmed = false
        ErrorFeedback.report(draft, review: false, onConfirmed: { _ in secondConfirmed = true })
        XCTAssertTrue(waitUntil { secondConfirmed })
        XCTAssertEqual(sentOpIDs.count, 2)
        XCTAssertNotEqual(sentOpIDs[0], sentOpIDs[1],
                          "Q32-05: Direct-open operationID must be retired on confirmedTrackingPending so next explicit Report opens a new tab")
    }

    // MARK: - Q-06 (P2): My Feedback success never erases an unresolved Materials failure (both orders)

    @MainActor
    func testQ32_06_MyFeedbackSuccessDoesNotClearUnresolvedMaterialsFailureInEitherOrder() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.confirmPrepareMaterialsForTesting = { true }

        let incident = ErrorFeedback.capture(.renderer, stage: "q32-06", useCachedPreferences: true)
        let draft = IncidentDraft(incident)

        // Order 1: Materials fails -> fallback window opens with "Continue in FluxMarkdown" -> My Feedback succeeds -> Materials recovery MUST remain!
        var followUpCompletion: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, cb in
            if transport == .hostMaterials {
                cb(.failed)
            } else if transport == .hostFollowUp {
                followUpCompletion = cb
            } else {
                cb(.confirmed)
            }
        }

        ErrorFeedback.prepareMaterials(draft)
        let win = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(win)
        XCTAssertEqual(win.hostHandoffFailureForTesting?.action, .hostMaterials)

        ErrorFeedback.openFollowUp(incident)
        XCTAssertNotNil(followUpCompletion)
        followUpCompletion?(.confirmed)
        XCTAssertEqual(win.hostHandoffFailureForTesting?.action, .hostMaterials,
                       "Q32-06: Successful My Feedback must NOT erase unresolved Materials handoff recovery")

        // Order 2: Earlier My Feedback started BEFORE a later Materials failure and confirms AFTER -> Materials recovery MUST remain!
        ErrorFeedback.openFollowUp(incident)
        let earlierFollowUp = try XCTUnwrap(followUpCompletion)
        ErrorFeedback.prepareMaterials(draft)
        XCTAssertEqual(win.hostHandoffFailureForTesting?.action, .hostMaterials)
        earlierFollowUp(.confirmed)
        XCTAssertEqual(win.hostHandoffFailureForTesting?.action, .hostMaterials,
                       "Q32-06: Earlier My Feedback confirming after later Materials failure must NOT erase Materials recovery")

        // Matching Materials retry confirming DOES clear it cleanly!
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, cb in cb(.confirmed) }
        ErrorFeedback.prepareMaterials(draft)
        XCTAssertNil(win.hostHandoffFailureForTesting, "Matching Materials confirmation must clear Materials recovery")
    }

    // MARK: - Q-07 (P2): Unicode filenames >255 UTF-8 bytes sanitize cleanly for Quick Look document transfer

    func testQ32_07_Over255ByteUnicodeFilenameSanitizesAndTransfersCleanlyWithoutBlamingNotes() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true

        // 90 CJK characters + ".md" = 273 UTF-8 bytes (> 255 byte IncidentDocumentTransfer limit)
        let longUnicodeName = String(repeating: "文", count: 90) + ".md"
        XCTAssertGreaterThan(longUnicodeName.utf8.count, 255)
        let sanitized = IncidentDocumentTransfer.sanitizedDisplayName(longUnicodeName, format: .markdown)
        XCTAssertLessThanOrEqual(sanitized.utf8.count, 255)
        XCTAssertTrue(sanitized.hasSuffix(".md"))
        XCTAssertFalse(sanitized.contains("/"))
        XCTAssertFalse(sanitized.contains("\\"))

        // Boundary check: 255-byte name stays exact!
        let exact255 = String(repeating: "a", count: 252) + ".md"
        XCTAssertEqual(exact255.utf8.count, 255)
        XCTAssertEqual(IncidentDocumentTransfer.sanitizedDisplayName(exact255, format: .markdown), exact255)

        // End-to-end Review Feedback dispatch with empty notes and 273-byte Unicode filename MUST succeed over XPC!
        var dispatchedTransfer: IncidentDocumentTransfer?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, cb in
            if transport == .hostDocumentReview {
                dispatchedTransfer = IncidentDocumentTransfer.decode(data)
            }
            cb(.confirmed)
        }
        let fakeURL = isolation.rootDirectory.appendingPathComponent(longUnicodeName)
        let incident = ErrorFeedback.capture(.mermaid, stage: "q32-07", useCachedPreferences: true)
        let draft = IncidentDraft(incident)
        draft.notes = ""
        draft.includeDocument = true
        draft.materialContext = FeedbackMaterialContext.captured(
            document: "```mermaid\ngraph TD\nA-->B\n```\n",
            url: fakeURL,
            first: 1,
            last: 4
        )
        var confirmed = false
        ErrorFeedback.report(draft, review: true, onConfirmed: { _ in confirmed = true })
        XCTAssertTrue(waitUntil { confirmed }, "Q32-07: Transfer with >255 byte Unicode filename must succeed cleanly")
        let transfer = try XCTUnwrap(dispatchedTransfer)
        XCTAssertLessThanOrEqual(transfer.displayName.utf8.count, 255)
        XCTAssertTrue(transfer.displayName.hasSuffix(".md"))
    }

    // MARK: - Q-08 & H-08 (P2): GitHub disclosure reflects live diagnostics opt-out on report window and alert accessory

    @MainActor
    func testQ32_08_DisclosureUpdatesWhenDiagnosticsExcludedAcrossReportWindowAndAlertControls() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }

        let incident = ErrorFeedback.capture(.reload, stage: "q32-08", useCachedPreferences: true)
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = true
        draft.includeDocument = false
        draft.restoreNotes("")

        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        XCTAssertTrue(waitUntil { !win.isPreparingForTesting })

        // Diagnostics ON -> mentions system information; generated URL contains diagnostic section.
        XCTAssertEqual(win.statusTextForTesting,
                       "Opens GitHub with this error and system information. You confirm publication there.")
        let urlOn = incident.feedbackURL(includeDiagnostics: true, notes: "")
        let bodyOn = URLComponents(url: urlOn, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertTrue(bodyOn.contains(incident.report), "URL with diagnostics ON must include incident.report")

        // Diagnostics OFF -> updates to explicitly state WITHOUT system information; URL omits diagnostic section!
        win.setIncludeDiagnosticsForTesting(false)
        XCTAssertEqual(win.statusTextForTesting,
                       "Opens GitHub with this error without system information. You confirm publication there.")
        let urlOff = incident.feedbackURL(includeDiagnostics: false, notes: "")
        let bodyOff = URLComponents(url: urlOff, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertFalse(bodyOff.contains(incident.report), "URL with diagnostics OFF must omit incident.report")

        // Alert accessory (`IncidentFeedbackControls`) updates disclosure live on toggle too!
        let alertDraft = IncidentDraft(incident)
        alertDraft.includeDiagnostics = true
        let controls = IncidentFeedbackControls(draft: alertDraft)
        XCTAssertTrue(controls.disclosureTextForTesting.contains("and system information"))
        controls.setIncludeDiagnosticsForTesting(false)
        XCTAssertTrue(controls.disclosureTextForTesting.contains("without system information"))
        XCTAssertFalse(controls.disclosureTextForTesting.contains("and system information"))
    }

    // MARK: - Q-09 (P3): ShortcutProbe starts zero additional AX focus or node queries once deadline expires

    func testQ32_09_ShortcutProbeStartsNoFurtherFocusOrNodeCallsAfterDeadlineExpires() {
        // Case 1: Deadline already expired at top of loop -> final checkFocus MUST NOT run!
        var focusChecks1 = 0
        var nodeInspections1 = 0
        let report1 = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 32,
            maxDepth: 4,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { true },
            checkFocus: {
                focusChecks1 += 1
                return .unchanged
            },
            inspectNode: { _, _ in
                nodeInspections1 += 1
                return .init()
            },
            authenticatePID: { _ in (false, "", false) }
        )
        XCTAssertEqual(report1.status, "inconclusive-scan")
        XCTAssertEqual(report1.exitCode, 5)
        XCTAssertEqual(focusChecks1, 0, "Q32-09: Expired deadline at loop top must skip final focus query")
        XCTAssertEqual(nodeInspections1, 0)

        // Case 2: Deadline expires DURING checkFocus() -> inspectNode MUST NOT start and final checkFocus MUST NOT start!
        var deadlineHit = false
        var focusChecks2 = 0
        var nodeInspections2 = 0
        let report2 = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 32,
            maxDepth: 4,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { deadlineHit },
            checkFocus: {
                focusChecks2 += 1
                deadlineHit = true
                return .unchanged
            },
            inspectNode: { _, _ in
                nodeInspections2 += 1
                return .init()
            },
            authenticatePID: { _ in (false, "", false) }
        )
        XCTAssertEqual(report2.status, "inconclusive-scan")
        XCTAssertEqual(report2.exitCode, 5)
        XCTAssertEqual(focusChecks2, 1, "Q32-09: Only the in-budget focus check may run; final focus check must not start after expiry")
        XCTAssertEqual(nodeInspections2, 0, "Q32-09: No node inspection may start once checkFocus exhausts the deadline")
    }
}
