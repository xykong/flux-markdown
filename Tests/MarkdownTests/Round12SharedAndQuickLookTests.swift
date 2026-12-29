import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R12UsageURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let resp = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class Round12SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r12-shared")
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.onMetadataInspectThreadForTesting = nil
    }

    override func tearDown() {
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.onMetadataInspectThreadForTesting = nil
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
        let storeURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: storeURL, alwaysReload: false),
            localStore: UserDefaults(suiteName: "com.markdownquicklook.r12.\(UUID().uuidString)")!,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        return vc
    }

    // MARK: - Q12-01: Older diagram export never overwrites a newer confirmed PNG

    @MainActor
    func testQ12_01_OlderDiagramExportDoesNotOverwriteNewerConfirmedPNG() throws {
        let target = isolation.rootDirectory.appendingPathComponent("diagram.png")
        let queue = DestinationPublicationQueue()
        let aEntered = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)

        let serviceA = DiagramExportService()
        serviceA.rasterizeOverride = { _, cb in
            DispatchQueue.global(qos: .userInitiated).async {
                aEntered.signal()
                _ = releaseA.wait(timeout: .now() + 5)
                DispatchQueue.main.async {
                    cb(.success(Data("OLD_DIAGRAM_A".utf8)))
                }
            }
            return nil
        }
        let serviceB = DiagramExportService()
        serviceB.rasterizeOverride = { _, cb in
            cb(.success(Data("NEW_DIAGRAM_B".utf8)))
            return nil
        }

        let bridgeA = DiagramExportBridge(service: serviceA)
        bridgeA.publicationQueue = queue
        bridgeA.saveDestinationProviderForTesting = { _ in target }

        let bridgeB = DiagramExportBridge(service: serviceB)
        bridgeB.publicationQueue = queue
        bridgeB.saveDestinationProviderForTesting = { _ in target }

        var statusA: String?
        var statusB: String?
        bridgeA.replyObserver = { _, _, st in statusA = st }
        bridgeB.replyObserver = { _, _, st in statusB = st }

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let genA = UUID().uuidString
        let genB = UUID().uuidString
        let reqA = DiagramExportRequest(id: "1", generation: genA, action: "png", svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"100\"><rect width=\"100\" height=\"100\"/></svg>")
        let reqB = DiagramExportRequest(id: "1", generation: genB, action: "png", svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"100\"><circle cx=\"50\" cy=\"50\" r=\"40\"/></svg>")

        bridgeA.handleRequest(reqA, webView: webView, generation: genA, fileURL: nil, quickLook: false, isCurrent: { true }, reload: {})
        XCTAssertTrue(waitUntil(timeout: 3.0) { aEntered.wait(timeout: .now()) == .success })

        // Confirm B to the exact same destination while A is still rasterizing.
        bridgeB.handleRequest(reqB, webView: webView, generation: genB, fileURL: nil, quickLook: false, isCurrent: { true }, reload: {})
        XCTAssertTrue(waitUntil { statusB == "saved" })
        XCTAssertEqual(try Data(contentsOf: target), Data("NEW_DIAGRAM_B".utf8))

        // Release A: A's older ticket MUST be rejected by DestinationPublicationQueue so B's bytes remain!
        releaseA.signal()
        XCTAssertTrue(waitUntil { statusA == "cancelled" })
        XCTAssertEqual(try Data(contentsOf: target), Data("NEW_DIAGRAM_B".utf8))
        XCTAssertEqual(queue.inFlightTicketCountForTesting, 0)
    }

    // MARK: - Q12-02: IncidentReportWindow and IncidentNotice fallback report saves serialize via DestinationPublicationQueue off-main

    @MainActor
    func testQ12_02_ReportSavesUseDestinationQueueOffMain() throws {
        let target = isolation.rootDirectory.appendingPathComponent("report.txt")
        let queue = DestinationPublicationQueue()
        let aEntered = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)

        // Enqueue an earlier confirmed save A that holds the destination queue off-main.
        let ticketA = queue.reserveTicket()
        queue.enqueueConfirmedWrite(ticket: ticketA, to: target) { _, done in
            aEntered.signal()
            _ = releaseA.wait(timeout: .now() + 5)
            try? Data("OLDER_SAVE_A".utf8).write(to: target)
            done()
        }
        XCTAssertEqual(aEntered.wait(timeout: .now() + 3), .success)

        // Save B via IncidentReportWindow while A is held: main thread MUST stay responsive AND B MUST win!
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.notes = "NEWER_REPORT_B"
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }
        let window = IncidentReportWindow(draft: draft)
        window.reportPublicationQueue = queue
        window.saveReportDestinationProviderForTesting = { target }

        var mainThreadRanBeforeRelease = false
        window.saveReportForTesting()
        DispatchQueue.main.async { mainThreadRanBeforeRelease = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainThreadRanBeforeRelease }, "Main queue must not block on held destination write")

        releaseA.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            queue.inFlightTicketCountForTesting == 0
                && ((try? String(contentsOf: target, encoding: .utf8))?.contains("NEWER_REPORT_B") == true)
        })
        window.close()

        // Now verify IncidentNotice fallback Save Report also routes through DestinationPublicationQueue off-main.
        let target2 = isolation.rootDirectory.appendingPathComponent("fallback-report.txt")
        let a2Entered = DispatchSemaphore(value: 0)
        let releaseA2 = DispatchSemaphore(value: 0)
        let ticketA2 = queue.reserveTicket()
        queue.enqueueConfirmedWrite(ticket: ticketA2, to: target2) { _, done in
            a2Entered.signal()
            _ = releaseA2.wait(timeout: .now() + 5)
            try? Data("OLDER_FALLBACK_A".utf8).write(to: target2)
            done()
        }
        XCTAssertEqual(a2Entered.wait(timeout: .now() + 3), .success)

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let draft2 = IncidentDraft(ErrorIncident(kind: .link, source: .app))
        draft2.notes = "FALLBACK_REPORT_B"
        IncidentNotice.copyReportWriter = { _ in false }
        IncidentNotice.saveReportPublicationQueue = queue
        IncidentNotice.saveReportDestinationProvider = { target2 }
        IncidentNotice.fallback(in: hostView, draft: draft2)
        let notice = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.last)
        notice.performPrimaryRecoveryForTesting() // fails Copy -> mounts Save Report button

        func findButton(in view: NSView, titleContains: String) -> NSButton? {
            if let b = view as? NSButton, b.title.contains(titleContains) { return b }
            for sub in view.subviews {
                if let found = findButton(in: sub, titleContains: titleContains) { return found }
            }
            return nil
        }
        let saveBtn = try XCTUnwrap(findButton(in: notice, titleContains: ErrorFeedback.text("Save Report…")))
        saveBtn.performClick(nil)

        var mainRan2 = false
        DispatchQueue.main.async { mainRan2 = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainRan2 })
        releaseA2.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            queue.inFlightTicketCountForTesting == 0
                && ((try? String(contentsOf: target2, encoding: .utf8))?.contains("FALLBACK_REPORT_B") == true)
        })
    }

    // MARK: - Q12-03: Stale session does not recreate resolved conflict after switching Issues (adoptConflicting: true)

    func testQ12_03_StaleSessionDoesNotRecreateConflictAfterAdoptConflicting() throws {
        let now = Date()
        let id = UUID()
        let unrelatedID = UUID()
        let issue10 = FeedbackIssue(number: 10, title: "Issue 10", body: "", author: "alice", createdAt: now)
        let issue20 = FeedbackIssue(number: 20, title: "Issue 20", body: "", author: "bob", createdAt: now)

        var disk = FeedbackFollowUpState()
        disk.register(incident: id, date: now)
        try disk.associate(incident: id, candidates: [issue10], manual: true)
        var sessionOther = FeedbackFollowUpState()
        sessionOther.register(incident: id, date: now)
        try sessionOther.associate(incident: id, candidates: [issue20], manual: true)
        disk.mergeRecoveredDiskHistory(sessionOther, compact: false)
        // Ensure disk starts with primary #10 and conflict #20 (or swap via merge order).
        var baseDisk = FeedbackFollowUpState()
        baseDisk.register(incident: id, date: now)
        try baseDisk.associate(incident: id, candidates: [issue10], manual: true)
        var with20 = FeedbackFollowUpState()
        with20.register(incident: id, date: now)
        try with20.associate(incident: id, candidates: [issue20], manual: true)
        with20.mergeRecoveredDiskHistory(baseDisk, compact: false)
        XCTAssertEqual(with20.reports.first?.issue?.number, 10)
        XCTAssertEqual(with20.reports.first?.conflictingIssue?.number, 20)

        // Both Session A and Session B load primary #10 + conflict #20.
        var sessionA = with20
        let loadedPrimariesB: [UUID: Int] = [id: 10]
        let loadedConflictsB: [UUID: Int] = [id: 20]
        var sessionB = with20

        // Session A switches to #20 (`adoptConflicting: true`) and persists.
        let resolution = try XCTUnwrap(sessionA.resolveIssueConflict(incident: id, adoptConflicting: true))
        var diskAfterA = with20
        try diskAfterA.mergeAtomicDelta(
            from: sessionA,
            loadedFromDisk: [id],
            untracked: [],
            loadedPrimariesFromDisk: [id: 10],
            loadedConflictsFromDisk: [id: 20],
            conflictResolutions: [id: resolution]
        )
        XCTAssertEqual(diskAfterA.reports.first?.issue?.number, 20)
        XCTAssertNil(diskAfterA.reports.first?.conflictingIssue)

        // Session B registers an unrelated report and saves its unchanged 10/20 snapshot.
        sessionB.register(incident: unrelatedID, date: now)
        var diskAfterB = diskAfterA
        try diskAfterB.mergeAtomicDelta(
            from: sessionB,
            loadedFromDisk: [id],
            untracked: [],
            loadedPrimariesFromDisk: loadedPrimariesB,
            loadedConflictsFromDisk: loadedConflictsB
        )
        let finalReport = try XCTUnwrap(diskAfterB.reports.first(where: { $0.incident == id }))
        XCTAssertEqual(finalReport.issue?.number, 20, "Adopted Issue #20 must remain primary")
        XCTAssertNil(finalReport.conflictingIssue, "Stale session B must not recreate resolved conflict #10")
        XCTAssertTrue(diskAfterB.reports.contains(where: { $0.incident == unrelatedID }))
    }

    // MARK: - Q12-04: Bounded deadlines for stalled initial read and stalled image analysis

    @MainActor
    func testQ12_04_StalledPrepareReadAndImageAnalysisExpireCleanly() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("stalled.md")
        try "# Stalled\n".write(to: mdURL, atomically: true, encoding: .utf8)

        // 1. Stalled initial file read after handshake times out and ignores late completion.
        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.fileReadTimeoutIntervalForTesting = 0.08
        let readLock = NSLock()
        var readEnteredFlag = false
        var readWorkerReturned = false
        let releaseRead = DispatchSemaphore(value: 0)
        vc.prepareFileReaderForTesting = { url, _, _ in
            readLock.lock(); readEnteredFlag = true; readLock.unlock()
            _ = releaseRead.wait(timeout: .now() + 5)
            defer {
                readLock.lock(); readWorkerReturned = true; readLock.unlock()
            }
            return try PreviewFileReader.read(url)
        }

        var prepareCallbackCount = 0
        vc.preparePreviewOfFile(at: mdURL) { _ in prepareCallbackCount += 1 }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            readLock.lock(); defer { readLock.unlock() }; return readEnteredFlag
        })
        XCTAssertTrue(waitUntil(timeout: 2.0) { prepareCallbackCount == 1 })
        XCTAssertTrue(vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .fileRead })

        // B13-40: Release late worker, observe worker return AND main-queue drain before asserting!
        releaseRead.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            readLock.lock(); defer { readLock.unlock() }; return readWorkerReturned
        })
        var readBarrierDone = false
        DispatchQueue.main.async { readBarrierDone = true }
        XCTAssertTrue(waitUntil(timeout: 2.0) { readBarrierDone })
        XCTAssertEqual(prepareCallbackCount, 1)
        XCTAssertTrue(vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .fileRead })

        // 2. Stalled image analysis times out, releases busy state, presents recovery, and ignores late completion.
        let vc2 = makeIsolatedController()
        _ = vc2.view
        vc2.webView?.stopLoading()
        vc2.setWebViewLoadedForTesting(true)
        vc2.imageAnalysisTimeoutIntervalForTesting = 0.08
        let analysisLock = NSLock()
        var analysisEnteredFlag = false
        var analysisWorkerReturned = false
        let releaseAnalysis = DispatchSemaphore(value: 0)
        vc2.beforeImageAnalysisCompleteForTesting = {
            analysisLock.lock(); analysisEnteredFlag = true; analysisLock.unlock()
            _ = releaseAnalysis.wait(timeout: .now() + 5)
            analysisLock.lock(); analysisWorkerReturned = true; analysisLock.unlock()
        }
        vc2.currentURL = mdURL
        vc2.pendingMarkdown = "# With Image\n![a](a.png)\n"
        var renderOutcomes: [QuickLookReloadOutcome] = []
        vc2.renderCurrentModeForTesting { outcome in renderOutcomes.append(outcome) }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            analysisLock.lock(); defer { analysisLock.unlock() }; return analysisEnteredFlag
        })
        XCTAssertTrue(waitUntil(timeout: 2.0) { renderOutcomes == [.failed] })
        XCTAssertTrue(vc2.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .renderer })
        releaseAnalysis.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            analysisLock.lock(); defer { analysisLock.unlock() }; return analysisWorkerReturned
        })
        var analysisBarrierDone = false
        DispatchQueue.main.async { analysisBarrierDone = true }
        XCTAssertTrue(waitUntil(timeout: 2.0) { analysisBarrierDone })
        XCTAssertEqual(renderOutcomes, [.failed], "Late image analysis must deliver strictly one terminal callback")
        XCTAssertTrue(vc2.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .renderer })
    }

    // MARK: - Q12-05: Follow status query retires on Stop and paused waiting-lines probe allows only 1 in flight

    @MainActor
    func testQ12_05_FollowStatusPollRetiresOnStopAndSinglePausedProbeInFlight() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("follow-q12-05.md")
        try "# Follow\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.isWebViewLoaded = true
        vc.currentURL = mdURL
        vc.pendingMarkdown = "# Follow\n"

        var heldStatusReply: ((Any?, Error?) -> Void)?
        var evalCount = 0
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                evalCount += 1
                heldStatusReply = cb
            } else {
                cb(["ok": true, "status": "completed"], nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }

        // Start Follow, trigger a poll whose status reply stalls.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { vc.hasCommittedUsableRenderForTesting })
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(vc.isFollowPollBusyForTesting)
        XCTAssertEqual(evalCount, 1)

        // Stop Follow -> must retire stuck followPollBusy immediately!
        vc.perform(Selector(("stopFollowing")))
        XCTAssertFalse(vc.isFollowPollBusyForTesting)

        // Late reply from retired poll must be ignored!
        heldStatusReply?(["paused": true], nil)
        XCTAssertFalse(vc.isFollowPollBusyForTesting)

        // Paused waiting-lines probe: 5 consecutive ticks while 1st probe is held MUST dispatch ONLY 1 file query!
        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        var probeCallCount = 0
        vc.waitingLinesRevisionProviderForTesting = { url in
            probeCallCount += 1
            probeEntered.signal()
            _ = releaseProbe.wait(timeout: .now() + 5)
            return try PreviewFileReader.revision(at: url)
        }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb(["paused": true, "selected": false, "copying": false], nil)
            } else {
                cb(["ok": true, "status": "completed"], nil)
            }
        }
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { vc.isFollowEnabledForTesting })
        vc.triggerFollowPollTickForTesting()
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 3), .success)
        for _ in 0..<4 {
            vc.triggerFollowPollTickForTesting()
        }
        _ = waitUntil(timeout: 0.1) { false }
        XCTAssertEqual(probeCallCount, 1, "At most one paused waiting-lines filesystem probe may be in flight")
        releaseProbe.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !vc.isWaitingLinesProbeInFlightForTesting })
    }

    // MARK: - Q12-06: Post-handshake render timeout marks stalled WebView for replacement on retry

    @MainActor
    func testQ12_06_PostHandshakeTimeoutReplacesWebViewOnExplicitReload() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("timeout-q12-06.md")
        try "# Timeout\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.currentURL = mdURL
        vc.pendingMarkdown = "# Timeout\n"
        vc.renderTimeoutIntervalForTesting = 0.06
        vc.selectionProbeTimeoutForTesting = 0.04
        // Withhold both render and selection-probe JS completions.
        vc.asyncScriptRunnerForTesting = { _, _ in }
        vc.evalScriptRunnerForTesting = { _, _ in }

        let epochBefore = vc.currentWebViewEpochForTesting
        var outcome: QuickLookReloadOutcome?
        vc.renderCurrentModeForTesting { outcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { outcome == .failed })
        XCTAssertTrue(vc.isRendererReloadNeededForTesting, "Post-handshake timeout must mark stalled WebView for replacement")

        // Explicit manual reload MUST rebuild WebView into a fresh epoch!
        vc.triggerManualReloadForTesting()
        XCTAssertGreaterThan(vc.currentWebViewEpochForTesting, epochBefore)
    }

    // MARK: - Q12-07: Failed polls do not repeatedly rebuild an already-visible Source view

    @MainActor
    func testQ12_07_FailedPollsDoNotRebuildAlreadyVisibleSourceView() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("source-q12-07.md")
        try "# Source View\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.isWebViewLoaded = true
        vc.currentURL = mdURL
        vc.currentViewMode = .source
        vc.pendingMarkdown = "# Source View\n"

        var sourceEvalCount = 0
        vc.evalScriptRunnerForTesting = { _, cb in
            sourceEvalCount += 1
            cb(["ok": true, "status": "completed"], nil)
        }

        var initialOutcome: QuickLookReloadOutcome?
        vc.renderCurrentModeForTesting { initialOutcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { initialOutcome == .succeeded })
        XCTAssertEqual(sourceEvalCount, 1)
        XCTAssertTrue(vc.hasCommittedUsableRenderForTesting)
        let stableScope = vc.currentFeedbackScopeForTesting

        // Simulate disconnected volume on two successive polls.
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        var fail1: QuickLookReloadOutcome?
        var fail2: QuickLookReloadOutcome?
        vc.triggerPollUnchangedCheckForTesting { fail1 = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { fail1 == .failed })
        vc.triggerPollUnchangedCheckForTesting { fail2 = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { fail2 == .failed })

        // Source view must NOT have been rebuilt and feedback scope must stay stable!
        XCTAssertEqual(sourceEvalCount, 1)
        XCTAssertEqual(vc.currentFeedbackScopeForTesting, stableScope)
    }

    // MARK: - Q12-08: Slider change during in-flight history write preserves final value and return-to-initial

    func testQ12_08_SliderChangeDuringInFlightWritePreservesFinalValue() throws {
        let historyFile = isolation.rootDirectory.appendingPathComponent("settings-q12-08.json")
        let store = SettingsHistoryStore(fileURL: historyFile, appVersion: "1.0.0")
        let write1Entered = DispatchSemaphore(value: 0)
        let releaseWrite1 = DispatchSemaphore(value: 0)
        var hookCount = 0
        store.beforeWriteForTesting = {
            hookCount += 1
            if hookCount == 1 {
                write1Entered.signal()
                _ = releaseWrite1.wait(timeout: .now() + 5)
            }
        }

        store.record(key: "baseFontSize", oldValue: 14.0, newValue: 16.0, source: .settings)
        var flushed1 = false
        store.flushAsync { _ in flushed1 = true }
        XCTAssertEqual(write1Entered.wait(timeout: .now() + 3), .success)

        // Move slider to 18 while write #1 (14 -> 16) is in flight!
        store.record(key: "baseFontSize", oldValue: 16.0, newValue: 18.0, source: .settings)
        releaseWrite1.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { flushed1 })

        // Flush second write and reload fresh from disk.
        store.flush()
        let reloaded = SettingsHistoryStore(fileURL: historyFile, appVersion: "1.0.0")
        let snap = reloaded.snapshot()
        XCTAssertEqual(snap.knownSettings["baseFontSize"], "18")
        XCTAssertEqual(snap.events.last?.newValue, "18")
        XCTAssertEqual(snap.events.map { "\($0.oldValue)->\($0.newValue)" }, ["14->16", "16->18"])

        // Also test returning back to 14 during an in-flight write (18 -> 16, then 16 -> 14 during write).
        let write3Entered = DispatchSemaphore(value: 0)
        let releaseWrite3 = DispatchSemaphore(value: 0)
        var returnHookFired = false
        reloaded.beforeWriteForTesting = {
            if !returnHookFired {
                returnHookFired = true
                write3Entered.signal()
                _ = releaseWrite3.wait(timeout: .now() + 5)
            }
        }
        reloaded.record(key: "baseFontSize", oldValue: 18.0, newValue: 16.0, source: .settings)
        var flushed3 = false
        reloaded.flushAsync { _ in flushed3 = true }
        XCTAssertEqual(write3Entered.wait(timeout: .now() + 3), .success)
        reloaded.record(key: "baseFontSize", oldValue: 16.0, newValue: 14.0, source: .settings)
        releaseWrite3.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { flushed3 })
        reloaded.flush()

        let reloaded2 = SettingsHistoryStore(fileURL: historyFile, appVersion: "1.0.0")
        XCTAssertEqual(reloaded2.snapshot().knownSettings["baseFontSize"], "14")
        XCTAssertEqual(reloaded2.snapshot().events.last?.newValue, "14")
    }

    // MARK: - Q12-09: Older incident write does not drop newer supplemental diagnostics for same UUID

    func testQ12_09_OlderIncidentWriteDoesNotDropNewerSupplementalDiagnostics() throws {
        let storeURL = isolation.rootDirectory.appendingPathComponent("incidents-q12-09.json")
        let store = ErrorIncidentStore(fileURL: storeURL, asyncPersistence: true)
        let write1Entered = DispatchSemaphore(value: 0)
        let releaseWrite1 = DispatchSemaphore(value: 0)
        var writes = 0
        store.beforeWriteForTesting = {
            writes += 1
            if writes == 1 {
                write1Entered.signal()
                _ = releaseWrite1.wait(timeout: .now() + 5)
            }
        }

        let initial = ErrorIncident(kind: .fileRead, source: .app)
        store.record(initial)
        XCTAssertEqual(write1Entered.wait(timeout: .now() + 3), .success)

        // While initial write is held, record an enriched copy of the SAME incident UUID with supplemental quickLookCheck!
        var enriched = initial
        enriched.quickLookCheck = IncidentQuickLookCheck(
            date: Date(),
            fields: ["installedCopyRegistered": "true", "signature": "valid"]
        )
        store.record(enriched)

        releaseWrite1.signal()
        store.flush()

        XCTAssertEqual(store.incidents.first(where: { $0.id == initial.id })?.quickLookCheck?.fields["installedCopyRegistered"], "true")
        let reloaded = ErrorIncidentStore(fileURL: storeURL, asyncPersistence: false)
        XCTAssertEqual(reloaded.incidents.first(where: { $0.id == initial.id })?.quickLookCheck?.fields["installedCopyRegistered"], "true")
    }

    // MARK: - Q12-10: Clearing error history asynchronously never blocks main thread and preserves post-clear records

    func testQ12_10_ClearErrorHistoryAsyncDoesNotBlockMainAndPreservesPostClearRecord() throws {
        let storeURL = isolation.rootDirectory.appendingPathComponent("incidents-q12-10.json")
        let store = ErrorIncidentStore(fileURL: storeURL, asyncPersistence: true)
        let writeEntered = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        var blockedOnce = false
        store.beforeWriteForTesting = {
            if !blockedOnce {
                blockedOnce = true
                writeEntered.signal()
                _ = releaseWrite.wait(timeout: .now() + 5)
            }
        }

        let oldIncident = ErrorIncident(kind: .renderer, source: .app)
        store.record(oldIncident)
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 3), .success)

        var clearResult: Bool?
        var mainCallbackRanWhileBlocked = false
        store.clearAsync(timeout: 2.0) { ok in clearResult = ok }
        DispatchQueue.main.async { mainCallbackRanWhileBlocked = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainCallbackRanWhileBlocked }, "Main thread must run while writer is still held")

        // Record a brand new incident AFTER clearAsync was requested.
        let newerIncident = ErrorIncident(kind: .exportPDF, source: .app)
        store.record(newerIncident)

        releaseWrite.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { clearResult == true })
        store.flush()

        let reloaded = ErrorIncidentStore(fileURL: storeURL, asyncPersistence: false)
        XCTAssertFalse(reloaded.incidents.contains(where: { $0.id == oldIncident.id }))
        XCTAssertTrue(reloaded.incidents.contains(where: { $0.id == newerIncident.id }))
    }

    // MARK: - Q12-11: Large multiline diagnostics use O(log N) URL builds and respect 6000-byte bound

    func testQ12_11_LargeMultilineDiagnosticsBoundedURLBuildCount() {
        let incident = ErrorIncident(kind: .general, source: .app)
        let hugeMultiline = String(repeating: "x\n", count: 32_768)
        ErrorIncident.urlBuildCountForTesting = 0
        let result = incident.feedbackURLWithMetadata(
            includeDiagnostics: true,
            notes: "User details",
            customDiagnostics: hugeMultiline
        )
        XCTAssertTrue(result.truncated)
        XCTAssertLessThanOrEqual(result.url.absoluteString.utf8.count, 6000)
        XCTAssertTrue(result.url.absoluteString.contains(incident.id.uuidString))
        XCTAssertLessThanOrEqual(ErrorIncident.urlBuildCountForTesting, 25, "Binary search must avoid quadratic 30,000+ URL rebuilds")
    }

    // MARK: - Q12-12: Preview preparation and reading saves resolve paths off the main thread

    @MainActor
    func testQ12_12_PreviewPreparationResolvesMetadataOffMainThread() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("meta-q12-12.md")
        try "# Off-main metadata\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        let metaLock = NSLock()
        var metaEnteredFlag = false
        let releaseMeta = DispatchSemaphore(value: 0)
        var metaLookups = 0
        var metaWasOnMain = true
        vc.metadataLookupForTesting = { url in
            metaLock.lock()
            metaLookups += 1
            metaWasOnMain = Thread.isMainThread
            metaEnteredFlag = true
            metaLock.unlock()
            _ = releaseMeta.wait(timeout: .now() + 5)
            return (false, url.standardizedFileURL.resolvingSymlinksInPath().path)
        }
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }

        var prepDone = false
        vc.preparePreviewOfFile(at: mdURL) { _ in prepDone = true }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            metaLock.lock(); defer { metaLock.unlock() }; return metaEnteredFlag
        })
        metaLock.lock()
        let wasOnMain = metaWasOnMain
        metaLock.unlock()
        XCTAssertFalse(wasOnMain, "Metadata lookup must execute off the main thread")

        var mainSentinelRan = false
        DispatchQueue.main.async { mainSentinelRan = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainSentinelRan }, "Main thread must remain unblocked during metadata lookup")

        releaseMeta.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { prepDone && vc.currentDocumentCanonicalPathForTesting != nil })
        metaLock.lock()
        let finalLookups = metaLookups
        metaLock.unlock()
        XCTAssertEqual(finalLookups, 1, "Subsequent render must reuse cached canonical path without redundant lookup")
    }

    // MARK: - Q12-13: UsageTelemetrySession coalesces off-main snapshot reads without stalling UI

    @MainActor
    func testQ12_13_UsageTelemetryCoalescesOffMainSnapshotReadsAndIgnoresStaleSwitch() throws {
        // B13-39: First run a same-document positive control confirming an undisclosed enabled snapshot
        // actually mounts a disclosure banner in this exact configuration!
        let ctrlDir = isolation.rootDirectory.appendingPathComponent("telemetry-q12-13-ctrl")
        let cfgCtrl = URLSessionConfiguration.ephemeral
        cfgCtrl.protocolClasses = [R12UsageURLProtocol.self]
        let telemetryCtrl = UsageTelemetry(directory: ctrlDir, configuration: cfgCtrl)
        let ctrlView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        let ctrlSession = UsageTelemetrySession(source: "quicklook", telemetry: telemetryCtrl)
        defer { ctrlSession.stop() }
        var ctrlCallbackDone = false
        ctrlSession.onSnapshotCallbackFinishedForTesting = { ctrlCallbackDone = true }
        ctrlSession.attach(ctrlView, document: isolation.rootDirectory.appendingPathComponent("ctrl.md"))
        ctrlSession.setHostVisible(true)
        ctrlSession.rendered()
        XCTAssertTrue(waitUntil(timeout: 3.0) { ctrlCallbackDone })
        XCTAssertTrue(ctrlView.subviews.contains { $0 is NSStackView }, "Positive control: same-document snapshot must mount disclosure")

        // Now verify coalescing AND stale doc A rejection EVEN WHEN doc B is ready!
        let dir = isolation.rootDirectory.appendingPathComponent("telemetry-q12-13")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R12UsageURLProtocol.self]
        let telemetry = UsageTelemetry(directory: dir, configuration: cfg)

        let readLock = NSLock()
        var readEnteredFlag = false
        let releaseRead = DispatchSemaphore(value: 0)
        var readCount = 0
        var readWasOnMain = true
        telemetry.beforeSnapshotReadForTesting = {
            readLock.lock()
            readCount += 1
            let isFirst = (readCount == 1)
            readWasOnMain = Thread.isMainThread
            if isFirst { readEnteredFlag = true }
            readLock.unlock()
            if isFirst {
                _ = releaseRead.wait(timeout: .now() + 5)
            }
        }

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        let docA = isolation.rootDirectory.appendingPathComponent("a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("b.md")
        let session = UsageTelemetrySession(source: "quicklook", telemetry: telemetry)
        defer { session.stop() }

        var callbackCount = 0
        session.onSnapshotCallbackFinishedForTesting = { callbackCount += 1 }
        session.attach(view, document: docA)
        session.setHostVisible(true)
        session.rendered()

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            readLock.lock(); defer { readLock.unlock() }; return readEnteredFlag
        })
        XCTAssertFalse(readWasOnMain, "Snapshot read must never run synchronously on main thread")

        // Multiple ticks while the initial read is held must coalesce to strictly 1 outstanding read!
        let now = Date()
        for i in 1...4 {
            session.simulateTickForTesting(seconds: 1, now: now.addingTimeInterval(Double(i)))
        }
        var mainSentinel = false
        DispatchQueue.main.async { mainSentinel = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainSentinel })
        XCTAssertEqual(readCount, 1)

        // B13-39: Switch to doc B AND mark B ready while A's read is STILL in flight (so snapshotReadInFlight
        // blocks a second read for B, isolating the epoch/document guard from `ready == false`)!
        session.attach(view, document: docB)
        session.rendered()
        XCTAssertEqual(readCount, 1, "In-flight read A must prevent a separate read B from confounding stale-switch assertion")
        releaseRead.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { callbackCount == 1 }, "A's snapshot callback must be observed to finish")
        XCTAssertFalse(view.subviews.contains { $0 is NSStackView }, "Stale doc A snapshot must not mount disclosure on ready doc B")
    }

    // MARK: - Q12-14: Late search failure does not override a newer successful retry

    @MainActor
    func testQ12_14_LateSearchFailureCannotOverrideNewerSuccess() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("search-q12-14.md")
        try "# Search\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.currentURL = mdURL
        vc.setPendingMarkdownForTesting("# Search\n", fileSize: 9)
        var callbacks: [(Bool) -> Void] = []
        vc.searchDocumentOpener = { _, cb in callbacks.append(cb) }

        // Fire Cmd-F, advance document size/content so a second distinct Cmd-F supersedes the first
        // (identical repeated Cmd-F while pending is intentionally coalesced per Q22-34).
        let keyEvent = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3
        )!
        _ = vc.performKeyEquivalent(with: keyEvent)
        vc.setPendingMarkdownForTesting("# Search updated\n", fileSize: 17)
        _ = vc.performKeyEquivalent(with: keyEvent)
        XCTAssertEqual(callbacks.count, 2)

        // Second succeeds, then first fails late -> must NOT mount a search failure notice!
        callbacks[1](true)
        callbacks[0](false)
        XCTAssertFalse(vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .search })

        // Conversely, if an earlier search failed and mounted a notice, a later success removes it!
        _ = vc.performKeyEquivalent(with: keyEvent)
        callbacks[2](false)
        XCTAssertTrue(vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .search })
        _ = vc.performKeyEquivalent(with: keyEvent)
        callbacks[3](true)
        XCTAssertFalse(vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .search })
    }

    // MARK: - Q12-15: Unchanged head revision preserves unresolved tail/Follow reload error

    @MainActor
    func testQ12_15_UnchangedHeadPollPreservesUnresolvedTailFollowError() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("tail-err-q12-15.md")
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(repeating: 0x61, count: 3 * 1024 * 1024))
        data.append(0x00) // NUL in tail beyond 2 MiB head
        try data.write(to: mdURL)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.webView?.stopLoading()
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }

        var prepared = false
        vc.preparePreviewOfFile(at: mdURL) { _ in prepared = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { prepared && vc.hasCommittedUsableRenderForTesting })

        // Enable Follow after visible head commit -> tail decode fails and shows .reload notice.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .reload }
        })

        // Next unchanged metadata poll for the head MUST preserve the unresolved tail .reload notice!
        var pollOutcome: QuickLookReloadOutcome?
        vc.triggerPollUnchangedCheckForTesting { pollOutcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { pollOutcome == .succeeded })
        XCTAssertTrue(vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .reload })
    }

    // MARK: - Q12-16: Nested link title containing `]` does not hide enclosing image reference

    func testQ12_16_NestedLinkTitleWithClosingBracketPreservesImageReference() {
        let md = #"![See [docs](ref.md "a]")](chart.png)"#
        let destinations = MarkdownImageDataCollector.extractDocumentImageDestinations(in: md)
        XCTAssertEqual(destinations, ["chart.png"])
        XCTAssertEqual(FeedbackReproduction.references(md), ["chart.png"])

        // Invalid unclosed nested link retains literal-text fallback without crashing.
        let malformed = #"![See [docs](unclosed](chart.png)"#
        _ = MarkdownImageDataCollector.extractDocumentImageDestinations(in: malformed)
    }

    // MARK: - Q12-18: Live temporary ZIP owned by an open window survives sweep until released

    func testQ12_18_LiveTemporaryAttachmentSurvivesSweepUntilReleased() throws {
        let root = isolation.rootDirectory.appendingPathComponent("temp-attachments-q12-18", isDirectory: true)
        let incidentDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let prepDir = incidentDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: prepDir, withIntermediateDirectories: true)
        let zipURL = prepDir.appendingPathComponent("FluxMarkdown-reproduction.zip")
        try Data(repeating: 0x50, count: 1024).write(to: zipURL)

        IncidentDraft.retainActiveTemporaryAttachmentDirectory(for: zipURL)
        // Sweep with a future clock (+48h) AND tiny byte budget (1 byte): live owned directory MUST survive!
        let future = Date().addingTimeInterval(48 * 3600)
        IncidentDraft.sweepTemporaryAttachments(in: root, maxAge: 86400, maxTotalBytes: 1, now: future)
        XCTAssertTrue(FileManager.default.fileExists(atPath: zipURL.path))

        // After window releases ownership, sweep cleans it up cleanly.
        IncidentDraft.releaseActiveTemporaryAttachmentDirectory(for: zipURL)
        IncidentDraft.sweepTemporaryAttachments(in: root, maxAge: 86400, maxTotalBytes: 1, now: future)
        XCTAssertFalse(FileManager.default.fileExists(atPath: zipURL.path))
    }

    // MARK: - Q12-19: Failed settings-history writes enforce in-memory 200-event / 20-startup retention bounds

    func testQ12_19_FailedSettingsHistoryWritesEnforceInMemoryBounds() throws {
        let historyFile = isolation.rootDirectory.appendingPathComponent("future-schema-q12-19.json")
        let futureJSON = Data(#"{"schemaVersion":99,"events":[],"startups":[],"knownSettings":{}}"#.utf8)
        try futureJSON.write(to: historyFile)

        let store = SettingsHistoryStore(fileURL: historyFile, appVersion: "1.0.0")
        XCTAssertTrue(store.isUnreadableExistingFile)
        for i in 0..<250 {
            let oldVal = (i % 2 == 0)
            store.record(key: "showLineNumbers", oldValue: oldVal, newValue: !oldVal, source: .settings)
        }
        for _ in 0..<25 {
            store.startSession(settings: ["showLineNumbers": true], environment: ["appVersion": "1.0.0"])
        }
        store.flush()

        let snap = store.snapshot()
        XCTAssertLessThanOrEqual(snap.events.count, 200)
        XCTAssertLessThanOrEqual(snap.startups.count, 20)
        // Future-schema file must remain untouched!
        XCTAssertEqual(try Data(contentsOf: historyFile), futureJSON)
    }

    // MARK: - Q12-20: Concurrent local edit during Clear Settings History retains .settings source without misclassification

    func testQ12_20_ConcurrentLocalEditDuringClearRetainsSettingsSource() throws {
        let historyFile = isolation.rootDirectory.appendingPathComponent("settings-q12-20.json")
        let store = SettingsHistoryStore(fileURL: historyFile, appVersion: "1.0.0")
        store.record(key: "showLineNumbers", oldValue: true, newValue: false, source: .settings)
        store.flush()

        let clearEntered = DispatchSemaphore(value: 0)
        let releaseClear = DispatchSemaphore(value: 0)
        var heldOnce = false
        store.beforeWriteForTesting = {
            if !heldOnce {
                heldOnce = true
                clearEntered.signal()
                _ = releaseClear.wait(timeout: .now() + 5)
            }
        }

        var clearOK: Bool?
        store.clearAsync(settings: ["showLineNumbers": false]) { clearOK = $0 }
        XCTAssertEqual(clearEntered.wait(timeout: .now() + 3), .success)

        // Toggle showLineNumbers on while Clear is in flight.
        store.record(key: "showLineNumbers", oldValue: false, newValue: true, source: .settings)
        releaseClear.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { clearOK == true })

        // Observing the matching on-disk value must NOT add a duplicate .externalObserved event!
        store.observe(settings: ["showLineNumbers": true])
        store.flush()

        let reloaded = SettingsHistoryStore(fileURL: historyFile, appVersion: "1.0.0")
        let lineEvents = reloaded.snapshot().events.filter { $0.key == "showLineNumbers" }
        XCTAssertEqual(lineEvents.count, 1)
        XCTAssertEqual(lineEvents.first?.source, .settings)
        XCTAssertEqual(lineEvents.first?.newValue, "true")
    }

    // MARK: - Q12-22: Oversized-document diagram export fallback guidance accurately describes Copy PNG

    @MainActor
    func testQ12_22_OversizedDiagramFallbackGuidanceDescribesCopyPNG() {
        let bridge = DiagramExportBridge()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let gen = UUID().uuidString
        for action in ["png", "svg"] {
            let req = DiagramExportRequest(id: action == "png" ? "1" : "2", generation: gen, action: action, svg: "<svg><rect/></svg>")
            bridge.handleRequest(req, webView: webView, generation: gen, fileURL: URL(fileURLWithPath: "/tmp/huge.md"), quickLook: true, canOpenInHostApp: false, isCurrent: { true }, reload: {})
            let notice = webView.subviews.compactMap { $0 as? IncidentNotice }.last
            XCTAssertNotNil(notice)
            XCTAssertEqual(notice?.primaryRecoveryTitleForTesting, ErrorFeedback.text("Copy PNG"))
            let texts = notice?.allTextFieldStringsForTesting.joined(separator: " ") ?? ""
            XCTAssertTrue(texts.contains("PNG"), "Guidance for \(action) must describe the Copy PNG fallback")
            XCTAssertFalse(texts.contains("Reveal it in Finder"), "Guidance must not advertise an unavailable Finder action")
        }
    }

    // MARK: - Q12-23: UTF-16 document whose decoded UTF-8 exceeds 20 MiB fails with fileReadTooLarge before selection commits

    func testQ12_23_UTF16DocumentExceedingDecodedUTF8LimitThrowsTooLarge() throws {
        let bigUTF16 = isolation.rootDirectory.appendingPathComponent("big-utf16.md")
        // 7,500,000 copies of '中' (U+4E2D): 15 MB UTF-16LE (fits 20 MiB raw limit), 22.5 MB UTF-8 (exceeds 20 MiB)!
        let count = 7_500_000
        var bytes = Data(capacity: 2 + count * 2)
        bytes.append(contentsOf: [0xFF, 0xFE]) // UTF-16LE BOM
        var chunk = Data(capacity: 20_000)
        for _ in 0..<10_000 { chunk.append(contentsOf: [0x2D, 0x4E]) }
        for _ in 0..<(count / 10_000) { bytes.append(chunk) }
        try bytes.write(to: bigUTF16)

        XCTAssertThrowsError(try FeedbackReproduction.document(bigUTF16)) { error in
            let cocoa = error as? CocoaError
            XCTAssertEqual(cocoa?.code, .fileReadTooLarge)
        }

        // Smaller valid UTF-16LE document succeeds.
        let smallUTF16 = isolation.rootDirectory.appendingPathComponent("small-utf16.md")
        var smallBytes = Data([0xFF, 0xFE, 0x2D, 0x4E, 0x0A, 0x00])
        try smallBytes.write(to: smallUTF16)
        let snap = try FeedbackReproduction.document(smallUTF16)
        XCTAssertEqual(snap.source, "中\n")
        _ = smallBytes
    }

    // MARK: - Feedback Panel Visual Design System & Responsive Height Invariants

    func testFeedbackPanelStyleCoverageAndReportWindowResponsiveHeight() throws {
        // Every FailureKind resolves a valid contextual SF Symbol badge.
        for kind in FailureKind.allCases {
            let style = FeedbackPanelStyle.badgeStyle(for: kind)
            XCTAssertNotNil(
                FeedbackPanelStyle.symbol(style.symbol, fallbacks: style.fallbacks),
                "FailureKind.\(kind.rawValue) must resolve a valid SF Symbol"
            )
        }
        XCTAssertEqual(FeedbackPanelStyle.layoutDirection(for: "ar"), .rightToLeft)
        XCTAssertEqual(FeedbackPanelStyle.layoutDirection(for: "en"), .leftToRight)

        // IncidentReportWindow mounts adaptive canvas + expands/collapses height cleanly without leaving dead void.
        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        draft.includeDocument = false
        let controller = IncidentReportWindow(draft: draft)
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.contentView is FeedbackCanvasView)
        let collapsedHeight = window.frame.height
        XCTAssertGreaterThanOrEqual(collapsedHeight, window.minSize.height)

        controller.clickToggleTechnicalForTesting()
        XCTAssertFalse(controller.isTechnicalHiddenForTesting)
        let expandedHeight = window.frame.height
        XCTAssertGreaterThan(expandedHeight, collapsedHeight, "Expanding Diagnostics must grow window height to fit details")

        controller.clickToggleTechnicalForTesting()
        XCTAssertTrue(controller.isTechnicalHiddenForTesting)
        XCTAssertLessThan(window.frame.height, expandedHeight, "Collapsing Diagnostics must restore snug height")
    }
}
