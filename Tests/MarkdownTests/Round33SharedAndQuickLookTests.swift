import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 33 Wave R33-2 (Quick Look & Shared Core: Q-01..Q-17 + W-08 exportLimit).
final class Round33SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r33-shared")
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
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
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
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

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.test.r33.\(UUID().uuidString)"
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

    // MARK: - Q-01 (P1): Delayed diagram size preflight must not overwrite newer oversized Search result

    func testQ33_01_OlderDiagramSizeProbeCannotOverwriteNewerOversizedSearchObservation() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q33-01.md")
        try "# Q33-01\n```mermaid\ngraph TD\nA-->B\n```\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Pause Follow while file is under 32 MiB.
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: true)
        vc.fileReadTimeoutIntervalForTesting = 5.0

        let diagramProbeEntered = DispatchSemaphore(value: 0)
        let releaseDiagramProbe = DispatchSemaphore(value: 0)
        defer { releaseDiagramProbe.signal() }

        let smallSize: UInt64 = 1024
        let oversized: UInt64 = UInt64(BoundedFileReader.documentLimit) + 8192

        // Hold the diagram preflight probe returning the older small size.
        vc.readingLimitRecheckForTesting = { _ in
            diagramProbeEntered.signal()
            _ = releaseDiagramProbe.wait(timeout: .now() + 5.0)
            return smallSize
        }
        // Let the separate Cmd-F probe finish FIRST reporting >32 MiB.
        vc.searchSizeRecheckForTesting = { _ in oversized }
        var searchLaunches = 0
        vc.searchDocumentOutcomeOpener = { _, cb in
            searchLaunches += 1
            cb(.confirmed)
        }

        var diagramOutcome: DiagramOpenPreflightOutcome?
        vc.triggerPreflightDiagramOpenForTesting { outcome in
            diagramOutcome = outcome
        }
        XCTAssertEqual(diagramProbeEntered.wait(timeout: .now() + 2.0), .success)

        // Trigger Cmd-F probe while diagram probe is still delayed -> observes oversized FIRST!
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil { vc.previewFileSizeForTesting >= oversized },
                      "Search probe must record the newer oversized measurement first")
        XCTAssertEqual(searchLaunches, 0, "Oversized search probe must not launch host")

        // Now release the older delayed small-size diagram probe.
        releaseDiagramProbe.signal()
        XCTAssertTrue(waitUntil { diagramOutcome != nil })
        if case .oversized = diagramOutcome {
            // Expected!
        } else {
            XCTFail("Q33-01: Older small diagram probe must return .oversized after newer oversized probe, got \(String(describing: diagramOutcome))")
        }
        XCTAssertGreaterThanOrEqual(vc.previewFileSizeForTesting, oversized,
                                    "Q33-01: Older small diagram probe must not overwrite newer oversized measurement")
    }

    // MARK: - Q-02 (P1): Choosing a feedback document never runs budget scan on main thread


    // MARK: - Q-03 (P1): Finder reveal timeout captures recovery using cached preferences without blocking main thread

    @MainActor
    func testQ33_03_FinderRevealTimeoutPresentsRecoveryWithoutBlockingOnDiskPreferences() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("q33-03-prefs.plist")
        (["uiLanguage": "en"] as NSDictionary).write(to: prefsURL, atomically: true)
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: false)
        Thread.sleep(forTimeInterval: 0.02)
        (["uiLanguage": "de"] as NSDictionary).write(to: prefsURL, atomically: true)

        let stallGate = DispatchSemaphore(value: 0)
        defer { stallGate.signal() }
        var diskReadCalled = false
        store.diskDataReaderForTesting = { url in
            diskReadCalled = true
            _ = stallGate.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            useCachedInitialRead: true
        )
        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { pref }
        defer { ErrorFeedback.preferenceProvider = prevProvider }

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let fileURL = isolation.rootDirectory.appendingPathComponent("stalled-doc.md")
        try "# Stalled\n".write(to: fileURL, atomically: true, encoding: .utf8)

        DocumentFinderReveal.defaultTimeoutForTesting = 0.06
        let inspectorRelease = DispatchSemaphore(value: 0)
        defer { inspectorRelease.signal() }
        IncidentNotice.revealInspectorForTesting = { _ in
            _ = inspectorRelease.wait(timeout: .now() + 5.0)
            return .exists
        }

        let initialIncident = ErrorFeedback.capture(.fileRead, stage: "open-document", useCachedPreferences: true)
        let notice = IncidentNotice.attachDocumentHandoffFailure(
            to: hostView,
            incident: initialIncident,
            fileURL: fileURL,
            isOversized: false,
            unconfirmed: false
        )
        // Click "Reveal in Finder" -> inspector stalls -> 60ms timeout fires on main thread.
        // Recovery MUST mount promptly without releasing `stallGate` or calling disk preference reads!
        notice.performRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            hostView.subviews.compactMap { $0 as? IncidentNotice }.contains {
                $0.incidentForTesting.stage == "reveal-finder"
            }
        }, "Q33-03: Finder timeout must present reveal-finder recovery without waiting on blocked disk preferences")
        XCTAssertFalse(diskReadCalled, "Q33-03: Finder timeout recovery must use cached preferences on main thread without reading disk")
    }

    // MARK: - Q-04 (P2): Small-file growing in-place rewrite at cut == 0 must not return torn prefix as complete

    func testQ33_04_ReadTailAtCutZeroReReadsGrowingInPlaceRewriteInsteadOfReturningTornPrefix() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q33-04.md")
        try "old!".write(to: file, atomically: true, encoding: .utf8)

        // Rewrite the exact same inode in place from 4 bytes ("old!") to 8 bytes ("NEWSCOPE")
        // right before the final seek while window (1024) > file size (cut == 0).
        let snap = try PreviewFileReader.readTail(
            file,
            window: 1024,
            beforeFinalTailSeekForTesting: {
                let fh = try? FileHandle(forWritingTo: file)
                try? fh?.seek(toOffset: 0)
                try? fh?.write(contentsOf: Data("NEWSCOPE".utf8))
                try? fh?.close()
            }
        )
        XCTAssertEqual(snap.content, "NEWSCOPE", "Q33-04: Must not return 4-byte torn prefix 'NEWS' as a complete small file")
        XCTAssertEqual(snap.revision.size, 8)
        XCTAssertFalse(snap.changedDuringRead)
        XCTAssertFalse(snap.isTruncated)

        // Also test growth past window (4 bytes -> 2048 bytes with window 256): must flag overwrite risk!
        let fileOverflow = isolation.rootDirectory.appendingPathComponent("q33-04-overflow.md")
        try "old!".write(to: fileOverflow, atomically: true, encoding: .utf8)
        let bigRewrite = Data(String(repeating: "Z", count: 2048).utf8)
        let snapOverflow = try PreviewFileReader.readTail(
            fileOverflow,
            window: 256,
            beforeFinalTailSeekForTesting: {
                let fh = try? FileHandle(forWritingTo: fileOverflow)
                try? fh?.seek(toOffset: 0)
                try? fh?.write(contentsOf: bigRewrite)
                try? fh?.close()
            }
        )
        XCTAssertTrue(snapOverflow.changedDuringRead, "Q33-04: Unverifiable growth beyond window must mark changedDuringRead")
        XCTAssertTrue(snapOverflow.tailTruncatedOrReplaced, "Q33-04: Unverifiable growth beyond window must route through overwrite resample")
        XCTAssertEqual(snapOverflow.observedPostReadSize, 2048)
    }

    // MARK: - Q-05 (P2): Paused Follow search size-check timeout reports preflight-size failure with Reload recovery

    func testQ33_05_PausedFollowSearchSizeTimeoutReportsSizeCheckFailureWithReloadRecovery() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q33-05.md")
        try "# Q33-05\nSmall doc.\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)
        vc.searchSizeRecheckForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        var searchLaunches = 0
        vc.searchDocumentOutcomeOpener = { _, cb in
            searchLaunches += 1
            cb(.confirmed)
        }

        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil {
            vc.currentAllNoticesForTesting().contains {
                $0.failureKind == .search && $0.incidentForTesting.stage == "preflight-size"
            }
        }, "Q33-05: Paused Follow size check timeout must surface stage=preflight-size search failure")
        let notice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.failureKind == .search })
        XCTAssertEqual(notice.recoveryTitleKeyForTesting, "Reload", "Q33-05: Size check failure must offer Reload recovery")
        XCTAssertTrue(notice.incidentForTesting.codes.contains { $0.code == Int(ETIMEDOUT) })
        XCTAssertTrue(vc.hasLoadedPreviewFileSizeForTesting, "Q33-05: Must retain latest known stable size classification")
        XCTAssertEqual(searchLaunches, 0)
    }

    // MARK: - Q-06 (P2): Reading handoff success must not remove unrelated diagram Copy PNG preflight notice

    func testQ33_06_ReadingHandoffSuccessPreservesDiagramPreflightCopyPNGNotice() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q33-06.md")
        try "# Q33-06\n[rel](other.md)\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Pause Follow and simulate a failed diagram preflight-size notice alongside a reading preflight failure.
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: true)
        var shouldFailSize = true
        vc.readingLimitRecheckForTesting = { _ in
            if shouldFailSize {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            }
            return 256
        }
        var openCalls = 0
        vc.readingDocumentOutcomeOpener = { _, cb in
            openCalls += 1
            cb(.confirmed)
        }

        // Mount diagram preflight-size Copy PNG notice (same stage "preflight-size", kind .diagramExport).
        let diagramInc = ErrorFeedback.capture(.diagramExport, error: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)), stage: "preflight-size", useCachedPreferences: true)
        IncidentNotice.attach(
            to: vc.view,
            incident: diagramInc,
            recoveryTitle: "Copy PNG",
            recovery: {},
            dismissesOnRecovery: false,
            preserveOtherKinds: true,
            noticeGroupKey: "diagram-export"
        )

        // Trigger reading Open in FluxMarkdown -> fails size preflight -> mounts reading preflight notice.
        vc.triggerOpenInAppFromLinkFailureForTesting()
        XCTAssertTrue(waitUntil {
            vc.currentAllNoticesForTesting().contains {
                $0.failureKind == .fileRead && $0.incidentForTesting.stage == "preflight-size"
            }
        })

        // Retry reading Open in FluxMarkdown and let it succeed!
        shouldFailSize = false
        let readingPreflight = try XCTUnwrap(vc.currentAllNoticesForTesting().first {
            $0.failureKind == .fileRead && $0.incidentForTesting.stage == "preflight-size"
        })
        readingPreflight.performRecoveryForTesting()
        XCTAssertTrue(waitUntil { openCalls == 1 })

        // Reading preflight notice is gone, yet the unrelated diagram Copy PNG notice MUST survive!
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains {
            $0.failureKind == .fileRead && $0.incidentForTesting.stage == "preflight-size"
        })
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains {
            $0.failureKind == .diagramExport && $0.recoveryTitleKeyForTesting == "Copy PNG"
        }, "Q33-06: Successful reading retry must not remove unrelated diagram Copy PNG notice")
    }

    // MARK: - Q-07 (P2): Restarting Follow retires stale follow-status button and recovery never stops active Follow

    func testQ33_07_FollowStatusRecoveryDoesNotStopFreshlyRestartedFollow() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q33-07.md")
        try "# Q33-07\nLine 1\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(["paused": false, "selected": false, "copying": false], nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Start Follow, wait for initial tail render to finish, then fail 3 status probes to suspend Follow.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { vc.isFollowEnabledForTesting && !vc.hasActiveRenderOwnerForTesting })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        vc.evalScriptRunnerForTesting = { _, cb in cb(nil, NSError(domain: "WKErrorDomain", code: 4)) }
        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        XCTAssertTrue(waitUntil { !vc.isFollowEnabledForTesting })
        let staleNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first {
            $0.incidentForTesting.stage == "follow-status"
        })

        // Hold the restarted tail render so it stays in-flight while we check notice retirement & recovery click!
        let holdRestart = DispatchSemaphore(value: 0)
        defer { holdRestart.signal() }
        vc.evalScriptRunnerForTesting = { _, cb in cb(["paused": false, "selected": false, "copying": false], nil) }
        vc.reloadFileReaderForTesting = { url, _, _, _, _, _, _, _ in
            _ = holdRestart.wait(timeout: .now() + 5.0)
            return try PreviewFileReader.readTail(url, window: MarkdownPreviewPolicy.previewLimit)
        }

        // Restart Follow via toolbar: stale notice must retire immediately AND even invoking its
        // captured recovery closure must remain a harmless no-op instead of stopping Follow!
        vc.startFollowingForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting)
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "follow-status" },
                       "Q33-07: Restarting Follow must immediately retire stale follow-status notice")
        staleNotice.performRecoveryForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting,
                      "Q33-07: Clicking Follow Changes recovery while Follow is already active must never stop Follow")
        holdRestart.signal()
    }

    // MARK: - Q-08 (P2): Prose-only document never reports missing images when image analysis slots are blocked, and Follow defers image timeouts

    func testQ33_08_ProseOnlyDocumentNeverReportsMissingImagesAndFollowDefersImageTimeout() throws {
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = 1
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = 1

        // 1. Occupy the single physical image analysis slot with a timed-out image-bearing document.
        let blockedDoc = isolation.rootDirectory.appendingPathComponent("q33-08-blocked.md")
        try "# Blocked\n![pic](pic.png)\n".write(to: blockedDoc, atomically: true, encoding: .utf8)

        let blockerVC = makeIsolatedPreviewController()
        defer { blockerVC.viewWillDisappear() }
        blockerVC.imageAnalysisTimeoutIntervalForTesting = 0.06
        blockerVC.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        blockerVC.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }
        let slotOccupied = DispatchSemaphore(value: 0)
        let releaseSlot = DispatchSemaphore(value: 0)
        defer { releaseSlot.signal() }
        blockerVC.imageAnalysisRunnerForTesting = { url, _, _ in
            slotOccupied.signal()
            _ = releaseSlot.wait(timeout: .now() + 5.0)
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: url.deletingLastPathComponent(),
                prefixAliases: []
            )
        }
        let prepBlocker = expectation(description: "prep blocker")
        blockerVC.preparePreviewOfFile(at: blockedDoc) { _ in prepBlocker.fulfill() }
        wait(for: [prepBlocker], timeout: 5.0)
        blockerVC.webView?.stopLoading()
        blockerVC.deliverRendererReadyHandshakeForTesting()
        XCTAssertEqual(slotOccupied.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil { blockerVC.hasCommittedUsableRenderForTesting })

        // 2. Open a prose-only Markdown document while the slot is blocked -> NO .images notice!
        let proseDoc = isolation.rootDirectory.appendingPathComponent("q33-08-prose.md")
        try "# Just Prose\nNo images here at all.\n".write(to: proseDoc, atomically: true, encoding: .utf8)
        let proseVC = makeIsolatedPreviewController()
        defer { proseVC.viewWillDisappear() }
        proseVC.imageAnalysisTimeoutIntervalForTesting = 0.06
        proseVC.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        proseVC.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }
        let prepProse = expectation(description: "prep prose")
        proseVC.preparePreviewOfFile(at: proseDoc) { _ in prepProse.fulfill() }
        wait(for: [prepProse], timeout: 5.0)
        proseVC.webView?.stopLoading()
        proseVC.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { proseVC.hasCommittedUsableRenderForTesting })
        XCTAssertFalse(proseVC.currentAllNoticesForTesting().contains { $0.failureKind == .images },
                       "Q33-08: Prose-only document must never report missing images when analysis slots are busy")

        // 3. Open an image-bearing doc while Follow is active and analysis times out -> image warning deferred during Follow!
        let followDoc = isolation.rootDirectory.appendingPathComponent("q33-08-follow.md")
        try "# Follow Images\n![pic](pic.png)\n".write(to: followDoc, atomically: true, encoding: .utf8)
        let followVC = makeIsolatedPreviewController()
        defer { followVC.viewWillDisappear() }
        followVC.imageAnalysisTimeoutIntervalForTesting = 0.06
        followVC.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        followVC.evalScriptRunnerForTesting = { _, cb in cb(["paused": false, "selected": false, "copying": false], nil) }
        let prepFollow = expectation(description: "prep follow")
        followVC.preparePreviewOfFile(at: followDoc) { _ in prepFollow.fulfill() }
        wait(for: [prepFollow], timeout: 5.0)
        followVC.startFollowingForTesting()
        followVC.webView?.stopLoading()
        followVC.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { followVC.hasCommittedUsableRenderForTesting })
        XCTAssertTrue(followVC.isFollowEnabledForTesting)
        XCTAssertFalse(followVC.currentAllNoticesForTesting().contains { $0.failureKind == .images },
                       "Q33-08: Active Follow must defer image analysis timeout warnings just like scheme failures")
        releaseSlot.signal()
    }

    // MARK: - Q-09 (P2): Late appearance preference updates errorRegistry live mode while preserving local override

    func testQ33_09_LateAppearancePreferenceUpdatesFutureIncidentSettingsWhilePreservingLocalOverride() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q33-09.md")
        try "# Q33-09\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Freeze an initial incident under System appearance.
        let beforeIncident = vc.errorRegistryForTesting.nativeFailure(.mermaid, stage: "before-dark")
        XCTAssertEqual(beforeIncident.settings["preferredAppearanceMode"], "system")

        // Deliver a late preference refresh changing ONLY appearance to Dark.
        vc.triggerReconcileRefreshedPreferencesForTesting(["preferredAppearanceMode": "dark"], revision: 99)
        let afterIncident = vc.errorRegistryForTesting.nativeFailure(.math, stage: "after-dark")
        XCTAssertEqual(afterIncident.settings["preferredAppearanceMode"], "dark",
                       "Q33-09: Future incidents after late appearance preference must reflect Dark")
        XCTAssertEqual(beforeIncident.settings["preferredAppearanceMode"], "system",
                       "Q33-09: Earlier frozen incident must remain immutable")

        // Local toolbar toggle (dark -> system -> light) overrides preference; subsequent refresh must preserve local override!
        vc.toggleThemeForTesting() // dark -> system
        vc.toggleThemeForTesting() // system -> light
        vc.triggerReconcileRefreshedPreferencesForTesting(["preferredAppearanceMode": "dark"], revision: 100)
        let localOverrideIncident = vc.errorRegistryForTesting.nativeFailure(.renderer, stage: "after-local-toggle")
        XCTAssertEqual(localOverrideIncident.settings["preferredAppearanceMode"], "light",
                       "Q33-09: Local toolbar theme override must remain preserved")
    }

    // MARK: - Q-10 (P2): Continuing into Attach Materials after timed-out direct report keeps same operationID on unchanged retry


    // MARK: - Q-11 (P2): Late reply-tracking result must not clear a newer Open My Feedback failure


    // MARK: - Q-12 (P2): Attachment preparation maps size, disk-space, linked-resource, and missing-source errors distinctly


    // MARK: - Q-13 (P2): Submit button accessibility help reflects live diagnostics toggle even under truncated prefill


    // MARK: - Q-14 (P2): Copy Link fallback alerts reuse one draft with disclosure & diagnostics opt-out on both attempts


    // MARK: - Q-15 (P3): ShortcutProbe preserves truncatedByNodeCap when same child read exceeds deadline

    func testQ33_15_ShortcutProbePreservesNodeCapFlagWhenSameChildReadExceedsDeadline() {
        var expired = false
        let report = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 256,
            maxDepth: 10,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { expired },
            checkFocus: { .unchanged },
            inspectNode: { _, budget in
                XCTAssertEqual(budget.remainingChildCapacity, 255)
                let resolved = QuickLookShortcutProbeScanner.resolveChildrenSlice(
                    countErrorCode: 0,
                    childCount: 300,
                    budget: budget,
                    fetchSlice: { count in
                        // Simulate slice returning just after deadline expires.
                        expired = true
                        return (0, Array(1...count))
                    }
                )
                return QuickLookShortcutProbeScanner.NodeResult(
                    children: resolved.children,
                    childrenTruncatedByNodeCap: resolved.truncatedByNodeCap,
                    childrenTruncatedByDepthCap: resolved.truncatedByDepthCap,
                    childrenEnumerationFailed: resolved.axErrorOccurred,
                    axErrorOccurred: resolved.axErrorOccurred
                )
            },
            authenticatePID: { _ in (false, "", false) }
        )
        XCTAssertEqual(report.status, "inconclusive-scan")
        XCTAssertEqual(report.exitCode, 5)
        XCTAssertTrue(report.truncatedByDeadline, "Q33-15: Deadline expiry must be reported")
        XCTAssertTrue(report.truncatedByNodeCap, "Q33-15: Node-cap truncation from the same slice must not be lost on deadline break")
    }

    // MARK: - Q-16 (P3): Recovering feedback history merges excludedIssueOverflow and bounds merged exclusions to 64


    // MARK: - Q-17 (P3): Pending paths stay inside bounded high-water eviction order across consume/discard cycles

    func testQ33_17_PositionAndPlacementStoresBoundHighWaterMapsAcrossPendingConsumeAndDiscardCycles() throws {
        let posStore = DocumentPositionStore()
        let placeStore = DocumentWindowPlacementStore()
        let samplePlacement = try XCTUnwrap(SearchWindowPlacement(
            frame: NSRect(x: 10, y: 20, width: 800, height: 600),
            displayID: 1
        ))

        for cycle in 0..<5 {
            let pendingPath = "/tmp/q33-17-pending-\(cycle).md"
            let pendingURL = URL(fileURLWithPath: pendingPath)
            let seqA = DocumentPositionStore.nextArrivalSequence()
            let posID = posStore.setIfNewer(.line(10), for: pendingURL, canonicalPath: pendingPath, arrivalSequence: seqA)
            let placeID = placeStore.setIfNewer(samplePlacement, for: pendingURL, canonicalPath: pendingPath, arrivalSequence: seqA)
            XCTAssertNotNil(posID)
            XCTAssertNotNil(placeID)

            // Flood 260 distinct non-pending arrivals while `pendingPath` stays pending.
            for i in 0..<260 {
                let p = "/tmp/q33-17-other-\(cycle)-\(i).md"
                let u = URL(fileURLWithPath: p)
                let s = DocumentPositionStore.nextArrivalSequence()
                _ = posStore.recordArrivalIfNewer(for: u, canonicalPath: p, arrivalSequence: s)
                _ = placeStore.recordArrivalIfNewer(for: u, canonicalPath: p, arrivalSequence: s)
            }

            // Consume on even cycles, discard on odd cycles.
            if cycle % 2 == 0 {
                XCTAssertNotNil(posStore.consume(for: pendingURL, canonicalPath: pendingPath, allowBlockingResolve: false))
                XCTAssertNotNil(placeStore.consume(for: pendingURL, canonicalPath: pendingPath, allowBlockingResolve: false))
            } else {
                posStore.discard(for: pendingURL, id: posID!, canonicalPath: pendingPath, allowBlockingResolve: false)
                placeStore.discard(id: placeID!)
            }

            XCTAssertLessThanOrEqual(posStore.highWaterCountForTesting, 256,
                                     "Q33-17: Position store highWaterByPath must remain bounded to 256 when idle")
            XCTAssertEqual(posStore.highWaterCountForTesting, posStore.highWaterOrderCountForTesting)
            XCTAssertLessThanOrEqual(placeStore.highWaterCountForTesting, 256,
                                     "Q33-17: Placement store highWaterByPath must remain bounded to 256 when idle")
            XCTAssertEqual(placeStore.highWaterCountForTesting, placeStore.highWaterOrderCountForTesting)
        }
    }

    // MARK: - W-08 (Swift side): IncidentReason.exportLimit parses and freezes cleanly

    func testW33_08_ExportLimitReasonParsesAndCaptures() {
        XCTAssertEqual(IncidentReason(rawValue: "exportLimit"), .exportLimit)
        let inc = ErrorFeedback.capture(.diagramExport, reason: .exportLimit, stage: "export-diagram", useCachedPreferences: true)
        XCTAssertEqual(inc.reason, .exportLimit)
        XCTAssertTrue(inc.report.contains("exportLimit"))
    }
}
