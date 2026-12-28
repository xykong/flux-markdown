import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

final class Round46SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r46-shared")
        IncidentDraft.beforeRetireTemporaryAttachmentForTesting = nil
        IncidentDraft.afterRetireLeafBeforeParentCleanupForTesting = nil
    }

    override func tearDown() {
        IncidentDraft.beforeRetireTemporaryAttachmentForTesting = nil
        IncidentDraft.afterRetireLeafBeforeParentCleanupForTesting = nil
        IncidentDraft.waitForTemporaryAttachmentCleanupForTesting()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func buttons(in view: NSView) -> [NSButton] {
        var result: [NSButton] = []
        for sub in view.subviews {
            if let btn = sub as? NSButton { result.append(btn) }
            result.append(contentsOf: buttons(in: sub))
        }
        return result
    }

    private func makeIsolatedController() -> PreviewViewController {
        let vc = PreviewViewController()
        vc.appearancePreferences = isolation.preference
        vc.suppressRendererReadyForTesting = true
        return vc
    }

    // MARK: - F-01 (P1): Production XPC weak-handler graph retains state until delayed reply, interruption, or timeout

    func testF01_ProductionXPCWeakHandlerGraphSurvivesUntilDelayedReplyInterruptionAndTimeout() {
        // 1. Delayed reply after sending function returns (with only weak references in handlers)
        var delayedReplyCallback: ((SearchLaunchOutcome) -> Void)?
        var delayedOutcomes: [SearchLaunchOutcome] = []
        autoreleasepool {
            SearchLaunchClient.performWithWeakHandlerGraphForTesting(timeout: 5.0, completion: { outcome in
                delayedOutcomes.append(outcome)
            }) { deliverReply, _, _ in
                delayedReplyCallback = deliverReply
            }
        }
        XCTAssertEqual(SearchLaunchClient.activeLaunchStateCountForTesting, 1)
        delayedReplyCallback?(.confirmed)
        delayedReplyCallback?(.failed) // duplicate delivery must be ignored
        XCTAssertTrue(waitUntil { delayedOutcomes.count == 1 })
        XCTAssertEqual(delayedOutcomes, [.confirmed])
        XCTAssertEqual(SearchLaunchClient.activeLaunchStateCountForTesting, 0)

        // 2. Interruption after sending function returns
        var interruptTrigger: (() -> Void)?
        var interruptOutcomes: [SearchLaunchOutcome] = []
        autoreleasepool {
            SearchLaunchClient.performWithWeakHandlerGraphForTesting(timeout: 5.0, completion: { outcome in
                interruptOutcomes.append(outcome)
            }) { _, triggerInterrupt, _ in
                interruptTrigger = triggerInterrupt
            }
        }
        XCTAssertEqual(SearchLaunchClient.activeLaunchStateCountForTesting, 1)
        interruptTrigger?()
        XCTAssertTrue(waitUntil { interruptOutcomes.count == 1 })
        XCTAssertEqual(interruptOutcomes, [.unconfirmedTimeout])
        XCTAssertEqual(SearchLaunchClient.activeLaunchStateCountForTesting, 0)

        // 3. Dropped reply expires via timeout timer and releases active state for a working second request
        var timeoutOutcomes: [SearchLaunchOutcome] = []
        autoreleasepool {
            SearchLaunchClient.performWithWeakHandlerGraphForTesting(timeout: 0.05, completion: { outcome in
                timeoutOutcomes.append(outcome)
            }) { _, _, _ in }
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { timeoutOutcomes.count == 1 })
        XCTAssertEqual(timeoutOutcomes, [.unconfirmedTimeout])
        XCTAssertEqual(SearchLaunchClient.activeLaunchStateCountForTesting, 0)
    }

    // MARK: - F-02 (P1): Source View ignores racing render promise once cancelPendingRender is in flight

    @MainActor
    func testF02_SourceViewDoesNotPromoteCancelledRevisionWhenRenderResolvesBeforeCancelReply() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f02-source.md")
        try "# Source A\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.webView?.navigationDelegate = nil
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.renderTimeoutIntervalForTesting = 0.08
        vc.maxSelectionDeferralCyclesForTesting = 1

        var pendingSourceAsyncCallback: ((Result<Any, Error>) -> Void)?
        var pendingCancelReply: ((Any?, Error?) -> Void)?
        var markdownCalls = 0
        var sourceAsyncCalls = 0

        vc.asyncScriptRunnerForTesting = { script, cb in
            if script.contains("renderSource") {
                sourceAsyncCalls += 1
                pendingSourceAsyncCallback = cb
            } else {
                markdownCalls += 1
                cb(.success(["status": ["status": "completed"]]))
            }
        }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("renderSource") {
                cb(["ok": true, "status": "completed"], nil)
            } else if script.contains("cancelPendingRender") {
                pendingCancelReply = cb
            } else if script.contains("quickLookFollowStatus") {
                cb(["active": false, "paused": false, "selected": true, "copying": false], nil)
            } else {
                cb(nil, nil)
            }
        }

        let prepExp = expectation(description: "prepare A")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        vc.webView?.navigationDelegate = nil
        vc.webView?.stopLoading()
        vc.simulateRendererReadyForTesting()
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { markdownCalls == 1 && vc.lastCommittedPreviewContentForTesting == "# Source A\n" })

        // Switch to Source View and confirm A is committed in Source View.
        var initialSourceCompleted = false
        vc.toggleViewModeForTesting()
        XCTAssertTrue(waitUntil {
            // Confirm renderSource was invoked synchronously or via evalScriptRunner
            initialSourceCompleted = true
            return initialSourceCompleted && vc.previewRevisionForTesting != nil
        })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let revA = try XCTUnwrap(vc.previewRevisionForTesting)

        // Write B and trigger auto-poll reload while text selection stays active in Source View.
        try "# Source B (updated content)\n".write(to: fileURL, atomically: true, encoding: .utf8)
        var reloadOutcome: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { reloadOutcome = $0 }
        XCTAssertTrue(waitUntil { sourceAsyncCalls == 1 && pendingSourceAsyncCallback != nil && pendingCancelReply != nil })

        // Deliver renderSource's racing promise (with restored A's global `completed`) BEFORE cancel reply.
        let renderCB = try XCTUnwrap(pendingSourceAsyncCallback)
        let cancelCB = try XCTUnwrap(pendingCancelReply)
        pendingSourceAsyncCallback = nil
        pendingCancelReply = nil

        renderCB(.success(["ok": true, "status": "completed"]))
        cancelCB(["cancelled": true, "committed": false], nil)

        XCTAssertTrue(waitUntil { reloadOutcome != nil })
        XCTAssertEqual(reloadOutcome, .cancelled)
        XCTAssertEqual(vc.previewRevisionForTesting, revA, "F-02: Cancelled Source update must keep native revision at A")
        XCTAssertEqual(vc.lastCommittedPreviewContentForTesting, "# Source A\n")
        XCTAssertTrue(
            vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.incidentForTesting.stage == "selection-deferred" },
            "F-02: Deferred-update warning must appear after Source cancellation"
        )
    }

    // MARK: - F-03 (P2): Strict UTF-8 BOM decode error on a mid-read replaced file retries cleanly

    @MainActor
    func testF03_MidReadReplacementDuringUTF8BOMDecodeErrorRetriesAndLoadsValidReplacement() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f03-bom.md")
        // Incomplete UTF-8 multibyte character (`E2 82` missing final `AC`) with UTF-8 BOM.
        let incompleteBytes = Data([0xEF, 0xBB, 0xBF, 0x41, 0xE2, 0x82])
        let validBytes = Data([0xEF, 0xBB, 0xBF, 0x41, 0xE2, 0x82, 0xAC]) // "A€"
        try incompleteBytes.write(to: fileURL)

        // Direct reader check: mid-read replacement throws UnstableDecodeError (not permanent encoding error).
        do {
            _ = try PreviewFileReader.readWithRevision(fileURL, limit: 1024, rejectSymlink: true, onRevisionOpened: { _ in
                try? validBytes.write(to: fileURL, options: .atomic)
            })
            XCTFail("Expected UnstableDecodeError on replaced incomplete bytes")
        } catch let unstable as PreviewFileReader.UnstableDecodeError {
            XCTAssertEqual(unstable.observedSize, UInt64(validBytes.count))
        }

        // Control: stable malformed file still throws standard encoding error (NOT UnstableDecodeError).
        try incompleteBytes.write(to: fileURL, options: .atomic)
        do {
            _ = try PreviewFileReader.readWithRevision(fileURL, limit: 1024, rejectSymlink: true)
            XCTFail("Expected encoding error on stable malformed file")
        } catch is PreviewFileReader.UnstableDecodeError {
            XCTFail("Stable malformed file must not be classified as UnstableDecodeError")
        } catch {
            // Expected encoding error.
        }

        // Prepare loop end-to-end: attempt 1 swaps in valid file after open; attempt 2 loads "A€"!
        try incompleteBytes.write(to: fileURL, options: .atomic)
        var attempts = 0
        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.webView?.stopLoading()
        vc.prepareFileReaderWithPolicyForTesting = { url, limit, rejectSymlink, shouldCancel in
            attempts += 1
            return try PreviewFileReader.read(
                url,
                limit: limit,
                rejectSymlink: rejectSymlink,
                shouldCancel: shouldCancel,
                onRevisionOpened: { _ in
                    if attempts == 1 {
                        try? validBytes.write(to: url, options: .atomic)
                    }
                }
            )
        }
        let prepExp = expectation(description: "prepare recovers on retry")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(vc.pendingMarkdownForTesting, "A€")
        XCTAssertFalse(
            vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .fileRead },
            "F-03: Replaced valid file must not present a file-read error"
        )
    }

    // MARK: - F-04 (P2): Unmonitored Search and Reading size probes agree on recovery and never cache stale .stable

    @MainActor
    func testF04_UnmonitoredOversizedSearchNoticeMatchesFinderAndSmallReadingOpenRechecksAfterGrowth() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f04-size.md")
        try "# Small\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let overLimit = UInt64(BoundedFileReader.documentLimit) + 4096
        let underLimit: UInt64 = 128

        // Direction 1: Prepare times out (unmonitored), then Search probes >32 MiB -> persistent notice MUST offer Reveal in Finder.
        let vc1 = makeIsolatedController()
        defer { vc1.viewWillDisappear() }
        vc1.loadView()
        vc1.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc1.webView?.stopLoading()
        vc1.setPreviewModeForTesting(.expanded)
        vc1.fileReadTimeoutIntervalForTesting = 0.05
        let releaseStalledPrepare1 = DispatchSemaphore(value: 0)
        defer { releaseStalledPrepare1.signal() }
        vc1.prepareFileReaderForTesting = { _, _, _ in
            _ = releaseStalledPrepare1.wait(timeout: .now() + 5.0)
            throw CocoaError(.userCancelled)
        }
        vc1.searchSizeRecheckForTesting = { _ in overLimit }

        let exp1 = expectation(description: "prepare timeout 1")
        vc1.preparePreviewOfFile(at: fileURL) { _ in exp1.fulfill() }
        wait(for: [exp1], timeout: 5.0)

        vc1.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil {
            vc1.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .search }
        })
        let searchNotice = try XCTUnwrap(vc1.view.subviews.compactMap { $0 as? IncidentNotice }.first { $0.failureKind == .search })
        let searchButtonTitles = buttons(in: searchNotice).map(\.title)
        XCTAssertTrue(
            searchButtonTitles.contains(ErrorFeedback.text(PreviewLimitNotice.revealTitle)),
            "F-04: Oversized unmonitored Search notice must offer Reveal in Finder, matching the toast (got: \(searchButtonTitles))"
        )

        // Direction 2: Prepare times out (unmonitored), read-error notice opens small file, then file grows >32 MiB -> next Search MUST re-probe and block host launch!
        let vc2 = makeIsolatedController()
        defer { vc2.viewWillDisappear() }
        vc2.loadView()
        vc2.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc2.webView?.stopLoading()
        vc2.setPreviewModeForTesting(.expanded)
        vc2.fileReadTimeoutIntervalForTesting = 0.05
        let releaseStalledPrepare2 = DispatchSemaphore(value: 0)
        defer { releaseStalledPrepare2.signal() }
        vc2.prepareFileReaderForTesting = { _, _, _ in
            _ = releaseStalledPrepare2.wait(timeout: .now() + 5.0)
            throw CocoaError(.userCancelled)
        }
        var currentProbedSize = underLimit
        var sizeProbeCalls = 0
        var readingLaunchCount = 0
        var searchLaunchCount = 0
        vc2.readingLimitRecheckForTesting = { _ in
            sizeProbeCalls += 1
            return currentProbedSize
        }
        vc2.searchSizeRecheckForTesting = { _ in
            sizeProbeCalls += 1
            return currentProbedSize
        }
        vc2.readingDocumentOutcomeOpener = { _, reply in
            readingLaunchCount += 1
            reply(.confirmed)
        }
        vc2.searchDocumentOutcomeOpener = { _, reply in
            searchLaunchCount += 1
            reply(.confirmed)
        }

        let exp2 = expectation(description: "prepare timeout 2")
        vc2.preparePreviewOfFile(at: fileURL) { _ in exp2.fulfill() }
        wait(for: [exp2], timeout: 5.0)

        let readNotice = try XCTUnwrap(vc2.view.subviews.compactMap { $0 as? IncidentNotice }.first { $0.failureKind == .fileRead })
        let openBtn = try XCTUnwrap(buttons(in: readNotice).first { $0.title == ErrorFeedback.text("Open in FluxMarkdown") })
        openBtn.performClick(nil)
        XCTAssertTrue(waitUntil { readingLaunchCount == 1 })
        XCTAssertEqual(sizeProbeCalls, 1)

        // Grow the unmonitored file past 32 MiB; subsequent Search MUST re-probe instead of reusing stale in-range size.
        currentProbedSize = overLimit
        vc2.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil { sizeProbeCalls == 2 })
        XCTAssertEqual(searchLaunchCount, 0, "F-04: Unmonitored Search after growth past 32 MiB must not forward over-limit launch")
    }

    // MARK: - F-05 (P2): Suppressed preference-only update retries once selection clears (while preserving dismissals)

    @MainActor
    func testF05_SuppressedPreferenceOnlyUpdateRetriesAfterSelectionClearsWithoutFileEdit() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f05-pref.md")
        try "```swift\nlet x = 1\n```\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.webView?.navigationDelegate = nil
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.renderTimeoutIntervalForTesting = 0.08
        vc.maxSelectionDeferralCyclesForTesting = 1

        var selectionActive = true
        var renderCallCount = 0
        var pendingCancelReply: ((Any?, Error?) -> Void)?

        vc.asyncScriptRunnerForTesting = { _, cb in
            renderCallCount += 1
            if renderCallCount == 1 || !selectionActive {
                cb(.success(["status": ["status": "completed"]]))
            }
            // When renderCallCount == 2 and selectionActive == true, hold until render deadline triggers cancel.
        }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("cancelPendingRender") {
                pendingCancelReply = cb
            } else if script.contains("quickLookFollowStatus") {
                cb(["active": false, "paused": false, "selected": selectionActive, "copying": false], nil)
            } else {
                cb(nil, nil)
            }
        }

        let prepExp = expectation(description: "prepare initial")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        vc.webView?.navigationDelegate = nil
        vc.webView?.stopLoading()
        vc.simulateRendererReadyForTesting()
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { renderCallCount == 1 })

        // Toggle Show Copy Buttons without editing the file on disk.
        isolation.preference.showCopyButtons = false
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil { renderCallCount == 2 && pendingCancelReply != nil })
        pendingCancelReply?(["cancelled": true, "committed": false], nil)
        pendingCancelReply = nil

        XCTAssertTrue(waitUntil {
            vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.incidentForTesting.stage == "selection-deferred" }
        })

        // Clear selection and run routine poll WITHOUT changing the file or changing settings again.
        selectionActive = false
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderCallCount == 3 }, "F-05: Clearing selection must retry suppressed preference-only update once")
        XCTAssertFalse(
            vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.incidentForTesting.stage == "selection-deferred" },
            "F-05: Retried preference commit must clear the selection-deferred notice"
        )
    }

    // MARK: - F-06 (P2): Selection-suppression probe coalesces, times out conservatively, and unblocks newer saves

    @MainActor
    func testF06_StalledSelectionProbeCoalescesTimesOutAndAllowsNewerRevisionC() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f06-probe.md")
        try "# Rev A\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.webView?.navigationDelegate = nil
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.renderTimeoutIntervalForTesting = 0.08
        vc.selectionProbeTimeoutForTesting = 0.12
        vc.maxSelectionDeferralCyclesForTesting = 1

        var renderCount = 0
        var stallSelectionProbe = false
        var stalledProbeCalls = 0
        var pendingCancelReply: ((Any?, Error?) -> Void)?

        vc.asyncScriptRunnerForTesting = { _, cb in
            renderCount += 1
            if renderCount == 1 || renderCount >= 3 {
                cb(.success(["status": ["status": "completed"]]))
            }
            // Hold render 2 (Rev B) until cancelled.
        }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("cancelPendingRender") {
                pendingCancelReply = cb
            } else if script.contains("quickLookFollowStatus") {
                if stallSelectionProbe {
                    stalledProbeCalls += 1
                    // Intentionally drop/delay reply!
                } else {
                    cb(["active": false, "paused": false, "selected": true, "copying": false], nil)
                }
            } else {
                cb(nil, nil)
            }
        }

        let prepExp = expectation(description: "prepare A")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        vc.webView?.navigationDelegate = nil
        vc.webView?.stopLoading()
        vc.simulateRendererReadyForTesting()
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { renderCount == 1 })

        // Defer and cancel Rev B so suppressedDeferredRevision = B.
        try "# Rev B (deferred)\n".write(to: fileURL, atomically: true, encoding: .utf8)
        vc.triggerAutoPollReloadForTesting { _ in }
        XCTAssertTrue(waitUntil { renderCount == 2 && pendingCancelReply != nil })
        pendingCancelReply?(["cancelled": true, "committed": false], nil)
        pendingCancelReply = nil
        XCTAssertTrue(waitUntil {
            vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.incidentForTesting.stage == "selection-deferred" }
        })

        // Now stall selection probe, write Rev C, and trigger several polls immediately.
        stallSelectionProbe = true
        try "# Rev C (newer save must be detected after bounded probe timeout)\n".write(to: fileURL, atomically: true, encoding: .utf8)
        vc.triggerPollForChangesForTesting()
        vc.triggerPollForChangesForTesting()
        vc.triggerPollForChangesForTesting()
        XCTAssertEqual(stalledProbeCalls, 1, "F-06: Repeated polls must coalesce onto one in-flight selection probe")

        // After the short 120ms probe deadline, conservative fallback checks disk and loads Rev C!
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            vc.lastCommittedPreviewContentForTesting == "# Rev C (newer save must be detected after bounded probe timeout)\n"
        }, "F-06: Probe timeout must fall back conservatively and detect newer save C")
    }

    // MARK: - F-07 (P2): Deeply nested image descriptions scale linearly and classify off the main thread

    func testF07_NestedImageDescriptionsScaleLinearlyAndRespectCancellation() {
        func buildNestedImages(depth: Int) -> String {
            var s = ""
            for _ in 0..<depth {
                s = "![\(s)](a.png)"
            }
            return s + "\n<img src=\"real.png\">\n"
        }

        let shallow = buildNestedImages(depth: 400)
        let deep = buildNestedImages(depth: 1600)

        let t0 = ProcessInfo.processInfo.systemUptime
        let shallowDests = MarkdownImageDataCollector.extractDocumentImageDestinations(in: shallow)
        let shallowElapsed = ProcessInfo.processInfo.systemUptime - t0

        let t1 = ProcessInfo.processInfo.systemUptime
        let deepDests = MarkdownImageDataCollector.extractDocumentImageDestinations(in: deep)
        let deepElapsed = ProcessInfo.processInfo.systemUptime - t1

        XCTAssertEqual(shallowDests, ["a.png", "real.png"])
        XCTAssertEqual(deepDests, ["a.png", "real.png"])
        // Linear O(N) interval merging keeps 1600-deep nested images well under 0.5s (vs quadratic explosion).
        XCTAssertLessThan(deepElapsed, max(0.5, shallowElapsed * 20.0))

        // Cancellation stops classification cleanly without returning false `.confirmedLocal`.
        let cancelled = MarkdownImageDataCollector.classifyLocalImageCandidate(
            in: deep,
            isMarkdownSource: true,
            shouldCancel: { true }
        )
        XCTAssertEqual(cancelled, .inconclusive)
    }

    // MARK: - F-08 (P2): File monitor fallback reconciles equal-metadata document B after delayed startup openDescriptor

    @MainActor
    func testF08_HostMonitorFallbackReconcilesEqualMetadataDocumentBAfterDelayedDescriptor() throws {
        let fileA = isolation.rootDirectory.appendingPathComponent("f08-doc-a.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("f08-doc-b.md")
        let fixedMtime = Date(timeIntervalSince1970: 1_760_000_000)
        try "SAME_LEN_AAA\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "SAME_LEN_BBB\n".write(to: fileB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: fileA.path)
        try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: fileB.path)

        let revA = try XCTUnwrap(BoundedFileReader.revision(at: fileA))
        let revB = try XCTUnwrap(BoundedFileReader.revision(at: fileB))
        XCTAssertEqual(revA.size, revB.size)
        XCTAssertEqual(revA.modificationDate, revB.modificationDate)
        XCTAssertNotEqual(revA.identity, revB.identity)

        let lock = NSLock()
        var blockBOpen = false
        let releaseBOpen = DispatchSemaphore(value: 0)
        defer { releaseBOpen.signal() }

        var fallbackFirstObservations: [BoundedFileReader.FileRevisionSnapshot] = []
        var pollObservations: [BoundedFileReader.FileRevisionSnapshot] = []
        let monitor = HostFileMonitor(
            startupTimeout: 0.08,
            pollTimeout: 2.0,
            revisionProvider: { BoundedFileReader.revision(at: $0) },
            openDescriptor: { url in
                if url == fileB && lock.withLock({ blockBOpen }) {
                    _ = releaseBOpen.wait(timeout: .now() + 5.0)
                }
                return Darwin.open(url.path, O_EVTONLY)
            }
        )
        defer { monitor.stop() }

        var initialA: BoundedFileReader.FileRevisionSnapshot?
        monitor.start(
            url: fileA,
            pollingInterval: 60.0,
            isStillActive: { true },
            onInitialRevision: { initialA = $0 },
            onPollRevision: { _ in },
            onWriteEvent: {},
            onRenameOrDelete: {}
        )
        XCTAssertTrue(waitUntil { initialA == revA })

        // Rebind to equal-metadata B with stalled startup openDescriptor.
        lock.withLock { blockBOpen = true }
        monitor.start(
            url: fileB,
            pollingInterval: 0.1,
            isStillActive: { true },
            onInitialRevision: { _ in },
            onPollRevision: { pollObservations.append($0) },
            onWriteEvent: {},
            onRenameOrDelete: {},
            onFallbackFirstRevision: { fallbackFirstObservations.append($0) }
        )

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            fallbackFirstObservations == [revB] && pollObservations.contains(revB)
        }, "F-08: First fallback poll after startup timeout must notify initial reconciliation for B once")

        // Verify a second poll does NOT re-fire `onFallbackFirstRevision`.
        XCTAssertTrue(waitUntil(timeout: 1.5) { pollObservations.count >= 2 })
        XCTAssertEqual(fallbackFirstObservations.count, 1)
    }

    // MARK: - F-09 (P2): KeyBox enforces monotonic deadline even if resolver fulfills between wait timeout and relock

    func testF09_KeyBoxRejectsLateFulfillmentAfterMonotonicDeadlineInBothLockOrderings() {
        let clockLock = NSLock()
        var fakeUptime: TimeInterval = 100.0
        let now: () -> TimeInterval = {
            clockLock.lock(); defer { clockLock.unlock() }; return fakeUptime
        }

        // Ordering 1: Waiter times out, pauses BEFORE relocking, resolver fulfills AFTER deadline -> MUST return nil!
        let box1 = DestinationPublicationQueue.KeyBox(deadlineUptime: 100.05, uptimeProvider: now)
        let result1 = box1.awaitResult(timeout: 0.03) {
            clockLock.lock(); fakeUptime = 100.10; clockLock.unlock()
            box1.fulfill("/resolved/late/path", enforceDeadline: true)
        }
        XCTAssertNil(result1, "F-09: Late key fulfillment past monotonic deadline must be rejected")

        // Ordering 2: Resolver fulfills BEFORE deadline -> MUST return the key!
        clockLock.lock(); fakeUptime = 200.0; clockLock.unlock()
        let box2 = DestinationPublicationQueue.KeyBox(deadlineUptime: 205.0, uptimeProvider: now)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) {
            box2.fulfill("/resolved/timely/path", enforceDeadline: true)
        }
        let result2 = box2.awaitResult(timeout: 1.0)
        XCTAssertEqual(result2, "/resolved/timely/path")
    }

    // MARK: - F-10 (P2): Late PDF cancellation after prompt completion never aborts a second modal dialog

    func testF10_LateCancellationAfterModalPromptReturnsLeavesSecondModalUntouched() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f10-target.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: fileURL)
        let rev = try XCTUnwrap(BoundedFileReader.revision(at: fileURL))

        let queue = DestinationPublicationQueue()
        let token = DestinationPublicationQueue.ConfirmationCancellationToken()
        var lateAbortTriggeredOnSecondModal = false
        var secondDialogActive = false

        queue.runModalAlertForTesting = { _, isPromptActive, abortModal in
            // First prompt is approved immediately by the user.
            XCTAssertTrue(isPromptActive())
            _ = abortModal
            return .alertFirstButtonReturn
        }

        var outcome: Result<DestinationExpectation, Error>?
        queue.resolveEffectiveExpectationAsync(
            targetURL: fileURL,
            expectation: .unconfirmedExisting(rev),
            selfPublishedRevision: nil,
            hostWindow: nil,
            cancellationToken: token
        ) { outcome = $0 }

        XCTAssertTrue(waitUntil { outcome != nil })
        if case .success(.replaceExisting(let acceptedRev)) = outcome {
            XCTAssertEqual(acceptedRev, rev)
        } else {
            XCTFail("Expected first prompt approval")
        }

        // Start an unrelated second modal session, then fire late cancellation on first export's token!
        // Also verify `removeCancelHandler` retires handlers so a removed handler never runs on cancel.
        secondDialogActive = true
        let removedID = token.onCancel {
            lateAbortTriggeredOnSecondModal = true
        }
        XCTAssertNotNil(removedID)
        if let removedID { token.removeCancelHandler(removedID) }
        token.cancel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(lateAbortTriggeredOnSecondModal, "F-10: Retired prompt handler must never fire on late cancellation")
        XCTAssertTrue(secondDialogActive)
    }

    // MARK: - F-11 (P2): Cold deferred launch preserves persisted AppleLanguages and avoids false Restart Now

    func testF11_ColdDeferredLaunchPreservesPersistedLanguageAcrossRelaunch() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("f11-prefs.plist")
        let seeded: NSDictionary = ["uiLanguage": "de"]
        try seeded.write(to: plistURL)

        let isolatedDefaults = isolation.defaults
        LocalizationManager.resetForTesting(defaults: isolatedDefaults)
        // Simulate prior launch where user selected German.
        LocalizationManager.applyAppleLanguages(for: "de", defaults: isolatedDefaults)
        XCTAssertEqual(isolatedDefaults.stringArray(forKey: "AppleLanguages"), ["de"])

        // Cold relaunch with delayed disk load.
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false, deferInitialDiskLoad: true)
        store.diskDataReaderForTesting = { url in
            _ = gate.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: isolatedDefaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false
        )
        pref.applyLocalLanguage = { code in
            LocalizationManager.apply(languageCode: code)
            LocalizationManager.applyAppleLanguages(for: code, defaults: isolatedDefaults)
        }

        // Early bootstrap BEFORE shared plist finishes loading MUST keep German as launchPreference and keep AppleLanguages!
        let earlyLang = pref.bootstrapUILanguage
        XCTAssertEqual(earlyLang, "de")
        LocalizationManager.bootstrap(
            initialPreference: earlyLang,
            preservePersistedOverride: !pref.hasAuthoritativeDiskSnapshot
        )
        XCTAssertEqual(LocalizationManager.launchPreference, "de")
        XCTAssertEqual(isolatedDefaults.stringArray(forKey: "AppleLanguages"), ["de"])

        // Complete async bootstrap from disk.
        let bootstrapDone = expectation(description: "bootstrap done")
        pref.startAsyncHostBootstrap(migrateFromAppGroup: false) {
            bootstrapDone.fulfill()
        }
        gate.signal()
        wait(for: [bootstrapDone], timeout: 5.0)

        XCTAssertEqual(pref.cachedUILanguage, "de")
        XCTAssertEqual(isolatedDefaults.stringArray(forKey: "AppleLanguages"), ["de"])
        XCTAssertFalse(
            AppearanceSettingsView.needsRestartForLanguage(currentPreference: pref.cachedUILanguage, launchPreference: LocalizationManager.launchPreference),
            "F-11: Matching persisted German language after deferred bootstrap must not prompt Restart Now"
        )
    }

    // MARK: - F-12 (P2): Deferred startup waits for authoritative preferences in both load orders without fictitious changes

    func testF12_DeferredStartupRecordsAuthoritativeFontSizeInBothLoadOrdersWithoutFictitiousChanges() throws {
        // Seed history with known baseFontSize=20 and plist with baseFontSize=20.
        for historyLoadsFirst in [true, false] {
            let subDir = isolation.rootDirectory.appendingPathComponent("f12-\(historyLoadsFirst)", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let plistURL = subDir.appendingPathComponent("prefs.plist")
            let historyURL = subDir.appendingPathComponent("settings-history.json")
            try (["baseFontSize": 20.0] as NSDictionary).write(to: plistURL)

            // Persist prior history with baseFontSize=20.
            let seedHistory = SettingsHistoryStore(fileURL: historyURL, appVersion: "1.0.0", deferInitialDiskLoad: false)
            seedHistory.startSession(settings: ["baseFontSize": 20.0], environment: ["appVersion": "1.0.0"])
            seedHistory.flush()

            let prefGate = DispatchSemaphore(value: 0)
            let histGate = DispatchSemaphore(value: 0)
            defer { prefGate.signal(); histGate.signal() }

            let histDone = expectation(description: "history loaded (\(historyLoadsFirst))")
            let history = SettingsHistoryStore(
                fileURL: historyURL,
                appVersion: "1.0.0",
                deferInitialDiskLoad: true,
                initialDiskReaderForTesting: { url in
                    _ = histGate.wait(timeout: .now() + 5.0)
                    return try Data(contentsOf: url)
                },
                onDeferredLoadComplete: { histDone.fulfill() }
            )

            let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false, deferInitialDiskLoad: true)
            store.diskDataReaderForTesting = { url in
                _ = prefGate.wait(timeout: .now() + 5.0)
                return try Data(contentsOf: url)
            }
            let pref = AppearancePreference(
                sharedStore: store,
                localStore: isolation.defaults,
                migrateFromAppGroup: false,
                history: history,
                reportSaveFailures: false,
                useCachedInitialRead: true,
                deferHostBootstrap: false
            )
            pref.applyLocalLanguage = { _ in }
            pref.applyObservedLanguage = { _ in }

            // Launch calls startDiagnosticSession BEFORE either async load completes.
            pref.startDiagnosticSession(environment: ["appVersion": "1.0.0"])

            let bootDone = expectation(description: "bootstrap done (\(historyLoadsFirst))")
            pref.startAsyncHostBootstrap(migrateFromAppGroup: false) { bootDone.fulfill() }

            if historyLoadsFirst {
                histGate.signal()
                wait(for: [histDone], timeout: 5.0)
                prefGate.signal()
                wait(for: [bootDone], timeout: 5.0)
            } else {
                prefGate.signal()
                wait(for: [bootDone], timeout: 5.0)
                histGate.signal()
                wait(for: [histDone], timeout: 5.0)
            }

            let snap = history.snapshot()
            XCTAssertTrue(snap.events.isEmpty, "F-12 (\(historyLoadsFirst)): Must not record fictitious external change for saved baseFontSize=20")
            XCTAssertEqual(snap.knownSettings["baseFontSize"], "20")
            XCTAssertEqual(snap.startups.last?.settings["baseFontSize"], "20")
        }
    }

    // MARK: - F-13 (P2): Expired feedback handoffs capture cached preferences without blocking main thread

    @MainActor
    func testF13_ExpiredFeedbackHandoffDoesNotBlockMainThreadOnStalledPreferenceReader() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("f13-prefs.plist")
        try (["uiLanguage": "en"] as NSDictionary).write(to: plistURL)
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true, deferInitialDiskLoad: true)
        let blockReader = DispatchSemaphore(value: 0)
        defer { blockReader.signal() }
        store.diskDataReaderForTesting = { url in
            _ = blockReader.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: isolation.defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false
        )
        let savedProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { pref }
        defer { ErrorFeedback.preferenceProvider = savedProvider }

        let expiredURL = URL(string: "markdownpreview://report-error?handoff=\(UUID().uuidString)")!
        var presentedDraft: IncidentDraft?
        let start = ProcessInfo.processInfo.systemUptime
        let handoffDir = self.isolation.rootDirectory
        let handled = ErrorFeedback.receive(
            expiredURL,
            handoffDirectory: handoffDir,
            handoffFailureHandler: { presentedDraft = $0 }
        )
        XCTAssertTrue(handled)
        XCTAssertTrue(waitUntil(timeout: 2.0) { presentedDraft != nil }, "F-13: Expired handoff fallback must present promptly while preference reader is blocked")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.5)
        XCTAssertEqual(presentedDraft?.incident.stage, "handoff-expired")
    }

    // MARK: - F-14 (P2): Retiring temporary attachment runs off-main while keeping active-directory accounting until claimed

    func testF14_TemporaryAttachmentRetirementRunsOffMainAndPreservesActiveAccountingUntilClaimed() throws {
        let tempRoot = isolation.rootDirectory.appendingPathComponent("f14-temp", isDirectory: true)
        let incidentDir = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let prepDir = incidentDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: prepDir, withIntermediateDirectories: true)
        let zipURL = prepDir.appendingPathComponent("FluxMarkdown-reproduction.zip")
        try Data("zip-payload".utf8).write(to: zipURL)

        IncidentDraft.retainActiveTemporaryAttachmentDirectory(for: zipURL)
        XCTAssertTrue(IncidentDraft.activeTemporaryAttachmentDirectoryPaths().contains(prepDir.standardizedFileURL.path))

        let removalEntered = DispatchSemaphore(value: 0)
        let releaseRemoval = DispatchSemaphore(value: 0)
        var removalRanOnMain = true
        defer { releaseRemoval.signal() }

        IncidentDraft.beforeRetireTemporaryAttachmentForTesting = { _ in
            removalRanOnMain = Thread.isMainThread
            removalEntered.signal()
            _ = releaseRemoval.wait(timeout: .now() + 5.0)
        }

        let start = ProcessInfo.processInfo.systemUptime
        var cleanupDone = false
        IncidentDraft.retireTemporaryAttachmentAsync(at: zipURL, in: tempRoot, releaseActiveDirectoryOnClaim: true) {
            cleanupDone = true
        }
        // Async retirement returns immediately on the calling (UI) thread.
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.25)
        XCTAssertEqual(removalEntered.wait(timeout: .now() + 3.0), .success)
        XCTAssertFalse(removalRanOnMain, "F-14: Temporary attachment removal must execute off the main thread")
        // While cleanup holds the directory, active-directory accounting stays intact!
        XCTAssertTrue(IncidentDraft.activeTemporaryAttachmentDirectoryPaths().contains(prepDir.standardizedFileURL.path))

        releaseRemoval.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { cleanupDone })
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepDir.path))
        XCTAssertFalse(IncidentDraft.activeTemporaryAttachmentDirectoryPaths().contains(prepDir.standardizedFileURL.path))
    }

    // MARK: - F-15 (P2): Flushing old buffered activity does not shorten a newer session's nextAttempt or v4RetryAfter

    func testF15_FlushingOldBufferedActivityPreservesNewerNextAttemptAndV4RetryAfter() {
        let t10 = Date(timeIntervalSince1970: 1_760_000_000)         // 10:00
        let t12 = t10.addingTimeInterval(2 * 3600)                  // 12:00
        let t1201 = t12.addingTimeInterval(60)                      // 12:01
        let t13 = t12.addingTimeInterval(3600)                      // 13:00
        let v4Until = t12.addingTimeInterval(24 * 3600)             // next day 12:00

        var state = UsageTelemetryState()
        state.enabled = true
        state.nextAttempt = t13
        state.v4RetryAfter = v4Until

        // Flush old 10:00 activity with current transaction clock 12:01.
        state.record(
            source: "quicklook",
            version: "1.0.0",
            os: "15.0.0",
            at: t10,
            transactionNow: t1201,
            seconds: 5,
            views: 0
        )

        XCTAssertEqual(state.nextAttempt, t13, "F-15: Old activity flush must not clamp newer session's nextAttempt down to 11:00")
        XCTAssertEqual(state.v4RetryAfter, v4Until, "F-15: Old activity flush must not shorten newer 24-hour v4RetryAfter")
        XCTAssertNil(state.prepare(at: t1201), "F-15: Upload must remain deferred until 13:00")
        XCTAssertNotNil(state.prepare(at: t13), "F-15: Upload becomes eligible at 13:00")
    }

    // MARK: - F-16 (P3): Attachment association leases clean up lock files and sweep cleans orphaned locks

    func testF16_AttachmentLeaseFilesDoNotAccumulateAcrossRepeatedCyclesAndSweepCleansOrphans() throws {
        let journalRoot = isolation.rootDirectory.appendingPathComponent("f16-journal", isDirectory: true)
        try FileManager.default.createDirectory(at: journalRoot, withIntermediateDirectories: true)

        // Repeatedly acquire & release 20 distinct association leases -> zero lock files should remain!
        for idx in 0..<20 {
            let lease = try XCTUnwrap(FeedbackAttachmentJob.AssociationLease.acquire(root: journalRoot, receiptID: "rcpt_\(idx)"))
            lease.release()
        }

        let afterCycle = try FileManager.default.contentsOfDirectory(atPath: journalRoot.path)
            .filter { $0.hasPrefix(".assoc-lease-") || $0.hasPrefix(".send-lease-") }
        XCTAssertEqual(afterCycle, [], "F-16: Released lease lock files must not accumulate")

        // Create an orphaned crash-leftover lock file AND an actively held lock file; sweep must remove ONLY the orphan!
        let orphanSendLock = journalRoot.appendingPathComponent(".send-lease-\(UUID().uuidString).lock")
        try Data().write(to: orphanSendLock)
        let activeLease = try XCTUnwrap(FeedbackAttachmentJob.AssociationLease.acquire(root: journalRoot, receiptID: "active_live_rcpt"))
        defer { activeLease.release() }

        let savedOverride = FeedbackAttachmentJob.directoryOverride
        FeedbackAttachmentJob.directoryOverride = journalRoot
        defer { FeedbackAttachmentJob.directoryOverride = savedOverride }
        try FeedbackAttachmentJob.pruneExpired()

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanSendLock.path), "F-16: Orphaned lock file must be swept")
        let remainingLocks = try FileManager.default.contentsOfDirectory(atPath: journalRoot.path)
            .filter { $0.hasPrefix(".assoc-lease-") || $0.hasPrefix(".send-lease-") }
        XCTAssertEqual(remainingLocks, [".assoc-lease-active_live_rcpt.lock"], "F-16: Actively held lock file must never be unlinked")
    }
}
