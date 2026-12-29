import AppKit
import Foundation
import WebKit
import XCTest
@testable import FluxMarkdown

private final class R18MockSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private let lock = NSLock()
    private var _response: URLResponse?
    private var _data = Data()
    private var _finished = false
    private var _error: Error?

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    var receivedData: Data { lock.lock(); defer { lock.unlock() }; return _data }
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return _finished }
    var failedError: Error? { lock.lock(); defer { lock.unlock() }; return _error }

    func didReceive(_ response: URLResponse) {
        lock.lock(); _response = response; lock.unlock()
    }

    func didReceive(_ data: Data) {
        lock.lock(); _data.append(data); lock.unlock()
    }

    func didFinish() {
        lock.lock(); _finished = true; lock.unlock()
    }

    func didFailWithError(_ error: Error) {
        lock.lock(); _error = error; _finished = true; lock.unlock()
    }
}

final class Round18SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r18-shared")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        PendingDirectFeedbackRegistration.readFileDataForTesting = nil
        IncidentNotice.copyReportWriter = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        PendingDirectFeedbackRegistration.readFileDataForTesting = nil
        IncidentNotice.copyReportWriter = nil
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
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedController() -> PreviewViewController {
        let suite = "com.xykong.Markdown.test.r18.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(
                fileURL: isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist"),
                alwaysReload: false
            ),
            localStore: defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        vc.eventMonitorInstaller = { _, _ in nil }
        vc.eventMonitorRemover = { _ in }
        vc.view.frame = NSRect(x: 0, y: 0, width: 760, height: 520)
        return vc
    }

    private func makeRevision(size: UInt64, sec: Int) -> PreviewFileRevision {
        PreviewFileRevision.syntheticForTesting(size: size, modifiedSec: sec, inode: 42)
    }

    private func makeTinyPNG(at url: URL) throws {
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let data = Data(base64Encoded: pngBase64)!
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Q18-01: Unstable head read must resample and preserve good preview instead of replacing with empty reload

    @MainActor
    func testQ18_01_UnstableEmptyHeadReadPreservesGoodPreviewWhileStableEmptySaveCommits() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q18-01.md")
        try "# Good Content\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        let rev1 = makeRevision(size: 15, sec: 100)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Good Content\n", isTruncated: false, revision: rev1, changedDuringRead: false)
        }
        var renderedContents: [String] = []
        vc.asyncScriptRunnerForTesting = { script, cb in
            renderedContents.append(script)
            cb(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { renderedContents.count == 1 && vc.hasCommittedUsableRenderForTesting })

        // Simulate persistent unstable empty reads (editor mid-truncate): must resample, fail reload,
        // keep last usable preview untouched, and NEVER submit empty content.
        var reloadCalls = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            reloadCalls += 1
            return PreviewFileReader.Snapshot(content: "", isTruncated: false, revision: rev1, changedDuringRead: true)
        }
        var manualOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { manualOutcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { manualOutcome != nil })
        XCTAssertEqual(manualOutcome, .failed, "Exhausted unstable head reads must fail instead of claiming Document reloaded")
        XCTAssertEqual(reloadCalls, 3, "Should attempt initial read + 2 bounded resamples")
        XCTAssertEqual(renderedContents.count, 1, "Unstable empty read must NOT replace good preview")
        XCTAssertEqual(vc.pendingMarkdown, "# Good Content\n")
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }))

        // Control: a genuine STABLE intentional empty save (`changedDuringRead == false`) commits cleanly.
        let rev2 = makeRevision(size: 0, sec: 101)
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(content: "", isTruncated: false, revision: rev2, changedDuringRead: false)
        }
        manualOutcome = nil
        vc.triggerManualReloadForTesting { manualOutcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { manualOutcome != nil })
        XCTAssertEqual(manualOutcome, .succeeded)
        XCTAssertEqual(renderedContents.count, 2)
        XCTAssertEqual(vc.pendingMarkdown, "")
        vc.viewWillDisappear()
    }

    // MARK: - Q18-02: Find while Follow is paused checks size independently without replacing paused window

    @MainActor
    func testQ18_02_FindWhileFollowPausedRechecksSizeWithoutAdvancingWindowOrClearingWaiting() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q18-02.md")
        try "Initial tail passage\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        let size6MB: UInt64 = 6 * 1024 * 1024
        let size7MB: UInt64 = 7 * 1024 * 1024
        let size9MB: UInt64 = 9 * 1024 * 1024
        let revInit = makeRevision(size: size6MB, sec: 100)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "Head\n", isTruncated: true, revision: revInit, changedDuringRead: false)
        }
        var renderCount = 0
        vc.asyncScriptRunnerForTesting = { _, cb in
            renderCount += 1
            cb(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { renderCount == 1 })

        // Start Follow and observe an unstable tail snapshot (6 MiB sampled, 7 MiB observed post-read).
        var tailReloadCalls = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
            tailReloadCalls += 1
            XCTAssertTrue(following)
            return PreviewFileReader.Snapshot(
                content: "Unique paused passage",
                isTruncated: false,
                revision: revInit,
                startByte: 4 * 1024 * 1024,
                startLine: 1000,
                changedDuringRead: true,
                observedPostReadSize: size7MB
            )
        }
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { renderCount == 2 && tailReloadCalls == 1 })
        XCTAssertEqual(vc.pendingMarkdown, "Unique paused passage")

        // Pause Follow via status poll and observe waiting lines as file grows to 9 MiB.
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb(["paused": true, "selected": false, "copying": false], nil)
            } else {
                cb(nil, nil)
            }
        }
        vc.waitingLinesRevisionProviderForTesting = { _ in
            self.makeRevision(size: size9MB, sec: 102)
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { vc.isFollowPausedForTesting && vc.isFollowLinesWaitingForTesting })

        // Now press Cmd+F while paused with unstable size state: must use metadata-only size probe,
        // launch search, and NEVER call reloadFromDisk or replace the paused DOM / waiting indicator!
        var sizeProbeCalls = 0
        vc.searchSizeRecheckForTesting = { _ in
            sizeProbeCalls += 1
            return size9MB
        }
        var searchOpened = 0
        vc.searchDocumentOutcomeOpener = { _, cb in
            searchOpened += 1
            cb(.confirmed)
        }
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil { searchOpened == 1 })
        XCTAssertEqual(sizeProbeCalls, 1)
        XCTAssertEqual(tailReloadCalls, 1, "Paused Find must NOT trigger a full disk tail reload")
        XCTAssertEqual(renderCount, 2, "Paused Find must NOT replace the displayed DOM")
        XCTAssertEqual(vc.pendingMarkdown, "Unique paused passage")
        XCTAssertTrue(vc.isFollowLinesWaitingForTesting, "Waiting indicator must survive paused Find")
        vc.viewWillDisappear()
    }

    // MARK: - Q18-03, Q18-04, Q18-05: MarkdownImageDataCollector list-tab, blockquote HTML tag, and inline comment fixes

    func testQ18_03_Q18_04_Q18_05_NativeImageScannerMatchesMarkdownItOnTabsBlockquotesAndInlineComments() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q18-images")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plotURL = dir.appendingPathComponent("plot.png")
        let catURL = dir.appendingPathComponent("cat.png")
        let chartURL = dir.appendingPathComponent("chart.png")
        let aURL = dir.appendingPathComponent("a.png")
        let bURL = dir.appendingPathComponent("b.png")
        let codeURL = dir.appendingPathComponent("code.png")
        let hiddenURL = dir.appendingPathComponent("hidden.png")
        for u in [plotURL, catURL, chartURL, aURL, bURL, codeURL, hiddenURL] {
            try makeTinyPNG(at: u)
        }

        let docURL = dir.appendingPathComponent("doc.md")
        try "# Doc\n".write(to: docURL, atomically: true, encoding: .utf8)

        // Q18-03: Tab crossing list contentCol = 2 (both inline image and ref-def) + negative indented code control.
        let tabInline = "- Chart\n\n\t![plot](plot.png)\n\n\t  ![code](code.png)\n"
        let resTabInline = MarkdownImageDataCollector.analyze(from: docURL, content: tabInline)
        XCTAssertTrue(resTabInline.inlinePayload.aliases.keys.contains("plot.png"), "Tab-indented list continuation image must be collected")
        XCTAssertFalse(resTabInline.inlinePayload.aliases.keys.contains("code.png"), "Tab + 2 spaces (col 6 = 4 extra cols) inside list must remain code")

        let tabRefDef = "- ![plot][plot]\n\n\t[plot]: plot.png\n"
        let resTabRefDef = MarkdownImageDataCollector.analyze(from: docURL, content: tabRefDef)
        XCTAssertTrue(resTabRefDef.inlinePayload.aliases.keys.contains("plot.png"), "Tab-indented list continuation ref-def must be collected")

        // Q18-04: Multiline HTML <img> inside single & nested blockquotes, including wrapped srcset.
        let bqImg = "> <img\n>   src=\"cat.png\" alt=\"cat\">\n\n> > <img\n> >   srcset=\"a.png 1x,\n> >   b.png 2x\">\n"
        let resBQ = MarkdownImageDataCollector.analyze(from: docURL, content: bqImg)
        XCTAssertTrue(resBQ.inlinePayload.aliases.keys.contains("cat.png"), "Wrapped HTML <img> inside blockquote must not close on continuation `>`")
        XCTAssertTrue(resBQ.inlinePayload.aliases.keys.contains("a.png"), "Nested blockquote wrapped srcset 1x must be collected")
        XCTAssertTrue(resBQ.inlinePayload.aliases.keys.contains("b.png"), "Nested blockquote wrapped srcset 2x must be collected")

        // Q18-05: Unclosed inline `<!--` mid-paragraph must NOT hide images in later paragraphs;
        // closed single-paragraph inline comment and true block comment across blank lines stay masked.
        let commentsMd = """
        Notes <!-- TODO

        ![chart](chart.png)

        -->

        Inline <!-- ![hidden](hidden.png) -->

        <!--
        block comment

        ![code](code.png)
        -->
        """
        let resComments = MarkdownImageDataCollector.analyze(from: docURL, content: commentsMd)
        XCTAssertTrue(resComments.inlinePayload.aliases.keys.contains("chart.png"), "Unclosed inline comment opener must not mask later paragraphs")
        XCTAssertFalse(resComments.inlinePayload.aliases.keys.contains("hidden.png"), "Closed single-paragraph inline comment must still mask")
        XCTAssertFalse(resComments.inlinePayload.aliases.keys.contains("code.png"), "True block-start HTML comment across blank lines must still mask")
    }

    // MARK: - Q18-06: Broker lease expiry carries .unconfirmed so operationID is preserved and no duplicate draft opens

    func testQ18_06_BrokerLeaseExpiryRepliesUnconfirmedAndDeduplicatesRetryAcrossLateSuccess() {
        let coordinator = FeedbackHandoffBrokerCoordinator(ttl: 60, inFlightLeaseTimeout: 0.08)
        let opID = UUID()
        var launchCount = 0
        var deferredSettle: ((Bool) -> Void)?

        let firstExp = expectation(description: "first lease expires as unconfirmed")
        var firstStatus: BrokerLaunchStatus?
        coordinator.dispatchWithStatus(operationID: opID, reply: { status in
            firstStatus = status
            firstExp.fulfill()
        }) { settle in
            launchCount += 1
            deferredSettle = settle
        }
        wait(for: [firstExp], timeout: 2.0)
        XCTAssertEqual(firstStatus, .unconfirmed, "Broker lease expiry must reply .unconfirmed, not definitive .failed")
        XCTAssertEqual(launchCount, 1)

        // Replay while unconfirmed must also reply .unconfirmed and NOT start a second host open.
        let replayUnconfirmedExp = expectation(description: "replay while unconfirmed")
        var replayStatus: BrokerLaunchStatus?
        coordinator.dispatchWithStatus(operationID: opID, reply: { status in
            replayStatus = status
            replayUnconfirmedExp.fulfill()
        }) { _ in
            launchCount += 1
        }
        wait(for: [replayUnconfirmedExp], timeout: 2.0)
        XCTAssertEqual(replayStatus, .unconfirmed)
        XCTAssertEqual(launchCount, 1)

        // Late host open succeeds -> next retry with same operationID reconciles to .confirmed with ZERO duplicate launch!
        deferredSettle?(true)
        let reconcileExp = expectation(description: "retry after late success reconciles")
        var finalStatus: BrokerLaunchStatus?
        coordinator.dispatchWithStatus(operationID: opID, reply: { status in
            finalStatus = status
            reconcileExp.fulfill()
        }) { _ in
            launchCount += 1
        }
        wait(for: [reconcileExp], timeout: 2.0)
        XCTAssertEqual(finalStatus, .confirmed)
        XCTAssertEqual(launchCount, 1, "Late success must reconcile without creating a duplicate host review draft")
    }

    // MARK: - Q18-07 / H18-09 / H18-10: Async non-blocking registration drain & transient read failure preserves marker

    @MainActor
    func testQ18_07_H18_09_H18_10_RegistrationDrainIsNonBlockingCoalescedAndRetainsMarkerOnTransientError() async throws {
        let regDir = isolation.rootDirectory.appendingPathComponent("q18-07-reg")
        try FileManager.default.createDirectory(at: regDir, withIntermediateDirectories: true)
        let incident = ErrorFeedback.capture(.renderer, stage: "render-markdown")
        _ = try PendingDirectFeedbackRegistration(incidentID: incident.id, date: incident.date, createdAt: Date()).persist(in: regDir)
        let markerURL = regDir.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + incident.id.uuidString + ".json")

        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(
                fileURL: isolation.rootDirectory.appendingPathComponent("q18-07-prefs.plist"),
                alwaysReload: false
            ),
            localStore: isolation.defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        prefs.feedbackFollowRepliesEnabled = true
        let followFile = isolation.rootDirectory.appendingPathComponent("q18-07-followup.json")
        let controller = FeedbackFollowUpController(
            file: followFile,
            defaults: isolation.defaults,
            attachmentJobsProvider: { [] },
            directRegistrationDirectory: regDir,
            sharedPreference: prefs
        )

        // H18-10: Transient read failure leaves marker intact on disk so the next drain recovers it!
        PendingDirectFeedbackRegistration.readFileDataForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        controller.consumePendingDirectRegistrations()
        await controller.waitForDirectRegistrationDrainForTesting()
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path), "Transient read error must NOT delete the only tracking marker")
        XCTAssertTrue(controller.state.reports.isEmpty)

        // Restore reader and hold the directory lock briefly on a background thread while calling show()/consume:
        // main actor must return immediately without blocking on the lock!
        PendingDirectFeedbackRegistration.readFileDataForTesting = nil
        let lockPath = regDir.appendingPathComponent("transfer.lock").path
        let lockHeld = expectation(description: "lock acquired")
        let releaseLock = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { lockHeld.fulfill(); return }
            defer { Darwin.close(fd) }
            _ = flock(fd, LOCK_EX)
            lockHeld.fulfill()
            _ = releaseLock.wait(timeout: .now() + 2.0)
            _ = flock(fd, LOCK_UN)
        }
        await fulfillment(of: [lockHeld], timeout: 2.0)

        let t0 = CFAbsoluteTimeGetCurrent()
        controller.consumePendingDirectRegistrations()
        controller.consumePendingDirectRegistrations()
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        XCTAssertLessThan(elapsed, 0.15, "consumePendingDirectRegistrations must not block @MainActor on shared directory lock")

        releaseLock.signal()
        await controller.waitForDirectRegistrationDrainForTesting()
        XCTAssertEqual(controller.state.reports.map(\.incident), [incident.id], "Retained marker must import cleanly on retry")
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path), "Marker must be acknowledged only after durable history save")
    }

    // MARK: - Q18-08: Repeated generation rotations never exceed physical concurrency ceiling of 5

    func testQ18_08_LocalSchemeHandlerHardCapsPhysicalReadsAtFiveAcrossGenerations() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q18-08-imgs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for idx in 0..<7 {
            let u = dir.appendingPathComponent("img-\(idx).png")
            try makeTinyPNG(at: u)
            urls.append(u)
        }
        let docURL = dir.appendingPathComponent("doc.md")
        try "# Doc\n".write(to: docURL, atomically: true, encoding: .utf8)
        let resources = try urls.map { u -> AuthorizedLocalResource in
            let analysis = MarkdownImageDataCollector.analyze(from: docURL, content: "![x](\(u.lastPathComponent))")
            return try XCTUnwrap(analysis.authorizedResources.first)
        }

        let handler = LocalSchemeHandler()
        let activeLock = NSLock()
        var currentActive = 0
        var peakActive = 0
        var activeGates: [DispatchSemaphore] = []
        handler.readResourceOverride = { resource, limit, shouldCancel in
            let gate = DispatchSemaphore(value: 0)
            activeLock.lock()
            currentActive += 1
            peakActive = max(peakActive, currentActive)
            activeGates.append(gate)
            activeLock.unlock()
            _ = gate.wait(timeout: .now() + 5.0)
            activeLock.lock()
            currentActive -= 1
            activeLock.unlock()
            return try BoundedFileReader.read(
                URL(fileURLWithPath: resource.canonicalPath),
                maxBytes: limit,
                expectedIdentity: resource.identity,
                shouldCancel: shouldCancel
            )
        }

        // Gen 1: occupy all 4 normal slots.
        let webView = WKWebView(frame: .zero)
        handler.setAuthorizedResources(Array(resources[0..<4]), baseDirectory: dir)
        for idx in 0..<4 {
            let task = R18MockSchemeTask(url: URL(string: "local-md://\(resources[idx].canonicalPath)")!)
            handler.webView(webView, start: task)
        }
        XCTAssertTrue(waitUntil {
            activeLock.lock(); defer { activeLock.unlock() }; return currentActive == 4
        })

        // Gen 2: uses the 1 reserve slot -> 5 total physical reads.
        handler.setAuthorizedResources([resources[4]], baseDirectory: dir)
        let gen2Task = R18MockSchemeTask(url: URL(string: "local-md://\(resources[4].canonicalPath)")!)
        handler.webView(webView, start: gen2Task)
        XCTAssertTrue(waitUntil {
            activeLock.lock(); defer { activeLock.unlock() }; return currentActive == 5
        })

        // Gen 3 & Gen 4: MUST NOT exceed absolute ceiling of 5 while all 5 physical reads are still blocked!
        handler.setAuthorizedResources([resources[5]], baseDirectory: dir)
        let gen3Task = R18MockSchemeTask(url: URL(string: "local-md://\(resources[5].canonicalPath)")!)
        handler.webView(webView, start: gen3Task)
        handler.setAuthorizedResources([resources[6]], baseDirectory: dir)
        let gen4Task = R18MockSchemeTask(url: URL(string: "local-md://\(resources[6].canonicalPath)")!)
        handler.webView(webView, start: gen4Task)
        _ = waitUntil(timeout: 0.25) { false }

        activeLock.lock()
        let observedPeak = peakActive
        let gatesToRelease = activeGates
        activeLock.unlock()
        XCTAssertEqual(observedPeak, 5, "Global physical read concurrency must never exceed 5 across generation rotations")

        // Release blocked slots -> current Gen 4 read progresses and completes cleanly!
        for gate in gatesToRelease { gate.signal() }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            activeLock.lock()
            for gate in activeGates { gate.signal() }
            activeLock.unlock()
            return gen4Task.finished
        })
        XCTAssertNil(gen4Task.failedError)
        XCTAssertGreaterThan(gen4Task.receivedData.count, 0)
    }

    // MARK: - Q18-09: Follow status probe failures preserve stage="follow-status" with localized Follow title & recovery

    @MainActor
    func testQ18_09_FollowStatusFailurePreservesStageAndLocalizedFollowGuidanceAcrossLocales() throws {
        let incident = ErrorIncident(kind: .renderer, source: .quicklook, stage: "follow-status")
        XCTAssertEqual(incident.stage, "follow-status")
        XCTAssertTrue(incident.isValid)
        XCTAssertTrue(incident.report.contains("Stage: follow-status"))
        XCTAssertEqual(incident.displayTitle, "Live updates stopped")
        XCTAssertTrue(incident.guidance.contains("Follow Changes"))

        for locale in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
            LocalizationManager.apply(languageCode: locale)
            let title = ErrorFeedback.text(incident.displayTitle)
            let guidance = ErrorFeedback.text(incident.guidance)
            let followLabel = ErrorFeedback.text("Follow Changes")
            XCTAssertFalse(title.isEmpty)
            XCTAssertNotEqual(title, ErrorFeedback.text(FailureKind.renderer.title))
            XCTAssertTrue(guidance.contains(followLabel), "\(locale) follow-status guidance must name localized Follow Changes button")
        }
        LocalizationManager.apply(languageCode: "en")

        // Trigger 3 consecutive Follow status timeouts in PreviewViewController -> mounts follow-status notice.
        let file = isolation.rootDirectory.appendingPathComponent("q18-09.md")
        try "# Log\n".write(to: file, atomically: true, encoding: .utf8)
        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Log\n", isTruncated: false, revision: self.makeRevision(size: 6, sec: 100), changedDuringRead: false)
        }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in nil }
        vc.startFollowingForTesting()
        vc.evalScriptRunnerForTesting = { _, cb in cb(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))) }
        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
        }
        XCTAssertTrue(waitUntil { !vc.isFollowEnabledForTesting })
        let notices = vc.currentAllNoticesForTesting()
        let followNotice = try XCTUnwrap(notices.first(where: { $0.failureKind == .renderer }))
        XCTAssertTrue(followNotice.accessibilityLabel()?.contains("Live updates stopped") == true
            || vc.view.subviews.compactMap { $0 as? IncidentNotice }.first?.failureKind == .renderer)
        vc.viewWillDisappear()
    }

    // MARK: - Q18-10: Switching Source -> Preview after restoring missing PNG retires stale image warning

    @MainActor
    func testQ18_10_RecoveredImageRetiresPreviousWarningAcrossSourceToPreviewSwitch() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q18-10")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let md = dir.appendingPathComponent("doc.md")
        let img = dir.appendingPathComponent("pic.png")
        try "![pic](pic.png)\n".write(to: md, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "![pic](pic.png)\n", isTruncated: false, revision: self.makeRevision(size: 16, sec: 100), changedDuringRead: false)
        }
        var renderCalls = 0
        vc.asyncScriptRunnerForTesting = { _, cb in
            renderCalls += 1
            cb(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { _, cb in cb(nil, nil) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: md) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { renderCalls == 1 && vc.activeImageResourceGenerationForTesting > 0 })

        let firstGen = vc.activeImageResourceGenerationForTesting
        vc.simulateImageReadFailureForTesting(generation: firstGen)
        XCTAssertFalse(vc.isTruncationNoticeHiddenForTesting)
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .images }))

        // Switch to Source, restore pic.png without changing Markdown, then switch back to Preview.
        vc.toggleViewModeForTesting()
        try makeTinyPNG(at: img)
        vc.toggleViewModeForTesting()
        XCTAssertTrue(waitUntil { renderCalls >= 2 && vc.activeImageResourceGenerationForTesting > firstGen })

        // Delayed failure callback from old generation must be ignored; old warning & notice must be gone!
        vc.simulateImageReadFailureForTesting(generation: firstGen)
        XCTAssertTrue(vc.isTruncationNoticeHiddenForTesting, "Recovered image must clear bottom truncation/image warning")
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .images }), "Recovered image must retire stale image IncidentNotice")
        vc.viewWillDisappear()
    }

    // MARK: - Q18-11: Tail status reports sampled displayed bytes and indicates pending changes when file grew mid-read

    @MainActor
    func testQ18_11_TailStatusReportsSampledWindowBytesAndPendingChangesWithoutInflatingDisplayedBytes() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q18-11.md")
        try "# Big\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        let size6MB: UInt64 = 6 * 1024 * 1024
        let size7MB: UInt64 = 7 * 1024 * 1024
        let rev = makeRevision(size: size6MB, sec: 100)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "Head\n", isTruncated: true, revision: rev, changedDuringRead: false)
        }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Tail read covers [4 MiB .. 6 MiB] (2 MiB displayed) while post-read stat saw 7 MiB (1 MiB waiting).
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(
                content: "Tail window bytes",
                isTruncated: false,
                revision: rev,
                startByte: 4 * 1024 * 1024,
                startLine: 500,
                changedDuringRead: true,
                observedPostReadSize: size7MB
            )
        }
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { vc.truncationNoticeTextForTesting?.contains("newer changes are waiting") == true })
        let expected = String(
            format: NSLocalizedString(PreviewLimitNotice.tailPendingStatus, comment: ""),
            ByteCountFormatter.string(fromByteCount: Int64(2 * 1024 * 1024), countStyle: .binary),
            ByteCountFormatter.string(fromByteCount: Int64(size7MB), countStyle: .binary)
        )
        XCTAssertEqual(vc.truncationNoticeTextForTesting, expected)
        XCTAssertEqual(vc.truncationNoticeAccessibilityLabelForTesting, expected)
        vc.viewWillDisappear()
    }

    // MARK: - Q18-12: Delayed rename completion backfills B (not displaced C) when X opened in between

    func testQ18_12_DelayedRenameBackfillsMostRecentOverflowWhenUnrelatedDocumentOpens() {
        let suite = "com.xykong.Markdown.test.r18.recent.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let history = RecentDocumentHistory(defaults: defaults, limit: 3)

        let a = isolation.rootDirectory.appendingPathComponent("A.md")
        let b = isolation.rootDirectory.appendingPathComponent("B.md")
        let c = isolation.rootDirectory.appendingPathComponent("C.md")
        let d = isolation.rootDirectory.appendingPathComponent("D.md")
        let x = isolation.rootDirectory.appendingPathComponent("X.md")
        history.record(c)
        history.record(b)
        history.record(a)
        XCTAssertEqual(history.urls.map(\.lastPathComponent), ["A.md", "B.md", "C.md"])

        let gate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "classifier entered")
        RecentDocumentHistory.mountedMoveClassifierForTesting = { oldURL, newURL in
            XCTAssertEqual(oldURL.lastPathComponent, "A.md")
            XCTAssertEqual(newURL.lastPathComponent, "D.md")
            entered.fulfill()
            _ = gate.wait(timeout: .now() + 5.0)
            return true
        }

        let moveDone = expectation(description: "move done")
        history.recordMountedDocumentURLChange(from: a, to: d) {
            moveDone.fulfill()
        }
        wait(for: [entered], timeout: 2.0)
        XCTAssertEqual(history.urls.map(\.lastPathComponent), ["D.md", "A.md", "B.md"])

        // Open X while move classification is still in flight -> provisional list is [X, D, A] with overflow [B, C].
        history.record(x)
        XCTAssertEqual(history.urls.map(\.lastPathComponent), ["X.md", "D.md", "A.md"])

        // Confirm move A -> D: must remove A and restore B (producing [X, D, B]), NOT C!
        gate.signal()
        wait(for: [moveDone], timeout: 2.0)
        XCTAssertEqual(history.urls.map(\.lastPathComponent), ["X.md", "D.md", "B.md"])
    }

    // MARK: - Q18-13: Dismissing one reload error keeps identical error quiet but surfaces a distinct later failure

    @MainActor
    func testQ18_13_DismissedReloadErrorSilencesDuplicateButShowsDistinctSubsequentFailure() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q18-13.md")
        try "# Revision A\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        let revA = makeRevision(size: 13, sec: 100)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Revision A\n", isTruncated: false, revision: revA, changedDuringRead: false)
        }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // First automatic reload fails with encoding error on revB -> presents Reload notice.
        let decodeErr = CocoaError(.fileReadInapplicableStringEncoding)
        var currentError: Error = decodeErr
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in throw currentError }
        vc.triggerAutoPollReloadForTesting()
        XCTAssertTrue(waitUntil { vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }) })

        // Dismiss the notice via its Close action.
        let firstNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first(where: { $0.failureKind == .reload }))
        firstNotice.perform(NSSelectorFromString("close"))
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }))

        // Same encoding error on subsequent automatic poll stays suppressed.
        vc.triggerAutoPollReloadForTesting()
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }), "Identical dismissed failure must stay quiet")

        // File moves away -> distinct ENOENT error MUST present a fresh Reload notice!
        currentError = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        vc.triggerAutoPollReloadForTesting()
        XCTAssertTrue(waitUntil { vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }) },
                      "Distinct subsequent read failure must break prior dismissal suppression")
        vc.viewWillDisappear()
    }

    // MARK: - Q18-14: Reading & Search unconfirmed timeouts distinguish unconfirmed delivery from definitive refusal

    @MainActor
    func testQ18_14_ReadingAndSearchDistinguishUnconfirmedTimeoutFromDefinitiveRefusal() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q18-14.md")
        try "# Small\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Small\n", isTruncated: false, revision: self.makeRevision(size: 8, sec: 100), changedDuringRead: false)
        }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Search unconfirmed timeout shows non-definitive timeout guidance (not refusal).
        vc.searchDocumentOutcomeOpener = { _, cb in cb(.unconfirmedTimeout) }
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil {
            vc.lastToastHintForTesting?.contains("did not confirm opening search in time") == true
        })

        // Reading handoff unconfirmed timeout attaches unconfirmed guidance (not "Could not open").
        let unconfirmedGuidance = "FluxMarkdown did not confirm opening this document in time. If the window does not appear, reveal the file in Finder to open it manually."
        let inc = ErrorIncident(kind: .link, source: .quicklook)
        let notice = IncidentNotice.attachDocumentHandoffFailure(to: vc.view, incident: inc, fileURL: file, isOversized: false, unconfirmed: true)
        XCTAssertTrue(notice.allTextFieldStringsForTesting.contains(where: { $0.contains("did not confirm opening this document in time") }),
                      "Unconfirmed reading handoff must use timeout guidance instead of definitive refusal")
        for locale in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
            LocalizationManager.apply(languageCode: locale)
            XCTAssertFalse(ErrorFeedback.text(unconfirmedGuidance).isEmpty)
        }
        vc.viewWillDisappear()
    }

    // MARK: - Q18-15: Local-link hint names Open in FluxMarkdown and this document (never hard-coded .md) in all 6 locales

    @MainActor
    func testQ18_15_LocalLinkHintDoesNotHardcodeMDExtensionAcrossAllSixLocales() throws {
        let qmd = isolation.rootDirectory.appendingPathComponent("analysis.qmd")
        try "[Next](other.qmd)\n".write(to: qmd, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "[Next](other.qmd)\n", isTruncated: false, revision: self.makeRevision(size: 18, sec: 100), changedDuringRead: false)
        }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: qmd) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        for locale in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
            LocalizationManager.apply(languageCode: locale)
            let expectedOpenBtn = ErrorFeedback.text("Open in FluxMarkdown")
            vc.triggerLinkClickForTesting("other.qmd")
            XCTAssertTrue(waitUntil(timeout: 2.0) { vc.lastToastHintForTesting?.contains(expectedOpenBtn) == true },
                          "Missing localized link hint containing \(expectedOpenBtn) in \(locale), got: \(String(describing: vc.lastToastHintForTesting))")
            let hint = try XCTUnwrap(vc.lastToastHintForTesting, "Missing toast hint in \(locale)")
            XCTAssertFalse(hint.contains(".md"), "\(locale) link hint must not hard-code .md: \(hint)")
        }
        vc.viewWillDisappear()
    }
}
