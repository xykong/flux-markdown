import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 34 Wave R34-2 (Quick Look Extension, XPC Broker,
/// ShortcutProbe & Shared Core: Q-01..Q-17).
final class Round34SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r34-shared")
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
        FeedbackReproduction.onBudgetCheckThreadForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        SafePasteboard.writerOverride = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.apply(languageCode: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.window?.isReleasedWhenClosed = false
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
        FeedbackReproduction.onBudgetCheckThreadForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        SafePasteboard.writerOverride = nil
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

    private func makeIsolatedController() -> PreviewViewController {
        let suite = "com.xykong.Markdown.test.r34.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let sharedStore = SharedPreferenceStore(
            fileURL: isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist"),
            alwaysReload: false
        )
        let prefs = AppearancePreference(sharedStore: sharedStore, localStore: defaults, migrateFromAppGroup: false)
        let prev = PreviewViewController.defaultAppearancePreferencesProvider
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        let controller = PreviewViewController()
        PreviewViewController.defaultAppearancePreferencesProvider = prev
        controller.appearancePreferences = prefs
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        return controller
    }

    private func makeTempMarkdown(_ content: String, name: String = "doc.md") throws -> URL {
        let dir = isolation.rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeTempBytes(_ bytes: [UInt8], name: String = "bad.md") throws -> URL {
        let dir = isolation.rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    // MARK: - Q-01: Replacing an attachment does not retain IncidentReportWindow

    func testQ34_01_documentReplacementDoesNotRetainReportWindowAfterClose() throws {
        let fileA = try makeTempMarkdown("# Prior Document A\n", name: "a.md")
        let fileB = try makeTempMarkdown("# Replacement Document B\n", name: "b.md")
        weak var weakController: IncidentReportWindow?

        autoreleasepool {
            let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
            let draft = IncidentDraft(incident)
            draft.materialContext = .selectedAtReportTime(document: "# Prior Document A\n", url: fileA)
            let controller = IncidentReportWindow(draft: draft)
            controller.documentReaderForTesting = { _ in
                FeedbackReproduction.Snapshot(source: "# Replacement Document B\n")
            }
            weakController = controller

            controller.beginChooseDocumentForTesting(fileB)
            XCTAssertTrue(waitUntil(timeout: 3.0) { !controller.isReplacingDocumentForTesting })
            XCTAssertEqual(draft.materialContext?.document, "# Replacement Document B\n")

            controller.window?.isReleasedWhenClosed = false
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
            controller.close()
        }

        // Drain main run loop so any queued async dispatch blocks release cleanly.
        XCTAssertTrue(waitUntil(timeout: 2.0) { weakController == nil },
                      "IncidentReportWindow leaked due to a retain cycle in applyChosenDocumentAsync")
    }

    // MARK: - Q-02: Find settles cleanly when unchanged metadata poll returns nil on suppressed >32 MiB revision

    func testQ34_02_findSettlesWhenUnchangedPollReturnsNilForSuppressedLargeUnreadableRevision() throws {
        let file = try makeTempMarkdown("# Valid\n", name: "suppressed.md")
        let controller = makeIsolatedController()
        let overLimitSize = UInt64(BoundedFileReader.documentLimit) + 2_000_000
        let badRevision = PreviewFileRevision.syntheticForTesting(size: overLimitSize, modifiedSec: 200, inode: 99)

        let pollEnteredExp = expectation(description: "poll entered")
        let sizeProbeExp = expectation(description: "size probe called")
        let probeLock = NSLock()
        let releasePoll = DispatchSemaphore(value: 0)
        var pollReleased = false
        func releasePollOnce() {
            probeLock.lock()
            let shouldSignal = !pollReleased
            pollReleased = true
            probeLock.unlock()
            if shouldSignal {
                releasePoll.signal()
            }
        }
        defer { releasePollOnce() }

        var sizeProbeCalls = 0
        controller.searchSizeRecheckForTesting = { _ in
            probeLock.lock()
            sizeProbeCalls += 1
            let isFirst = (sizeProbeCalls == 1)
            probeLock.unlock()
            if isFirst {
                sizeProbeExp.fulfill()
            }
            return overLimitSize
        }

        controller.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Valid\n",
                isTruncated: false,
                revision: PreviewFileRevision.syntheticForTesting(size: 8, modifiedSec: 1, inode: 1)
            )
        }
        let prepExp = expectation(description: "prepare")
        controller.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)
        controller.markCommittedVisibleRenderForTesting()

        // Unchanged metadata poll returns nil while the suppressed >32 MiB invalid-encoding
        // revision is already active; press Cmd-F mid-poll and then release the nil poll.
        controller.reloadFileReaderForTesting = { _, _, onlyIfChanged, _, _, _, _, _ in
            if onlyIfChanged {
                pollEnteredExp.fulfill()
                _ = releasePoll.wait(timeout: .now() + 5.0)
                return nil
            }
            return nil
        }

        controller.setPreviewFileSizeStateForTesting(size: overLimitSize, unstable: true, suppressedRevision: badRevision)

        // Start an unchanged metadata poll in flight, press Cmd-F while it runs, then release the nil poll.
        let pollExp = expectation(description: "poll")
        controller.triggerPollUnchangedCheckForTesting { _ in pollExp.fulfill() }
        let enteredResult = XCTWaiter.wait(for: [pollEnteredExp], timeout: 3.0)
        guard enteredResult == .completed else {
            XCTFail("Expected unchanged metadata poll to enter before triggering search (result=\(enteredResult.rawValue))")
            return
        }

        controller.triggerSearchRequestForTesting()
        releasePollOnce()
        wait(for: [pollExp, sizeProbeExp], timeout: 3.0)

        // Find MUST settle via bounded size-only lookup (showing `.search` + Finder hint), NOT remain pending!
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            controller.currentAllNoticesForTesting().contains(where: { $0.failureKind == .search })
        })
        probeLock.lock()
        let finalSizeProbeCalls = sizeProbeCalls
        probeLock.unlock()
        XCTAssertGreaterThanOrEqual(finalSizeProbeCalls, 1)
        XCTAssertFalse(controller.hasPendingSearchRequestForTesting)
    }

    // MARK: - Q-03: DiagramExportBridge sends distinct preflight and openApp acknowledgements

    func testQ34_03_diagramExportBridgeEmitsDistinctPreflightAndOpenAppAcknowledgements() throws {
        let file = try makeTempMarkdown("# Diagram\n", name: "diag.md")
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        let bridge = DiagramExportBridge()
        var replies: [(status: String, effectiveAction: String?)] = []
        bridge.detailedReplyObserver = { _, _, status, effectiveAction in
            replies.append((status, effectiveAction))
        }
        bridge.openForReadingWithOutcome = { _, done in
            done(.confirmed)
        }

        let scope = UUID().uuidString
        let req = DiagramExportRequest(id: "1", generation: scope, action: "png", svg: "<svg width=\"10\" height=\"10\"/>")
        bridge.handleRequest(
            req,
            webView: webView,
            generation: scope,
            fileURL: file,
            quickLook: true,
            canOpenInHostApp: true,
            preflightOpenForReading: { _, finish in finish(.allowHost) },
            isCurrent: { true },
            reload: {}
        )

        XCTAssertEqual(replies.map { $0.status }, ["acknowledged", "acknowledged", "openApp"])
        XCTAssertEqual(replies[0].effectiveAction, "preflight")
        XCTAssertEqual(replies[1].effectiveAction, "openApp")
    }

    // MARK: - Q-04: Paused Follow preview checks fresh disk size when file has shrunk under 32 MiB

    func testQ34_04_pausedFollowLinkAndInlineRecoveryOpenHostAfterFileShrinks() throws {
        let file = try makeTempMarkdown("# Tail\n[Link](other.md)\n", name: "shrunk.md")
        let controller = makeIsolatedController()
        let overLimit = UInt64(BoundedFileReader.documentLimit) + 4_000_000
        let shrunkSize: UInt64 = 4_096

        controller.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Tail\n[Link](other.md)\n",
                isTruncated: true,
                revision: PreviewFileRevision.syntheticForTesting(size: overLimit, modifiedSec: 1, inode: 1)
            )
        }
        let prepExp = expectation(description: "prepare")
        controller.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        controller.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: true)
        controller.readingLimitRecheckForTesting = { _ in shrunkSize }

        var openedURLs: [URL] = []
        var revealedURLs: [URL] = []
        controller.readingDocumentOutcomeOpener = { url, done in
            openedURLs.append(url)
            done(.confirmed)
        }
        controller.fileRevealer = { revealedURLs.append($0) }

        // Clicking a relative link rechecks size -> sees shrunkSize -> offers Open in FluxMarkdown!
        controller.triggerLinkClickForTesting("other.md")
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            controller.currentAllNoticesForTesting().contains(where: { $0.failureKind == .link })
        })
        let linkNotice = try XCTUnwrap(controller.currentAllNoticesForTesting().first(where: { $0.failureKind == .link }))
        XCTAssertEqual(linkNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Open in FluxMarkdown"))
        XCTAssertEqual(controller.previewFileSizeForTesting, shrunkSize)

        // Activating recovery opens host app rather than Finder!
        linkNotice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { openedURLs.count == 1 })
        XCTAssertEqual(revealedURLs.count, 0)
    }

    // MARK: - Q-05: Later diagram save does not reuse size probe started before newer Find size observation

    func testQ34_05_diagramSaveDoesNotReuseObsoleteProbeAfterNewerFindSizeObservation() throws {
        let file = try makeTempMarkdown("# Diagram\n", name: "race.md")
        let controller = makeIsolatedController()
        let underLimit: UInt64 = 30 * 1024 * 1024
        let overLimit: UInt64 = 34 * 1024 * 1024

        controller.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Diagram\n",
                isTruncated: false,
                revision: PreviewFileRevision.syntheticForTesting(size: underLimit, modifiedSec: 1, inode: 1)
            )
        }
        let prepExp = expectation(description: "prepare")
        controller.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)
        controller.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)

        let probe1Entered = DispatchSemaphore(value: 0)
        let releaseProbe1 = DispatchSemaphore(value: 0)
        var probeCallCount = 0
        controller.readingLimitRecheckForTesting = { _ in
            probeCallCount += 1
            if probeCallCount == 1 {
                probe1Entered.signal()
                releaseProbe1.wait()
                return underLimit
            }
            return overLimit
        }

        var outcomeA: DiagramOpenPreflightOutcome?
        controller.triggerPreflightDiagramOpenForTesting { outcomeA = $0 }
        XCTAssertEqual(probe1Entered.wait(timeout: .now() + 2.0), .success)

        // Advance observed size epoch via Find (observing growth to 34 MiB).
        controller.searchSizeRecheckForTesting = { _ in overLimit }
        controller.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { controller.previewFileSizeForTesting == overLimit })

        // Now start diagram B save while probe 1 is STILL in flight: B must NOT join probe 1!
        var outcomeB: DiagramOpenPreflightOutcome?
        controller.triggerPreflightDiagramOpenForTesting { outcomeB = $0 }
        releaseProbe1.signal()

        XCTAssertTrue(waitUntil(timeout: 3.0) { outcomeA != nil && outcomeB != nil })
        if case .oversized = outcomeA {} else { XCTFail("Expected diagram A to observe .oversized, got \(String(describing: outcomeA))") }
        if case .oversized = outcomeB {} else { XCTFail("Expected diagram B to observe .oversized (not stale 30 MiB .allowHost), got \(String(describing: outcomeB))") }
    }

    // MARK: - Q-06: Metadata-only refresh preserves unresolved diagram-export Copy PNG notice

    func testQ34_06_metadataOnlyRefreshPreservesDiagramExportCopyPNGNotice() throws {
        let file = try makeTempMarkdown("# Large Tail\n", name: "tail.md")
        let controller = makeIsolatedController()
        let overLimit = UInt64(BoundedFileReader.documentLimit) + 2_000_000
        let rev1 = PreviewFileRevision.syntheticForTesting(size: overLimit, modifiedSec: 100, inode: 1)
        let rev2 = PreviewFileRevision.syntheticForTesting(size: overLimit, modifiedSec: 101, inode: 1)

        controller.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Large Tail\n",
                isTruncated: false,
                revision: rev1
            )
        }
        let prepExp = expectation(description: "prepare")
        controller.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)
        controller.markCommittedVisibleRenderForTesting()

        // Attach a diagram-export Copy PNG notice (kind .previewLimitBeyondApp, stage "export-diagram", group "diagram-export").
        let diagIncident = ErrorFeedback.capture(.previewLimitBeyondApp, scope: UUID(uuidString: controller.currentFeedbackScopeForTesting), stage: "export-diagram", useCachedPreferences: true)
        IncidentNotice.attach(
            to: controller.view,
            incident: diagIncident,
            guidance: PreviewLimitNotice.copyPNGFallbackGuidance,
            recoveryTitle: "Copy PNG",
            recovery: {},
            dismissesOnRecovery: false,
            noticeGroupKey: "diagram-export"
        )
        XCTAssertTrue(controller.currentAllNoticesForTesting().contains(where: { $0.noticeGroupKey == "diagram-export" }))

        // Trigger a metadata-only refresh (mtime changed, identical text, isTruncated == false, no render needed).
        controller.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Large Tail\n",
                isTruncated: false,
                revision: rev2
            )
        }
        let reloadExp = expectation(description: "reload")
        controller.triggerPollUnchangedCheckForTesting { _ in reloadExp.fulfill() }
        wait(for: [reloadExp], timeout: 3.0)

        XCTAssertTrue(
            controller.currentAllNoticesForTesting().contains(where: { $0.noticeGroupKey == "diagram-export" }),
            "Metadata-only refresh must preserve unresolved diagram-export Copy PNG recovery notice"
        )
    }

    // MARK: - Q-07: Confirmed direct retry from Quick Look fallback overlay retires the fallback overlay

    func testQ34_07_confirmedRetryFromFallbackOverlayRetiresOverlay() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = { false }
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        IncidentNotice.setDocumentToken(UUID(), for: hostView)

        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let draft = IncidentDraft(incident)
        IncidentNotice.fallback(in: hostView, draft: draft, unconfirmed: false)

        let overlay = hostView.subviews.compactMap { $0 as? IncidentNotice }.first(where: { $0.isFallbackOverlay })
        XCTAssertNotNil(overlay)

        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in
            finish(.confirmed)
        }
        overlay?.triggerReportForTesting()

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            !hostView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.isFallbackOverlay })
        }, "Confirmed direct retry must retire the stale fallback overlay")
    }

    // MARK: - Q-08: Late report launch confirmation does not clear newer My Feedback failure

    func testQ34_08_lateReportConfirmationPreservesNewerMyFeedbackFailure() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = { false }

        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let draft = IncidentDraft(incident)

        var finishDirectReport: ((SearchLaunchOutcome) -> Void)?
        var finishFollowUp: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, finish in
            if transport == .directGitHub {
                finishDirectReport = finish
            } else if transport == .hostFollowUp {
                finishFollowUp = finish
            }
        }

        // Start Report This Problem, then My Feedback while Report is still in flight.
        ErrorFeedback.report(draft)
        ErrorFeedback.openFollowUp(incident)
        XCTAssertTrue(waitUntil(timeout: 2.0) { finishDirectReport != nil && finishFollowUp != nil })

        // My Feedback fails first -> installs hostHandoffFailure on report window.
        finishFollowUp?(.failed)
        let window = ErrorFeedback.windowForTesting(incidentID: incident.id)
        if let window { openedWindows.append(window) }
        XCTAssertNotNil(window)
        XCTAssertEqual(window?.hostHandoffFailureForTesting?.action, .hostFollowUp)
        XCTAssertEqual(window?.isHostHandoffRetryButtonHiddenForTesting, false)

        // Earlier Report This Problem launch now confirms -> MUST NOT erase My Feedback failure!
        finishDirectReport?(.confirmed)
        XCTAssertEqual(window?.hostHandoffFailureForTesting?.action, .hostFollowUp)
        XCTAssertEqual(window?.isHostHandoffRetryButtonHiddenForTesting, false)
        XCTAssertEqual(window?.isFailureActionsHiddenForTesting, false)
    }

    // MARK: - Q-09: Plain-text Preview renders skip MarkdownImageDataCollector and stay bounded

    func testQ34_09_plainTextPreviewSkipsCollectorAndRespectsWorkerLimits() throws {
        let file = try makeTempMarkdown("# Plain text only\nNo images here.\n", name: "plain.md")
        let controller = makeIsolatedController()
        controller.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Plain text only\nNo images here.\n",
                isTruncated: false,
                revision: PreviewFileRevision.syntheticForTesting(size: 34, modifiedSec: 1, inode: 1)
            )
        }
        var statInvocations = 0
        MarkdownImageDataCollector.statSecureNoFollowForTesting = { _, _ in
            statInvocations += 1
            throw CocoaError(.fileReadNoSuchFile)
        }
        defer { MarkdownImageDataCollector.statSecureNoFollowForTesting = nil }

        let prepExp = expectation(description: "prepare")
        controller.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        var renderSubmitted = false
        controller.asyncScriptRunnerForTesting = { _, done in
            renderSubmitted = true
            done(.success(["verified": true]))
        }
        controller.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderSubmitted })
        XCTAssertEqual(statInvocations, 0)
        XCTAssertEqual(PreviewViewController.activePhysicalImageAnalysesCountForTesting, 0)
    }

    // MARK: - Q-10: Remote-only >512 KiB Markdown image does not raise false local-image error on timeout

    func testQ34_10_largeRemoteOnlyMarkdownTimeoutDoesNotClaimUnreadableLocalImage() throws {
        let padding = String(repeating: "a", count: 550 * 1024)
        let content = "\(padding)\n\n![chart](https://example.org/chart.png)\n"
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: content),
            .inconclusive
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "![local](pic.png)"),
            .confirmedLocal
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "Plain prose only"),
            .none
        )

        let file = try makeTempMarkdown(content, name: "remote-large.md")
        let controller = makeIsolatedController()
        let blocker = DispatchSemaphore(value: 0)
        defer { blocker.signal() }
        controller.imageAnalysisTimeoutIntervalForTesting = 0.08
        controller.imageAnalysisRunnerForTesting = { url, _, _ in
            _ = blocker.wait(timeout: .now() + 2.0)
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: url.deletingLastPathComponent(),
                prefixAliases: []
            )
        }
        controller.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: content,
                isTruncated: false,
                revision: PreviewFileRevision.syntheticForTesting(size: UInt64(content.utf8.count), modifiedSec: 1, inode: 1)
            )
        }
        let prepExp = expectation(description: "prepare")
        controller.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        controller.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        controller.evalScriptRunnerForTesting = { _, done in
            done(true, nil)
        }
        controller.deliverRendererReadyHandshakeForTesting()

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            controller.currentAllNoticesForTesting().contains(where: { $0.noticeGroupKey == "image-analysis-timeout" })
        })
        // Bottom truncation label must stay hidden (NOT claiming unreadable local images!).
        XCTAssertTrue(controller.isTruncationNoticeHiddenForTesting)
        let notice = try XCTUnwrap(controller.currentAllNoticesForTesting().first(where: { $0.noticeGroupKey == "image-analysis-timeout" }))
        XCTAssertEqual(notice.incidentForTesting.phase, .timeout)
        XCTAssertEqual(notice.incidentForTesting.stage, "image-analysis-timeout")
        XCTAssertEqual(notice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Reload"))
    }

    // MARK: - Q-11: Handshake and post-handshake render deadlines record .timeout phase, ETIMEDOUT, and stage

    func testQ34_11_rendererHandshakeAndRenderTimeoutsRecordTimeoutEvidenceAndStage() throws {
        // 1. Handshake timeout records phase=.timeout, ETIMEDOUT, stage="load-renderer".
        let file = try makeTempMarkdown("# Timeout Test\n", name: "timeout.md")
        let hsController = makeIsolatedController()
        hsController.suppressRendererReadyForTesting = true
        hsController.handshakeTimeoutIntervalForTesting = 0.06
        let prepExp = expectation(description: "hs-prepare")
        hsController.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            hsController.currentAllNoticesForTesting().contains(where: {
                $0.failureKind == .renderer && $0.incidentForTesting.stage == "load-renderer"
            })
        })
        let hsNotice = try XCTUnwrap(hsController.currentAllNoticesForTesting().first(where: { $0.failureKind == .renderer }))
        XCTAssertEqual(hsNotice.incidentForTesting.phase, .timeout)
        XCTAssertTrue(hsNotice.incidentForTesting.codes.contains(IncidentCode(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
        XCTAssertEqual(hsNotice.incidentForTesting.stage, "load-renderer")

        // 2. Post-handshake render timeout records phase=.timeout, ETIMEDOUT, stage="render-markdown".
        let renderController = makeIsolatedController()
        renderController.renderTimeoutIntervalForTesting = 0.06
        renderController.selectionProbeTimeoutForTesting = 0.05
        renderController.evalScriptRunnerForTesting = { _, done in done(nil, nil) }
        renderController.asyncScriptRunnerForTesting = { _, _ in /* intentionally never settles */ }
        let prepExp2 = expectation(description: "render-prepare")
        renderController.preparePreviewOfFile(at: file) { _ in prepExp2.fulfill() }
        wait(for: [prepExp2], timeout: 3.0)
        renderController.deliverRendererReadyHandshakeForTesting()

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            renderController.currentAllNoticesForTesting().contains(where: {
                $0.failureKind == .renderer && $0.incidentForTesting.stage == "render-markdown"
            })
        })
        let renderNotice = try XCTUnwrap(renderController.currentAllNoticesForTesting().first(where: { $0.failureKind == .renderer }))
        XCTAssertEqual(renderNotice.incidentForTesting.phase, .timeout)
        XCTAssertTrue(renderNotice.incidentForTesting.codes.contains(IncidentCode(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
        XCTAssertEqual(renderNotice.incidentForTesting.stage, "render-markdown")
    }

    // MARK: - Q-12: Failed Open in FluxMarkdown recovery preserves original document-read .fileRead notice

    func testQ34_12_failedOpenDocumentRecoveryPreservesOriginalFileReadNotice() throws {
        let badFile = try makeTempBytes([0xEF, 0xBB, 0xBF, 0x00], name: "bom-nul.md")
        let controller = makeIsolatedController()
        controller.readingLimitRecheckForTesting = { _ in 4 }
        controller.readingDocumentOutcomeOpener = { _, done in done(.failed) }

        let prepExp = expectation(description: "prepare")
        controller.preparePreviewOfFile(at: badFile) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        let originalReadNotice = try XCTUnwrap(controller.currentAllNoticesForTesting().first(where: { $0.noticeGroupKey == "document-read" }))
        XCTAssertEqual(originalReadNotice.failureKind, .fileRead)
        XCTAssertTrue(originalReadNotice.incidentForTesting.codes.contains(IncidentCode(domain: NSCocoaErrorDomain, code: CocoaError.fileReadInapplicableStringEncoding.rawValue)))

        // Trigger "Open in FluxMarkdown" recovery -> size check succeeds, host launch fails.
        originalReadNotice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            controller.currentAllNoticesForTesting().contains(where: { $0.noticeGroupKey == "open-document" })
        })

        // BOTH notices exist: open-document on top, original document-read preserved underneath!
        let handoffNotice = try XCTUnwrap(controller.currentAllNoticesForTesting().first(where: { $0.noticeGroupKey == "open-document" }))
        XCTAssertTrue(controller.currentAllNoticesForTesting().contains(where: { $0 === originalReadNotice }))
        XCTAssertTrue(originalReadNotice.isHidden)

        // Dismissing the handoff error reveals the original decoding failure notice intact!
        handoffNotice.triggerCloseForTesting()
        XCTAssertFalse(originalReadNotice.isHidden)
        XCTAssertNotNil(originalReadNotice.superview)
    }

    // MARK: - Q-13: Shortening report notes during file selection rechecks over-limit decision and accepts valid package

    func testQ34_13_shorteningNotesDuringDocumentSelectionAcceptsPreviouslyOverLimitPackage() throws {
        let docFile = try makeTempMarkdown("a\tb\n", name: "exact.tsv")
        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = true
        let initialLongNotes = String(repeating: "N", count: 3_000)
        draft.notes = initialLongNotes

        let controller = IncidentReportWindow(draft: draft)
        openedWindows.append(controller)

        // Compute exact manifest.json overhead in O(1) using a tiny sample, adding 7 bytes for
        // 8-digit `"bytes": 2096xxxx` vs 1-digit `"bytes": 1`.
        let initialReport = draft.report
        let samplePkg = try FeedbackReproduction.prepare(
            source: "a",
            mode: "document",
            diagnostics: initialReport,
            incident: incident.id,
            originalURL: docFile,
            resources: [],
            provenance: "selected-at-report-time",
            sourceFormat: .tsv
        )
        let manifestBytes = (samplePkg.entries.first(where: { $0.name == "manifest.json" })?.data.count ?? 400) + 7
        let bigDocBytes = FeedbackReproduction.inputLimit - initialReport.utf8.count - manifestBytes + 400
        let bigDoc = String(repeating: "a", count: max(1, bigDocBytes))

        // Confirm initial combination actually exceeds budget, and shortened combination fits!
        XCTAssertEqual(
            FeedbackReproduction.fitsWithinPackageBudgetDetailed(
                source: bigDoc, mode: "document", diagnostics: initialReport,
                incident: incident.id, originalURL: docFile, resources: [],
                provenance: "selected-at-report-time", sourceFormat: .tsv
            ),
            .exceedsLimit
        )

        let workerStarted = DispatchSemaphore(value: 0)
        let releaseWorker = DispatchSemaphore(value: 0)
        controller.documentReaderForTesting = { _ in
            workerStarted.signal()
            releaseWorker.wait()
            return FeedbackReproduction.Snapshot(source: bigDoc)
        }

        controller.beginChooseDocumentForTesting(docFile)
        XCTAssertEqual(workerStarted.wait(timeout: .now() + 2.0), .success)

        // Shorten notes by ~2,990 ASCII bytes while the replacement worker is running!
        controller.simulateNotesEditForTesting("Short note")
        releaseWorker.signal()

        XCTAssertTrue(waitUntil(timeout: 5.0) { !controller.isReplacingDocumentForTesting })
        XCTAssertEqual(draft.materialContext?.document, bigDoc,
                       "Shortening notes while document read ran should trigger budget recheck and accept the now-fitting document")
        XCTAssertTrue(draft.includeDocument)
    }

    // MARK: - Q-14: Equivalent Unicode NFC->NFD edit expands UTF-8 bytes and triggers recheck preserving prior selection

    func testQ34_14_unicodeNFCtoNFDEditTriggersBudgetRecheckAndPreservesPriorSelection() throws {
        let priorFile = try makeTempMarkdown("# Prior Safe Doc\n", name: "prior.md")
        let newFile = try makeTempMarkdown("x\ty\n", name: "tight.tsv")

        let nfcNotes = String(repeating: "\u{00E9}", count: 150) // 150 * 2 = 300 UTF-8 bytes
        let nfdNotes = String(repeating: "e\u{0301}", count: 150) // 150 * 3 = 450 UTF-8 bytes (+150 bytes!)
        XCTAssertEqual(nfcNotes, nfdNotes, "Sanity: Swift String equality treats NFC and NFD as equal")
        XCTAssertEqual(nfdNotes.utf8.count - nfcNotes.utf8.count, 150)

        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = true
        draft.notes = nfcNotes
        draft.materialContext = .selectedAtReportTime(document: "# Prior Safe Doc\n", url: priorFile)

        let controller = IncidentReportWindow(draft: draft)
        openedWindows.append(controller)

        // Compute exact doc size in O(1) so NFC notes fit (+40 bytes spare) and NFD notes (+150 bytes) exceed!
        let nfcReport = draft.report
        let samplePkg = try FeedbackReproduction.prepare(
            source: "x",
            mode: "document",
            diagnostics: nfcReport,
            incident: incident.id,
            originalURL: newFile,
            resources: [],
            provenance: "selected-at-report-time",
            sourceFormat: .tsv
        )
        let manifestBytes = (samplePkg.entries.first(where: { $0.name == "manifest.json" })?.data.count ?? 400) + 7
        let tightDocBytes = FeedbackReproduction.inputLimit - nfcReport.utf8.count - manifestBytes - 40
        let tightDoc = String(repeating: "x", count: max(1, tightDocBytes))
        XCTAssertEqual(
            FeedbackReproduction.fitsWithinPackageBudgetDetailed(
                source: tightDoc, mode: "document", diagnostics: nfcReport,
                incident: incident.id, originalURL: newFile, resources: [],
                provenance: "selected-at-report-time", sourceFormat: .tsv
            ),
            .fits
        )

        let workerStarted = DispatchSemaphore(value: 0)
        let releaseWorker = DispatchSemaphore(value: 0)
        controller.documentReaderForTesting = { _ in
            workerStarted.signal()
            releaseWorker.wait()
            return FeedbackReproduction.Snapshot(source: tightDoc)
        }

        controller.beginChooseDocumentForTesting(newFile)
        XCTAssertEqual(workerStarted.wait(timeout: .now() + 2.0), .success)

        // Replace NFC notes with canonically equivalent NFD notes (+150 UTF-8 bytes!) while worker runs.
        controller.simulateNotesEditForTesting(nfdNotes)
        releaseWorker.signal()

        XCTAssertTrue(waitUntil(timeout: 5.0) { !controller.isReplacingDocumentForTesting })
        // MUST reject the now-oversized document and PRESERVE the prior safe selection!
        XCTAssertEqual(draft.materialContext?.document, "# Prior Safe Doc\n",
                       "NFC->NFD UTF-8 expansion must trigger recheck and preserve prior selection")
    }

    // MARK: - Q-15: Empty-prior attachment read errors show encoding/timeout guidance instead of 20 MB limit

    func testQ34_15_emptyPriorDocumentReadErrorsShowSpecificGuidanceNotSizeLimit() throws {
        let badFile = try makeTempBytes([0xEF, 0xBB, 0xBF, 0x00], name: "bad-enc.md")
        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let draft = IncidentDraft(incident)
        XCTAssertNil(draft.materialContext)

        let controller = IncidentReportWindow(draft: draft)
        openedWindows.append(controller)

        // 1. Encoding failure shows encoding guidance, NOT 20 MB limit guidance.
        controller.documentReaderForTesting = { _ in throw CocoaError(.fileReadInapplicableStringEncoding) }
        controller.beginChooseDocumentForTesting(badFile)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !controller.isReplacingDocumentForTesting })
        XCTAssertEqual(
            controller.attachmentInfoTextForTesting,
            ErrorFeedback.text("Could not read this document because its text encoding is not supported. Convert it to UTF-8 or choose another file.")
        )
        XCTAssertFalse(controller.attachmentInfoTextForTesting.contains("20 MB"))

        // 2. Timeout failure shows timeout guidance, NOT 20 MB limit guidance.
        controller.documentReaderForTesting = { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)) }
        controller.beginChooseDocumentForTesting(badFile)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !controller.isReplacingDocumentForTesting })
        XCTAssertEqual(
            controller.attachmentInfoTextForTesting,
            ErrorFeedback.text("Could not read the selected document in time. Try again or choose another file.")
        )
    }

    // MARK: - Q-16: Ordinary diagnostics opt-out displays .info banner across all 6 locales

    func testQ34_16_diagnosticsOptOutDisplaysInfoBannerToneAcrossAllSixLocales() {
        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        for locale in locales {
            LocalizationManager.apply(languageCode: locale)
            let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
            let draft = IncidentDraft(incident)
            draft.notes = "Short description"
            let controller = IncidentReportWindow(draft: draft)
            openedWindows.append(controller)

            XCTAssertEqual(controller.statusBannerToneForTesting, .info, "Expected .info with diagnostics included for \(locale)")

            controller.setIncludeDiagnosticsForTesting(false)
            XCTAssertEqual(
                controller.statusTextForTesting,
                ErrorFeedback.githubSubmissionDisclosure(includeDiagnostics: false),
                "Expected excluded disclosure text for \(locale)"
            )
            XCTAssertEqual(
                controller.statusBannerToneForTesting,
                .info,
                "Diagnostics opt-out must render with .info banner tone (not .warning) in \(locale)"
            )
        }
    }

    // MARK: - Q-17: ShortcutProbe preserves depth/node truncation flags when deadline expires after child count

    func testQ34_17_shortcutProbePreservesTruncationFlagsWhenDeadlineExpiresAfterChildCount() {
        // Case 1: Depth cap (depth == 10, childCount == 1) when deadline fires right after count.
        var clockTick = 0
        let depthReport = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 256,
            maxDepth: 0,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { clockTick >= 1 },
            checkFocus: { .unchanged },
            inspectNode: { _, budget in
                // Simulate AXUIElementGetAttributeValueCount returning count=1, then deadline expiring.
                let summary = QuickLookShortcutProbeScanner.evaluateChildCountWithoutFetching(
                    countErrorCode: 0,
                    childCount: 1,
                    budget: budget
                )
                clockTick = 1
                return QuickLookShortcutProbeScanner.NodeResult(
                    role: "AXWindow",
                    identifier: "",
                    childrenTruncatedByNodeCap: summary.truncatedByNodeCap,
                    childrenTruncatedByDepthCap: summary.truncatedByDepthCap,
                    childrenEnumerationFailed: summary.axErrorOccurred,
                    axErrorOccurred: summary.axErrorOccurred
                )
            },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )
        XCTAssertTrue(depthReport.truncatedByDeadline)
        XCTAssertTrue(depthReport.truncatedByDepthCap)
        XCTAssertTrue(depthReport.incompleteScan)

        // Case 2: Remaining child capacity == 0 with positive childCount when deadline fires right after count.
        var nodeClockTick = 0
        let nodeReport = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 1,
            maxDepth: 10,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { nodeClockTick >= 1 },
            checkFocus: { .unchanged },
            inspectNode: { _, budget in
                let summary = QuickLookShortcutProbeScanner.evaluateChildCountWithoutFetching(
                    countErrorCode: 0,
                    childCount: 3,
                    budget: budget
                )
                nodeClockTick = 1
                return QuickLookShortcutProbeScanner.NodeResult(
                    role: "AXWindow",
                    identifier: "",
                    childrenTruncatedByNodeCap: summary.truncatedByNodeCap,
                    childrenTruncatedByDepthCap: summary.truncatedByDepthCap,
                    childrenEnumerationFailed: summary.axErrorOccurred,
                    axErrorOccurred: summary.axErrorOccurred
                )
            },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )
        XCTAssertTrue(nodeReport.truncatedByDeadline)
        XCTAssertTrue(nodeReport.truncatedByNodeCap)
        XCTAssertTrue(nodeReport.incompleteScan)
    }
}
