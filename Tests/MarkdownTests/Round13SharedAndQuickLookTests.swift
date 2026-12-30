import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R13MockSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var receivedResponse: URLResponse?
    var receivedData = Data()
    var finished = false
    var failedError: Error?

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    func didReceive(_ response: URLResponse) { receivedResponse = response }
    func didReceive(_ data: Data) { receivedData.append(data) }
    func didFinish() { finished = true }
    func didFailWithError(_ error: any Error) { failedError = error }
}

final class Round13SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r13-shared")
        IncidentNotice.copyReportWriter = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
    }

    override func tearDown() {
        IncidentNotice.copyReportWriter = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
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

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.markdownquicklook.r13.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedController(storeURL: URL? = nil) -> PreviewViewController {
        let url = storeURL ?? isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: url, alwaysReload: false),
            localStore: makeIsolatedDefaults(),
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

    // MARK: - Q13-01: Earlier record worker B cannot sweep post-Clear record C out of uncommittedAdditions


    // MARK: - Q13-02: Clear Error History preserves newer closed draft edits whose incident survived


    // MARK: - Q13-03: Pending slider edits on opposite sides of Clear split cleanly

    func testQ13_03_SliderEditsAcrossClearBoundarySplitInsteadOfMerging() throws {
        let historyFile = isolation.rootDirectory.appendingPathComponent("q13-03-settings.json")
        let store = SettingsHistoryStore(fileURL: historyFile, appVersion: "1.0.0")

        let clearEntered = DispatchSemaphore(value: 0)
        let releaseClear = DispatchSemaphore(value: 0)
        let hookLock = NSLock()
        var blocked = false
        store.beforeWriteForTesting = {
            hookLock.lock()
            let first = !blocked
            blocked = true
            hookLock.unlock()
            if first {
                clearEntered.signal()
                _ = releaseClear.wait(timeout: .now() + 5)
            }
        }

        // Pre-clear slider edit 14 -> 16 (unflushed in debounce pending map).
        store.record(key: "baseFontSize", oldValue: 14.0, newValue: 16.0, source: .settings)

        var clearOK: Bool?
        store.clearAsync(settings: ["baseFontSize": 16.0]) { ok in clearOK = ok }
        XCTAssertEqual(clearEntered.wait(timeout: .now() + 3), .success)

        // Post-clear edit 16 -> 18 from the SAME source must NOT merge into 14 -> 18!
        store.record(key: "baseFontSize", oldValue: 16.0, newValue: 18.0, source: .settings)
        releaseClear.signal()

        XCTAssertTrue(waitUntil(timeout: 5.0) { clearOK != nil })
        XCTAssertEqual(clearOK, true)
        store.flush()

        let events = store.snapshot().events
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.oldValue, "16")
        XCTAssertEqual(events.first?.newValue, "18")

        // Also test moving BACK to 14 after Clear: 16 -> 14 MUST survive (never cancelled out against pre-clear 14)!
        let historyFile2 = isolation.rootDirectory.appendingPathComponent("q13-03-back.json")
        let store2 = SettingsHistoryStore(fileURL: historyFile2, appVersion: "1.0.0")
        let entered2 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        var blocked2 = false
        store2.beforeWriteForTesting = {
            hookLock.lock()
            let first = !blocked2
            blocked2 = true
            hookLock.unlock()
            if first {
                entered2.signal()
                _ = release2.wait(timeout: .now() + 5)
            }
        }
        store2.record(key: "baseFontSize", oldValue: 14.0, newValue: 16.0, source: .settings)
        var clear2OK: Bool?
        store2.clearAsync(settings: ["baseFontSize": 16.0]) { ok in clear2OK = ok }
        XCTAssertEqual(entered2.wait(timeout: .now() + 3), .success)
        store2.record(key: "baseFontSize", oldValue: 16.0, newValue: 14.0, source: .settings)
        release2.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { clear2OK != nil })
        store2.flush()

        let events2 = store2.snapshot().events
        XCTAssertEqual(events2.count, 1)
        XCTAssertEqual(events2.first?.oldValue, "16")
        XCTAssertEqual(events2.first?.newValue, "14")
    }

    // MARK: - Q13-04: Cycling across 3+ archived note drafts preserves every unsent draft


    // MARK: - Q13-05: Quick Look feedback handoff preserves >600-char notes within 8000-byte limit and falls back cleanly when oversized


    // MARK: - Q13-06: Long-lived Source View selection defers timeout via selection probe and commits once cleared

    @MainActor
    func testQ13_06_DeferredSourceViewSelectionDefersTimeoutUntilCleared() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("source-select.md")
        try "# Original\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.currentURL = mdURL
        vc.pendingMarkdown = "# Original\n"
        vc.webView?.isHidden = false
        vc.renderTimeoutIntervalForTesting = 0.08
        vc.selectionProbeTimeoutForTesting = 0.08

        // Switch to Source mode and commit an initial render so `hasCommittedUsableRenderForCurrentDocument == true`.
        var selectedActive = false
        var probeCount = 0
        var deferredSourceCallback: ((Result<Any, Error>) -> Void)?

        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                probeCount += 1
                cb(["paused": false, "selected": selectedActive, "copying": false], nil)
            } else {
                cb(["ok": true, "status": "completed"], nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { _, cb in
            deferredSourceCallback = cb
        }

        // Initial non-deferred source render commits via evalScriptRunner.
        vc.perform(Selector(("toggleViewMode")))
        XCTAssertTrue(waitUntil(timeout: 2.0) { vc.hasCommittedUsableRenderForTesting })

        // Now hold selection active and trigger a deferred Source refresh (force == false).
        selectedActive = true
        vc.pendingMarkdown = "# Updated on Disk\n"
        var refreshOutcome: QuickLookReloadOutcome?
        vc.renderCurrentModeForTesting { outcome in refreshOutcome = outcome }

        // Wait past 2 full render deadlines while selection stays active: MUST probe selection, MUST NOT fail or reload!
        XCTAssertTrue(waitUntil(timeout: 2.0) { probeCount >= 2 })
        XCTAssertNil(refreshOutcome)
        XCTAssertFalse(vc.isRendererReloadNeededForTesting)
        XCTAssertFalse(vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .source })

        // Clear selection and let the deferred Source render finish -> commits cleanly ONCE!
        selectedActive = false
        deferredSourceCallback?(.success(["ok": true, "status": "completed"]))
        XCTAssertTrue(waitUntil(timeout: 2.0) { refreshOutcome == .succeeded })
        XCTAssertFalse(vc.isRendererReloadNeededForTesting)
    }

    // MARK: - Q13-07: Timed-out preview A whose completion synchronously starts preview B must not cancel B

    @MainActor
    func testQ13_07_TimedOutPreviewReentryDoesNotCancelReplacementPreviewB() throws {
        let urlA = isolation.rootDirectory.appendingPathComponent("a.md")
        let urlB = isolation.rootDirectory.appendingPathComponent("b.md")
        try "# A\n".write(to: urlA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: urlB, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.fileReadTimeoutIntervalForTesting = 0.08

        let aReadLock = NSLock()
        var aReadEntered = false
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }

        vc.prepareFileReaderForTesting = { url, limit, cancel in
            if url == urlA {
                aReadLock.lock(); aReadEntered = true; aReadLock.unlock()
                _ = releaseA.wait(timeout: .now() + 5)
                throw CocoaError(.userCancelled)
            }
            return try PreviewFileReader.read(url, limit: limit, shouldCancel: cancel)
        }

        var bCompleted = false
        var bError: Error?
        var aCompleted = false
        vc.preparePreviewOfFile(at: urlA) { _ in
            aCompleted = true
            vc.fileReadTimeoutIntervalForTesting = 2.0
            vc.preparePreviewOfFile(at: urlB) { err in
                bCompleted = true
                bError = err
            }
        }

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            aReadLock.lock(); defer { aReadLock.unlock() }; return aReadEntered
        })
        XCTAssertTrue(waitUntil(timeout: 3.0) { aCompleted && bCompleted })
        XCTAssertNil(bError, "Synchronously re-entered preview B must NOT receive userCancelled when A's timeout handler returns")
        XCTAssertEqual(vc.currentURL, urlB)
    }

    // MARK: - Q13-08: Unstable head read retries before rejecting queued Search with stale >32 MiB size

    @MainActor
    func testQ13_08_TruncatedRewriteMidPrepareRetriesAndLaunchesQueuedSearch() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("shrink.md")
        // Create a sparse 34 MiB file so open/fstat reports >32 MiB without wasting disk blocks.
        let fd = Darwin.open(mdURL.path, O_CREAT | O_RDWR | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(ftruncate(fd, 34 * 1024 * 1024), 0)
        Darwin.close(fd)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        var searchLaunchedURL: URL?
        vc.searchDocumentOpener = { url, cb in
            searchLaunchedURL = url
            cb(true)
        }

        var readAttempts = 0
        vc.prepareFileReaderForTesting = { url, limit, shouldCancel in
            readAttempts += 1
            let isFirst = (readAttempts == 1)
            return try PreviewFileReader.read(
                url,
                limit: limit,
                shouldCancel: shouldCancel,
                onRevisionOpened: isFirst ? { _ in
                    // Truncate and rewrite the file in-place to a small valid document after fstat!
                    try? "# Now Small\n".write(to: url, atomically: false, encoding: .utf8)
                } : nil
            )
        }

        vc.triggerSearchRequestForTesting()
        var prepareDone = false
        vc.preparePreviewOfFile(at: mdURL) { _ in prepareDone = true }

        XCTAssertTrue(waitUntil(timeout: 3.0) { prepareDone })
        XCTAssertGreaterThanOrEqual(readAttempts, 2, "Quick Look must retry when changedDuringRead is set")
        XCTAssertNotNil(searchLaunchedURL, "Queued Search must launch after retry observes the real small file size")
        XCTAssertFalse(vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .search })
    }

    // MARK: - Q13-09: Failed Follow status JS query preserves paused state without triggering tail reads

    @MainActor
    func testQ13_09_FailedFollowStatusQueryPreservesPausedStateAndBlocksTailReads() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("follow-paused.md")
        try "# Line 1\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.currentURL = mdURL
        vc.pendingMarkdown = "# Line 1\n"

        var statusReply: (Any?, Error?) = (["paused": true, "selected": false, "copying": false], nil)
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb(statusReply.0, statusReply.1)
            } else {
                cb(["ok": true, "status": "completed"], nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }

        var reloadReadCalls = 0
        vc.reloadFileReaderForTesting = { url, limit, _, _, _, _, _, cancel in
            reloadReadCalls += 1
            return try PreviewFileReader.read(url, limit: limit, shouldCancel: cancel)
        }

        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { reloadReadCalls == 1 && vc.hasCommittedUsableRenderForTesting })

        // First poll reports paused = true.
        vc.triggerFollowPollTickForTesting()
        XCTAssertEqual(reloadReadCalls, 1)

        // Mutate file on disk, then return a JS evaluation error with nil result!
        try "# Line 1\n# Line 2\n".write(to: mdURL, atomically: true, encoding: .utf8)
        statusReply = (nil, NSError(domain: WKErrorDomain, code: 4))
        vc.triggerFollowPollTickForTesting()
        _ = waitUntil(timeout: 0.15) { false }

        XCTAssertEqual(reloadReadCalls, 1, "Failed Follow status query MUST NOT read the changed tail while paused")

        // Unusable non-dictionary status payload must also preserve paused state.
        statusReply = ("unexpected", nil)
        vc.triggerFollowPollTickForTesting()
        _ = waitUntil(timeout: 0.15) { false }
        XCTAssertEqual(reloadReadCalls, 1)

        // Only a valid unpaused response resumes native disk reads.
        statusReply = (["paused": false, "selected": false, "copying": false], nil)
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { reloadReadCalls == 2 })
    }

    // MARK: - Q13-10: Cancelled stalled read in generation 1 does not block generation 2 on a healthy volume

    func testQ13_10_StalledOldGenerationDoesNotBlockNewGenerationLocalImage() throws {
        let img1 = isolation.rootDirectory.appendingPathComponent("stalled.png")
        let img2 = isolation.rootDirectory.appendingPathComponent("healthy.png")
        let png1 = Data([0x89, 0x50, 0x4E, 0x47, 1, 1, 1, 1])
        let png2 = Data([0x89, 0x50, 0x4E, 0x47, 2, 2, 2, 2])
        try png1.write(to: img1)
        try png2.write(to: img2)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = isolation.rootDirectory
        handler.allowedFileURLs = [img1]

        let webView = WKWebView(frame: .zero)
        let stalledEntered = DispatchSemaphore(value: 0)
        let releaseStalled = DispatchSemaphore(value: 0)
        defer { releaseStalled.signal() }

        handler.readResourceOverride = { resource, _, _ in
            if resource.canonicalURL.lastPathComponent == "stalled.png" {
                stalledEntered.signal()
                _ = releaseStalled.wait(timeout: .now() + 5)
                throw CocoaError(.userCancelled)
            }
            return png2
        }

        let task1 = R13MockSchemeTask(url: URL(string: "local-md://\(img1.path)")!)
        handler.webView(webView, start: task1)
        XCTAssertEqual(stalledEntered.wait(timeout: .now() + 3), .success)

        // Switch to generation 2 while generation 1's read is STILL blocked!
        handler.allowedFileURLs = [img2]
        let task2 = R13MockSchemeTask(url: URL(string: "local-md://\(img2.path)")!)
        handler.webView(webView, start: task2)

        // Generation 2 MUST complete cleanly BEFORE generation 1 is ever released!
        XCTAssertTrue(waitUntil(timeout: 3.0) { task2.finished })
        XCTAssertNil(task2.failedError)
        XCTAssertEqual(task2.receivedData, png2)
        XCTAssertNotNil(task1.failedError)
    }

    // MARK: - Q13-11: Stalled replacement document times out cleanly and never blocks another window's metadata


    // MARK: - Q13-12 / H13-09: Cancelling PDF print dispatches staging cleanup off main thread

    @MainActor
    func testQ13_12_CancelPDFPrintDispatchesStagingCleanupOffMain() throws {
        let staging = isolation.rootDirectory.appendingPathComponent(".flux-pdf-test.pdf")
        let dest = isolation.rootDirectory.appendingPathComponent("out.pdf")
        try Data("pdf".utf8).write(to: staging)

        let arbiter = PDFPublicationArbiter()
        let queue = DestinationPublicationQueue()
        let ticket = queue.reserveTicket()
        let runner = PDFPrintOperationRunner(
            stagingURL: staging,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "test.pdf.io"),
            arbiter: arbiter,
            destinationTicket: ticket,
            beginCommit: nil,
            completion: { _ in }
        )

        // Mark staging started via a lightweight view print operation or test helper path:
        let offscreen = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 200, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        offscreen.alphaValue = 0
        let dummyView = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let printInfo = NSPrintInfo(dictionary: [.jobDisposition: NSPrintInfo.JobDisposition.save, .jobSavingURL: staging])
        let op = NSPrintOperation(view: dummyView, printInfo: printInfo)
        op.showsPrintPanel = false
        op.showsProgressPanel = false

        let cleanupEntered = DispatchSemaphore(value: 0)
        let releaseCleanup = DispatchSemaphore(value: 0)
        defer { releaseCleanup.signal() }
        var cleanupRanOnMain: Bool?

        PDFPrintOperationRunner.removeStagingItemForTesting = { url in
            cleanupRanOnMain = Thread.isMainThread
            cleanupEntered.signal()
            _ = releaseCleanup.wait(timeout: .now() + 5)
            try? FileManager.default.removeItem(at: url)
        }

        runner.start(op, for: offscreen)
        // Cancelling on the main thread MUST return immediately even while staging removal blocks!
        let start = ProcessInfo.processInfo.systemUptime
        runner.cancelAndCleanup()
        let elapsed = ProcessInfo.processInfo.systemUptime - start

        XCTAssertLessThan(elapsed, 0.25, "cancelAndCleanup must not block main thread on staging removal")
        XCTAssertTrue(arbiter.isCancelled)
        XCTAssertEqual(cleanupEntered.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(cleanupRanOnMain, false, "Staging removal must run off the main thread")
        releaseCleanup.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !FileManager.default.fileExists(atPath: staging.path) })
    }

    // MARK: - Q13-13: Fallback notice fits 320x240 with 52pt inset in English & Arabic with scrollable reachability


    // MARK: - Q13-14: Late reload read never fires completion a second time and cancelActiveRead settles once

    @MainActor
    func testQ13_14_ReloadReadSettlesStrictlyOnceOnTimeoutAndOnCancel() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("reload-once.md")
        let mdURL2 = isolation.rootDirectory.appendingPathComponent("reload-two.md")
        try "# One\n".write(to: mdURL, atomically: true, encoding: .utf8)
        try "# Two\n".write(to: mdURL2, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.currentURL = mdURL
        vc.pendingMarkdown = "# One\n"
        vc.fileReadTimeoutIntervalForTesting = 0.08

        let readEntered = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        vc.reloadFileReaderForTesting = { url, limit, _, _, _, _, _, _ in
            readEntered.signal()
            _ = releaseRead.wait(timeout: .now() + 5)
            return try PreviewFileReader.read(url, limit: limit)
        }

        var outcomes: [QuickLookReloadOutcome] = []
        vc.triggerManualReloadForTesting { outcomes.append($0) }
        XCTAssertEqual(readEntered.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(waitUntil(timeout: 2.0) { outcomes.count == 1 })
        XCTAssertEqual(outcomes, [.failed])

        // Release stalled background read -> MUST NOT invoke completion a second time!
        releaseRead.signal()
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(outcomes, [.failed], "Late reload completion after timeout must never fire a second time")

        // File switch cancelling an in-flight read must settle its completion ONCE immediately (before background read returns)!
        let readEntered2 = DispatchSemaphore(value: 0)
        let releaseRead2 = DispatchSemaphore(value: 0)
        defer { releaseRead2.signal() }
        vc.fileReadTimeoutIntervalForTesting = 10.0
        vc.reloadFileReaderForTesting = { url, limit, _, _, _, _, _, _ in
            readEntered2.signal()
            _ = releaseRead2.wait(timeout: .now() + 5)
            return try PreviewFileReader.read(url, limit: limit)
        }
        var outcomes2: [QuickLookReloadOutcome] = []
        vc.triggerManualReloadForTesting { outcomes2.append($0) }
        XCTAssertEqual(readEntered2.wait(timeout: .now() + 3), .success)

        vc.preparePreviewOfFile(at: mdURL2) { _ in }
        XCTAssertEqual(outcomes2, [.cancelled], "cancelActiveRead on document switch must settle active reload completion immediately")
        releaseRead2.signal()
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(outcomes2, [.cancelled])
    }

    // MARK: - Q13-15: Stalled waiting-lines metadata probe expires cleanly and rejects late reply

    @MainActor
    func testQ13_15_StalledWaitingLinesProbeExpiresAndRetiresOnResume() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("waiting-probe.md")
        try "# Wait\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.currentURL = mdURL
        vc.pendingMarkdown = "# Wait\n"
        vc.waitingLinesProbeTimeoutForTesting = 0.08

        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb(["paused": true, "selected": false, "copying": false], nil)
            } else {
                cb(["ok": true, "status": "completed"], nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }

        let probe1Entered = DispatchSemaphore(value: 0)
        let releaseProbe1 = DispatchSemaphore(value: 0)
        defer { releaseProbe1.signal() }
        var probeCalls = 0
        vc.waitingLinesRevisionProviderForTesting = { url in
            probeCalls += 1
            if probeCalls == 1 {
                probe1Entered.signal()
                _ = releaseProbe1.wait(timeout: .now() + 5)
            }
            return try PreviewFileReader.revision(at: url)
        }

        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { vc.hasCommittedUsableRenderForTesting })
        vc.triggerFollowPollTickForTesting()
        XCTAssertEqual(probe1Entered.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(vc.isWaitingLinesProbeInFlightForTesting)

        // Wait for logical deadline expiry -> activeWaitingLinesProbeToken clears so next poll CAN probe!
        XCTAssertTrue(waitUntil(timeout: 2.0) { !vc.isWaitingLinesProbeInFlightForTesting })

        // Trigger a second probe while probe 1 is STILL stuck -> probe 2 runs and succeeds!
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { probeCalls == 2 && !vc.isWaitingLinesProbeInFlightForTesting })
        releaseProbe1.signal()
    }

    // MARK: - Q13-16: After initial read timeout on an original symlink, Reload still accepts that symlink

    @MainActor
    func testQ13_16_TimedOutOriginalSymlinkRemainsAcceptedOnReloadWhileReplacedRegularFileRejected() throws {
        let realTarget = isolation.rootDirectory.appendingPathComponent("real-target.md")
        try "# Real Target\n".write(to: realTarget, atomically: true, encoding: .utf8)
        let symURL = isolation.rootDirectory.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: symURL, withDestinationURL: realTarget)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.fileReadTimeoutIntervalForTesting = 0.08

        let readLock = NSLock()
        var readEntered = false
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        vc.prepareFileReaderForTesting = { _, _, _ in
            readLock.lock(); readEntered = true; readLock.unlock()
            _ = releaseRead.wait(timeout: .now() + 5)
            throw CocoaError(.userCancelled)
        }
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }

        var prepareDone = false
        vc.preparePreviewOfFile(at: symURL) { _ in prepareDone = true }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            readLock.lock(); defer { readLock.unlock() }; return readEntered
        })
        XCTAssertTrue(waitUntil(timeout: 2.0) { prepareDone })
        releaseRead.signal()

        // After recovery, manual Reload MUST NOT reject the originally selected symbolic link!
        vc.fileReadTimeoutIntervalForTesting = 2.0
        var reloadOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { reloadOutcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { reloadOutcome == .succeeded })

        // Negative control: originally regular file replaced later with a symlink MUST still be rejected!
        let regularURL = isolation.rootDirectory.appendingPathComponent("regular.md")
        try "# Regular\n".write(to: regularURL, atomically: true, encoding: .utf8)
        let vc2 = makeIsolatedController()
        _ = vc2.view
        vc2.webView?.stopLoading()
        vc2.setWebViewLoadedForTesting(true)
        vc2.fileReadTimeoutIntervalForTesting = 0.08
        let readLock2 = NSLock()
        var entered2 = false
        let release2 = DispatchSemaphore(value: 0)
        defer { release2.signal() }
        vc2.prepareFileReaderForTesting = { _, _, _ in
            readLock2.lock(); entered2 = true; readLock2.unlock()
            _ = release2.wait(timeout: .now() + 5)
            throw CocoaError(.userCancelled)
        }
        var done2 = false
        vc2.preparePreviewOfFile(at: regularURL) { _ in done2 = true }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            readLock2.lock(); defer { readLock2.unlock() }; return entered2
        })
        XCTAssertTrue(waitUntil(timeout: 2.0) { done2 })
        release2.signal()

        try FileManager.default.removeItem(at: regularURL)
        try FileManager.default.createSymbolicLink(at: regularURL, withDestinationURL: realTarget)
        vc2.fileReadTimeoutIntervalForTesting = 2.0
        var reload2: QuickLookReloadOutcome?
        vc2.triggerManualReloadForTesting { reload2 = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { reload2 == .failed })
    }

    // MARK: - Q13-18: Malformed preference plist is read ONCE per observation/render and recovers cleanly

    func testQ13_18_MalformedPreferencesReadOncePerObservationAndRecoverOnFix() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-malformed.plist")
        try (["baseFontSize": 18.0, "uiLanguage": "de"] as NSDictionary).write(to: plistURL)

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let prefs = AppearancePreference(
            sharedStore: store,
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        XCTAssertEqual(prefs.baseFontSize, 18.0)

        // Corrupt the plist on disk and reset reload counter.
        try Data("<<<not valid plist>>>".utf8).write(to: plistURL, options: .atomic)
        store.resetDiskReloadCountForTesting()

        // One observation pass (14 diagnostic keys + language + appearance) MUST perform AT MOST 1 disk read!
        _ = prefs.observePreferenceChanges()
        XCTAssertEqual(store.diskReloadCountForTesting, 1, "observePreferenceChanges must not re-parse malformed plist per key")

        // Unchanged malformed plist revision must NOT be re-parsed again and must retain last good values (Q13-18, Q22-15)!
        store.resetDiskReloadCountForTesting()
        let renderPrefs = WebRendererHost.RenderingPreferences(from: prefs)
        XCTAssertEqual(store.diskReloadCountForTesting, 0, "Unchanged malformed plist fingerprint must not be re-parsed again (Q22-15)")
        XCTAssertEqual(renderPrefs.fontSize, 18.0)
        XCTAssertEqual(renderPrefs.uiLanguage, "de")

        // Replace with valid plist -> next observation recovers immediately!
        try (["baseFontSize": 20.0, "uiLanguage": "fr"] as NSDictionary).write(to: plistURL)
        store.resetDiskReloadCountForTesting()
        _ = prefs.observePreferenceChanges()
        XCTAssertEqual(store.diskReloadCountForTesting, 1)
        XCTAssertEqual(prefs.baseFontSize, 20.0)
        XCTAssertEqual(prefs.uiLanguage, "fr")
    }

    // MARK: - Q13-19: Quit predicate waits for explicit clear of unreadable settings history

    func testQ13_19_QuitPredicateWaitsForExplicitClearOfUnreadableHistory() throws {
        let historyURL = isolation.rootDirectory.appendingPathComponent("future-schema-history.json")
        try Data("{\"schemaVersion\":999}".utf8).write(to: historyURL)

        let history = SettingsHistoryStore(fileURL: historyURL, appVersion: "1.0.0")
        XCTAssertTrue(history.isUnreadableExistingFile)
        let storeURL = isolation.rootDirectory.appendingPathComponent("q13-19-prefs.plist")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: storeURL, alwaysReload: false),
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: history,
            reportSaveFailures: false
        )

        // Routine dirty edit on an unreadable file must NOT block quit.
        history.record(key: "baseFontSize", oldValue: 14.0, newValue: 16.0, source: .settings)
        XCTAssertFalse(prefs.hasPendingDiagnosticHistoryWrites)

        // Explicit user-initiated Clear while blocked BEFORE replacement MUST report pending quit-blocking writes!
        let clearEntered = DispatchSemaphore(value: 0)
        let releaseClear = DispatchSemaphore(value: 0)
        defer { releaseClear.signal() }
        history.beforeWriteForTesting = {
            clearEntered.signal()
            _ = releaseClear.wait(timeout: .now() + 5)
        }

        var clearDone: Bool?
        history.clearAsync(settings: prefs.diagnosticSettings) { clearDone = $0 }
        XCTAssertEqual(clearEntered.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(prefs.hasPendingDiagnosticHistoryWrites, "Explicit Clear in flight on unreadable file MUST block immediate quit")
        XCTAssertTrue(prefs.hasPendingSharedPreferenceWrites)

        releaseClear.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { clearDone == true })
        XCTAssertFalse(history.isUnreadableExistingFile)
        XCTAssertFalse(prefs.hasPendingDiagnosticHistoryWrites)
    }

    // MARK: - Q13-20: Stale generation-1 clear marker cannot delete generation-2 discovery or comment cursor


    // MARK: - Q13-21: Older Save Report success to A never hides a newer Save Report failure to B


    // MARK: - Q13-22: Programmatic note replacement & archive restore keep truncation warning/actions in sync

}
