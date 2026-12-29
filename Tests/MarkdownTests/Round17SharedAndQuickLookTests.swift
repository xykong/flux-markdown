import AppKit
import Foundation
import WebKit
import XCTest

private final class R17MockSchemeTask: NSObject, WKURLSchemeTask {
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

final class Round17SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r17-shared")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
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
        let suite = "com.xykong.Markdown.test.r17.\(UUID().uuidString)"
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

    // MARK: - Q17-01: Follow stops and surfaces reload incident after 3 automatic tail decode failures

    @MainActor
    func testQ17_01_FollowStopsAfterThreeAutomaticUndecodableTailTicksAndSurfacesOneReloadNotice() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q17-01-follow.md")
        try "# Initial Valid Log\nLine 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { _, done in
            done(["paused": false, "selected": false, "copying": false], nil)
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.markCommittedVisibleRenderForTesting()

        // Start Follow on the readable file so first tail render succeeds cleanly before injecting invalid bytes.
        let lock = NSLock()
        var contentReadAttempts = 0
        vc.onProductionContentReadAttemptForTesting = {
            lock.lock(); contentReadAttempts += 1; lock.unlock()
        }
        let attempts: () -> Int = { lock.lock(); defer { lock.unlock() }; return contentReadAttempts }

        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { attempts() >= 1 && vc.isFollowEnabledForTesting && vc.hasCommittedUsableRenderForTesting })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        lock.lock(); contentReadAttempts = 0; lock.unlock()

        // Replace with a truly undecodable binary revision (no UTF-16/UTF-32 BOM) and leave unchanged.
        try Data([0xFF, 0x80, 0x81, 0x00, 0x82, 0x83, 0x00, 0xFF]).write(to: fileURL, options: .atomic)

        // Tick 1 & Tick 2: Follow tries reading the tail, fails, stays enabled, no reload notice yet.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { attempts() == 1 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(vc.isFollowEnabledForTesting, "Follow should tolerate 1st transient failure")

        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { attempts() == 2 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(vc.isFollowEnabledForTesting, "Follow should tolerate 2nd transient failure")

        // Tick 3: Follow hits 3rd consecutive failure -> stops Follow, preserves old preview, shows 1 reload notice.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil {
            attempts() == 3 &&
            !vc.isFollowEnabledForTesting &&
            vc.currentAllNoticesForTesting().filter({ $0.failureKind == .reload }).count == 1
        })
        XCTAssertFalse(vc.isWebViewHiddenForTesting, "Old usable preview must remain visible")
        XCTAssertEqual(vc.currentAllNoticesForTesting().filter({ $0.failureKind == .reload }).count, 1)
    }

    // MARK: - Q17-02: Unchanged document does not repeatedly restart a failed first render / timed-out image scan

    @MainActor
    func testQ17_02_UnchangedPollDoesNotLoopAfterTimedOutImageScanUntilExplicitReload() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q17-02.md")
        try "# Doc with Image\n![pic](pic.png)\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.imageAnalysisTimeoutIntervalForTesting = 0.08

        let lock = NSLock()
        var scanCount = 0
        var shouldBlockFirst = true
        let scanEntered = DispatchSemaphore(value: 0)
        let releaseFirstScan = DispatchSemaphore(value: 0)
        defer { releaseFirstScan.signal() }

        vc.beforeImageAnalysisCompleteForTesting = {
            lock.lock()
            scanCount += 1
            let blockNow = shouldBlockFirst
            shouldBlockFirst = false
            lock.unlock()
            if blockNow {
                scanEntered.signal()
                _ = releaseFirstScan.wait(timeout: .now() + 5)
            }
        }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertEqual(scanEntered.wait(timeout: .now() + 3), .success)

        // Wait for initial image analysis timeout notice (Q22-28 preserves readable text and surfaces an `.images` notice).
        XCTAssertTrue(waitUntil {
            vc.hasCommittedUsableRenderForTesting &&
            vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .images })
        })
        // Dismiss the notice while leaving the controller mounted and file unchanged.
        vc.currentAllNoticesForTesting().first { $0.failureKind == .images }?.triggerCloseForTesting()
        XCTAssertTrue(vc.currentAllNoticesForTesting().filter({ $0.failureKind == .images }).isEmpty)

        // Tick multiple unchanged automatic polls: must NOT spawn another image scan or recreate the notice!
        for _ in 0..<4 {
            vc.triggerFollowPollTickForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        }
        lock.lock(); let scansAfterUnchangedPolls = scanCount; lock.unlock()
        XCTAssertEqual(scansAfterUnchangedPolls, 1, "Unchanged polls must not restart a timed-out resource scan")
        XCTAssertTrue(vc.currentAllNoticesForTesting().filter({ $0.failureKind == .images }).isEmpty)

        // Explicit manual Reload must run ONE retry and commit cleanly!
        releaseFirstScan.signal()
        var reloadOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { reloadOutcome = $0 }
        XCTAssertTrue(waitUntil { reloadOutcome == .succeeded && vc.hasCommittedUsableRenderForTesting })
        lock.lock(); let scansAfterReload = scanCount; lock.unlock()
        XCTAssertEqual(scansAfterReload, 2, "Explicit Reload must run exactly one retry scan")
    }

    // MARK: - Q17-03: Forced Source reload & same-file WebView rebuild preserve in-flight renderer feedback failure fallback

    @MainActor
    func testQ17_03_ForcedSourceAndWebViewRebuildPreserveInFlightRendererFeedbackFallback() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let fileA = isolation.rootDirectory.appendingPathComponent("q17-03-a.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("q17-03-b.md")
        try "# File A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# File B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let prepA = expectation(description: "prep A")
        vc.preparePreviewOfFile(at: fileA) { _ in prepA.fulfill() }
        wait(for: [prepA], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.markCommittedVisibleRenderForTesting()

        // 1. Record renderer error on File A and start Review ("inspect") handoff (delayed reply).
        let gen1 = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "typst", "generation": gen1, "id": "1", "reason": "operationFailed"])
        var pendingReply1: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, completion in
            pendingReply1 = completion
        }
        vc.handleErrorFeedbackForTesting(["action": "inspect", "kind": "typst", "generation": gen1, "id": "1", "reason": "operationFailed"])
        XCTAssertNotNil(pendingReply1)

        // Switch to Source & perform forced same-file Reload BEFORE broker replies.
        vc.toggleViewModeForTesting()
        let srcReload = expectation(description: "forced source reload")
        vc.triggerManualReloadForTesting { _ in srcReload.fulfill() }
        wait(for: [srcReload], timeout: 5.0)
        XCTAssertNotEqual(vc.currentFeedbackScopeForTesting, gen1, "Forced Source reload rotates scope")

        // Broker now replies failed -> fallback overlay MUST still appear for original incident!
        pendingReply1?(.failed)
        let fallbacks1 = vc.currentAllNoticesForTesting().filter(\.isFallbackOverlay)
        XCTAssertEqual(fallbacks1.count, 1, "Forced Source reload on same file must preserve in-flight feedback failure fallback")

        // Clear fallback and test WebContent rebuild on the SAME file.
        fallbacks1.first?.triggerCloseForTesting()
        let gen2 = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "mermaid", "generation": gen2, "id": "2", "reason": "operationFailed"])
        var pendingReply2: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, completion in
            pendingReply2 = completion
        }
        vc.handleErrorFeedbackForTesting(["action": "inspect", "kind": "mermaid", "generation": gen2, "id": "2", "reason": "operationFailed"])
        XCTAssertNotNil(pendingReply2)

        // Simulate WebContent termination + forced same-file Reload (rebuilds WebView).
        if let wv = vc.webView {
            vc.webViewWebContentProcessDidTerminate(wv)
        }
        XCTAssertTrue(vc.isRendererReloadNeededForTesting)
        vc.triggerManualReloadForTesting(completion: nil)
        XCTAssertFalse(vc.isRendererReloadNeededForTesting)
        pendingReply2?(.unconfirmedTimeout)
        let fallbacks2 = vc.currentAllNoticesForTesting().filter(\.isFallbackOverlay)
        XCTAssertEqual(fallbacks2.count, 1, "Same-file WebView rebuild must preserve in-flight feedback failure fallback")
        fallbacks2.first?.triggerCloseForTesting()

        // 3. Switching to a DIFFERENT file B must suppress stale delayed failure from file A!
        let gen3 = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "typst", "generation": gen3, "id": "3", "reason": "operationFailed"])
        var pendingReply3: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, completion in
            pendingReply3 = completion
        }
        vc.handleErrorFeedbackForTesting(["action": "inspect", "kind": "typst", "generation": gen3, "id": "3", "reason": "operationFailed"])
        XCTAssertNotNil(pendingReply3)

        let prepB = expectation(description: "prep B")
        vc.preparePreviewOfFile(at: fileB) { _ in prepB.fulfill() }
        wait(for: [prepB], timeout: 5.0)
        pendingReply3?(.failed)
        XCTAssertTrue(vc.currentAllNoticesForTesting().filter(\.isFallbackOverlay).isEmpty,
                      "Switching to a different file must suppress delayed failure fallback from prior file")
    }

    // MARK: - Q17-04: Failed navigation with synchronous reentrant prepare(B) preserves B's startup timer

    @MainActor
    func testQ17_04_FailedNavigationReentrantPreparePreservesReplacementStartupTimer() throws {
        let fileA = isolation.rootDirectory.appendingPathComponent("q17-04-a.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("q17-04-b.md")
        try "# Doc A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        _ = vc.view
        vc.handshakeTimeoutIntervalForTesting = 0.12

        let prepBExp = expectation(description: "prep B completed")
        // Block A's disk read so A's prepare completion is still pending when navigation fails.
        let releaseReadA = DispatchSemaphore(value: 0)
        defer { releaseReadA.signal() }
        var isFirstPrepare = true
        vc.prepareFileReaderForTesting = { url, limit, _ in
            if isFirstPrepare {
                isFirstPrepare = false
                _ = releaseReadA.wait(timeout: .now() + 5)
            }
            return try PreviewFileReader.read(url, limit: limit)
        }

        // Prepare A; inside A's completion synchronously prepare B!
        vc.preparePreviewOfFile(at: fileA) { _ in
            vc.preparePreviewOfFile(at: fileB) { _ in
                prepBExp.fulfill()
            }
        }
        // Fail A's provisional navigation -> invokes A's completion synchronously -> prepares B and arms B's timer.
        let webViewA = try XCTUnwrap(vc.webView)
        vc.webView(webViewA, didFailProvisionalNavigation: nil, withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))

        // Withhold B's WebView navigation callbacks (stop its load so handshake never arrives).
        vc.webView?.stopLoading()
        wait(for: [prepBExp], timeout: 5.0)

        // B's startup handshake timer MUST still fire and surface B's recovery notice!
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            vc.isRendererReloadNeededForTesting &&
            vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .renderer })
        }, "Replacement preview B must retain its startup handshake deadline after A's failed navigation")
    }

    // MARK: - Q17-05: Unstable oversized preview disables Open in App and routes inline recovery to Finder

    @MainActor
    func testQ17_05_UnstableOversizedPreviewDisablesCanOpenInHostAppAndRoutesRecoveryToFinder() throws {
        let bigURL = isolation.rootDirectory.appendingPathComponent("q17-05-big.md")
        try "# Unstable Huge\n![missing](missing.png)\n".write(to: bigURL, atomically: true, encoding: .utf8)

        let oversizedFile = isolation.rootDirectory.appendingPathComponent("q17-05-sparse.bin")
        FileManager.default.createFile(atPath: oversizedFile.path, contents: Data("x".utf8))
        let fh = try FileHandle(forWritingTo: oversizedFile)
        try fh.truncate(atOffset: UInt64(BoundedFileReader.documentLimit) + 8192)
        try fh.close()
        let bigRev = try PreviewFileReader.revision(at: oversizedFile)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        var capturedPreviewScript: String?
        vc.asyncScriptRunnerForTesting = { script, done in
            capturedPreviewScript = script
            done(.success(["status": ["status": "completed"]]))
        }
        var prepareAttempts = 0
        vc.prepareFileReaderForTesting = { _, _, _ in
            prepareAttempts += 1
            return PreviewFileReader.Snapshot(
                content: "# Unstable Huge\n![missing](missing.png)\n",
                isTruncated: true,
                revision: bigRev,
                changedDuringRead: false,
                observedPostReadSize: bigRev.size + 64
            )
        }
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in nil }
        var openAppCalls = 0
        var finderRevealCalls = 0
        vc.readingDocumentOpener = { _, cb in
            openAppCalls += 1
            cb(true)
        }
        vc.fileRevealer = { _ in
            finderRevealCalls += 1
        }

        let prepExp = expectation(description: "prep unstable oversized")
        vc.preparePreviewOfFile(at: bigURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertEqual(prepareAttempts, 1)
        XCTAssertTrue(waitUntil { capturedPreviewScript != nil })
        XCTAssertTrue(capturedPreviewScript?.contains("\"canOpenInHostApp\":false") == true,
                      "Unstable oversized preview must pass canOpenInHostApp:false to renderer")

        // Trigger inline image recovery -> must invoke Finder ONLY, zero host app launches!
        let gen = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "images", "generation": gen, "id": "1", "reason": "operationFailed"])
        vc.handleErrorFeedbackForTesting(["action": "recover", "kind": "images", "generation": gen, "id": "1"])
        XCTAssertEqual(finderRevealCalls, 1, "Inline recovery on unstable oversized file must reveal in Finder")
        XCTAssertEqual(openAppCalls, 0, "Inline recovery on unstable oversized file must NOT launch host app")

        // Also test unstable IN-RANGE observation that grows above 32 MiB before action-time recheck!
        let smallRev = try PreviewFileReader.revision(at: bigURL)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Unstable Growing\n",
                isTruncated: false,
                revision: smallRev,
                changedDuringRead: false,
                observedPostReadSize: smallRev.size + 64
            )
        }
        vc.readingLimitRecheckForTesting = { _ in UInt64(BoundedFileReader.documentLimit) + 4096 }
        let prep2 = expectation(description: "prep unstable in-range")
        vc.preparePreviewOfFile(at: bigURL) { _ in prep2.fulfill() }
        wait(for: [prep2], timeout: 5.0)
        let gen2 = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "images", "generation": gen2, "id": "2", "reason": "operationFailed"])
        vc.handleErrorFeedbackForTesting(["action": "recover", "kind": "images", "generation": gen2, "id": "2"])
        XCTAssertTrue(waitUntil { finderRevealCalls == 2 })
        XCTAssertEqual(openAppCalls, 0, "Action-time recheck catching growth above 32 MiB must route to Finder")
    }

    // MARK: - Q17-06: Tail append crossing 32 MiB preserves forward progress AND blocks Find host launch

    @MainActor
    func testQ17_06_TailAppendCrossing32MiBPreservesForwardProgressAndBlocksFindLaunch() throws {
        let logURL = isolation.rootDirectory.appendingPathComponent("q17-06-crossing.log")
        let nearLimit = BoundedFileReader.documentLimit - 256
        // Create sparse prefix with valid UTF-8 tail just below 32 MiB.
        FileManager.default.createFile(atPath: logURL.path, contents: Data())
        let fh = try FileHandle(forWritingTo: logURL)
        let chunk = Data(repeating: 0x61, count: 1024 * 1024)
        var written = 0
        while written + chunk.count <= nearLimit - 1024 {
            try fh.write(contentsOf: chunk)
            written += chunk.count
        }
        let padCount = max(0, nearLimit - written - 16)
        try fh.write(contentsOf: Data(repeating: 0x62, count: padCount))
        try fh.write(contentsOf: Data("\nBeforeCrossLine\n".utf8))
        try fh.close()

        // Confirm readTail observes post-read crossing while keeping opening revision for forward progress.
        let tailSnap = try PreviewFileReader.readTail(
            logURL,
            window: 16384,
            beforeFinalTailSeekForTesting: {
                if let w = try? FileHandle(forWritingTo: logURL) {
                    _ = try? w.seekToEnd()
                    try? w.write(contentsOf: Data(repeating: 0x63, count: 1024))
                    try? w.write(contentsOf: Data("\nAfterCrossLine\n".utf8))
                    try? w.close()
                }
            }
        )
        XCTAssertFalse(tailSnap.changedDuringRead)
        XCTAssertLessThanOrEqual(tailSnap.revision.size, UInt64(BoundedFileReader.documentLimit))
        XCTAssertGreaterThan(tailSnap.observedPostReadSize ?? 0, UInt64(BoundedFileReader.documentLimit))

        // Feed the crossing tail read through Follow mode: pressing Find right after MUST NOT launch host,
        // and the next tail read MUST still render the appended bytes ("AfterCrossLine")!
        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { _, done in
            done(["paused": false, "selected": false, "copying": false], nil)
        }
        let prepExp = expectation(description: "prep")
        vc.prepareFileReaderForTesting = { _, _, _ in tailSnap }
        vc.preparePreviewOfFile(at: logURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.markCommittedVisibleRenderForTesting()

        // First Follow tail read returns `tailSnap` (opening rev <= 32 MiB, observedPostReadSize > 32 MiB);
        // subsequent tail reads use the real PreviewFileReader.readTail so appended bytes render!
        var servedCrossingSnap = false
        vc.reloadFileReaderForTesting = { url, limit, onlyIfChanged, prevRev, prevTail, following, rejectSymlink, shouldCancel in
            if !servedCrossingSnap {
                servedCrossingSnap = true
                return tailSnap
            }
            if onlyIfChanged {
                let currentRev = try PreviewFileReader.revision(at: url, rejectSymlink: rejectSymlink)
                if currentRev == prevRev { return nil }
            }
            return try PreviewFileReader.readTail(url, window: limit, previous: prevTail, rejectSymlink: rejectSymlink, shouldCancel: shouldCancel)
        }
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { servedCrossingSnap && vc.isFollowEnabledForTesting && vc.pendingMarkdown?.contains("BeforeCrossLine") == true })

        var hostSearchLaunches = 0
        vc.searchDocumentOpener = { _, cb in
            hostSearchLaunches += 1
            cb(true)
        }
        // Press Find immediately after the crossing tail read (before next poll) -> recheck sees >32 MiB and resolves locally!
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil {
            vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .search }) &&
            vc.pendingMarkdown?.contains("AfterCrossLine") == true
        })
        XCTAssertEqual(hostSearchLaunches, 0, "Find after observed >32 MiB tail append must NEVER launch host app")
        XCTAssertTrue(vc.pendingMarkdown?.contains("AfterCrossLine") == true,
                      "Next tail read must still make forward progress and render the appended bytes")
    }

    // MARK: - Q17-07: Reversed diagram failure callbacks keep newer diagram B's Copy PNG recovery on top

    @MainActor
    func testQ17_07_OlderDiagramFailureDoesNotReplaceNewerDiagramCopyPNGAction() {
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let webView = WKWebView(frame: hostView.bounds)
        let pb = NSPasteboard(name: NSPasteboard.Name("com.flux.r17.q17-07.\(UUID().uuidString)"))
        let service = DiagramExportService()
        var rasterizedSVGs: [String] = []
        service.rasterizeOverride = { svg, completion in
            rasterizedSVGs.append(svg)
            completion(.success(Data([0x89, 0x50, 0x4E, 0x47])))
            return nil
        }
        let bridge = DiagramExportBridge(service: service, pasteboard: pb)
        let gen = UUID().uuidString
        let fileURL = isolation.rootDirectory.appendingPathComponent("diagrams.md")

        var capturedCallbacks: [((SearchLaunchOutcome) -> Void)] = []
        bridge.openForReadingWithOutcome = { _, cb in
            capturedCallbacks.append(cb)
        }

        let svgA = "<svg xmlns=\"http://www.w3.org/2000/svg\" id=\"A\" width=\"120\" height=\"80\" viewBox=\"0 0 120 80\"></svg>"
        let svgB = "<svg xmlns=\"http://www.w3.org/2000/svg\" id=\"B\" width=\"120\" height=\"80\" viewBox=\"0 0 120 80\"></svg>"
        bridge.handleRequest(
            DiagramExportRequest(id: "1", generation: gen, action: "png", svg: svgA),
            webView: webView, generation: gen, fileURL: fileURL, quickLook: true,
            canOpenInHostApp: true, noticeHostView: hostView, isCurrent: { true }, reload: {}
        )
        bridge.handleRequest(
            DiagramExportRequest(id: "2", generation: gen, action: "png", svg: svgB),
            webView: webView, generation: gen, fileURL: fileURL, quickLook: true,
            canOpenInHostApp: true, noticeHostView: hostView, isCurrent: { true }, reload: {}
        )
        XCTAssertEqual(capturedCallbacks.count, 2)

        // B fails FIRST, then A fails LATER!
        capturedCallbacks[1](.failed)
        capturedCallbacks[0](.failed)

        let visibleNotice = hostView.subviews.compactMap({ $0 as? IncidentNotice }).first(where: { !$0.isHidden })
        XCTAssertNotNil(visibleNotice)
        visibleNotice?.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !rasterizedSVGs.isEmpty })
        XCTAssertEqual(rasterizedSVGs, [svgB], "Visible Copy PNG recovery must target newer diagram B, not stale diagram A")
    }

    // MARK: - Q17-08: Stalled image A does not starve healthy image B in the same generation

    func testQ17_08_StalledImageDoesNotBlockHealthyImageInSameGeneration() throws {
        let imgA = isolation.rootDirectory.appendingPathComponent("stalled-a.png")
        let imgB = isolation.rootDirectory.appendingPathComponent("healthy-b.png")
        let pngA = Data([0x89, 0x50, 0x4E, 0x47, 0x0A, 0x0A])
        let pngB = Data([0x89, 0x50, 0x4E, 0x47, 0x0B, 0x0B])
        try pngA.write(to: imgA)
        try pngB.write(to: imgB)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = isolation.rootDirectory
        handler.allowedFileURLs = [imgA, imgB]
        let webView = WKWebView(frame: .zero)

        let aEntered = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }

        handler.readResourceOverride = { resource, _, _ in
            if resource.canonicalURL.lastPathComponent == "stalled-a.png" {
                aEntered.signal()
                _ = releaseA.wait(timeout: .now() + 5)
                return pngA
            }
            return pngB
        }

        let taskA = R17MockSchemeTask(url: URL(string: "local-md://\(imgA.path)")!)
        let taskB = R17MockSchemeTask(url: URL(string: "local-md://\(imgB.path)")!)
        handler.webView(webView, start: taskA)
        XCTAssertEqual(aEntered.wait(timeout: .now() + 3), .success)

        // Start healthy B while A is STILL blocked in the SAME generation!
        handler.webView(webView, start: taskB)
        XCTAssertTrue(waitUntil(timeout: 3.0) { taskB.finished },
                      "Healthy image B must finish BEFORE stalled image A is released")
        XCTAssertNil(taskB.failedError)
        XCTAssertEqual(taskB.receivedData, pngB)

        // Now release A and confirm A completes cleanly as well.
        releaseA.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { taskA.finished })
        XCTAssertEqual(taskA.receivedData, pngA)
    }

    // MARK: - Q17-09: Source feedback preserves .head for truncated prefix and .full for unsliced file

    @MainActor
    func testQ17_09_SourceFeedbackPreservesWindowScopeInRealRecordAndReviewTransfer() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let truncatedURL = isolation.rootDirectory.appendingPathComponent("q17-09-truncated.md")
        try "# Prefix\n".write(to: truncatedURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        var capturedTransfers: [IncidentDocumentTransfer] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, completion in
            if transport == .hostDocumentReview,
               let transfer = IncidentDocumentTransfer.decode(data) {
                capturedTransfers.append(transfer)
            }
            completion(.confirmed)
        }

        // 1. Truncated >2 MiB Markdown file switched to Source (forced branch).
        let bigRev = try PreviewFileReader.revision(at: truncatedURL)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Truncated Source Prefix\n",
                isTruncated: true,
                revision: bigRev,
                changedDuringRead: false
            )
        }
        let prep1 = expectation(description: "prep truncated")
        vc.preparePreviewOfFile(at: truncatedURL) { _ in prep1.fulfill() }
        wait(for: [prep1], timeout: 5.0)
        vc.toggleViewModeForTesting()
        let srcGen1 = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "source", "generation": srcGen1, "id": "1", "reason": "operationFailed"])
        vc.handleErrorFeedbackForTesting(["action": "inspect", "kind": "source", "generation": srcGen1, "id": "1", "reason": "operationFailed"])
        XCTAssertEqual(capturedTransfers.last?.windowScope, .head, "Truncated Source view must transfer .head window scope")

        // 2. Unsliced small Markdown file switched to Source.
        let smallURL = isolation.rootDirectory.appendingPathComponent("q17-09-full.md")
        try "# Full File\n".write(to: smallURL, atomically: true, encoding: .utf8)
        let smallRev = try PreviewFileReader.revision(at: smallURL)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Full File\n",
                isTruncated: false,
                revision: smallRev,
                changedDuringRead: false
            )
        }
        let prep2 = expectation(description: "prep full")
        vc.preparePreviewOfFile(at: smallURL) { _ in prep2.fulfill() }
        wait(for: [prep2], timeout: 5.0)
        vc.triggerSourceRenderForTesting()
        let srcGen2 = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "source", "generation": srcGen2, "id": "2", "reason": "operationFailed"])
        vc.handleErrorFeedbackForTesting(["action": "inspect", "kind": "source", "generation": srcGen2, "id": "2", "reason": "operationFailed"])
        XCTAssertEqual(capturedTransfers.last?.windowScope, .full, "Unsliced Source view must transfer .full window scope")
    }

    // MARK: - Q17-10: Staging, reloading, and restoring pending feedback job preserves format & excerpt metadata (plus legacy fallback)

    @MainActor
    func testQ17_10_PendingFeedbackJobRoundTripPreservesExcerptScopeFormatAndHandlesLegacyJobs() throws {
        let uploadDir = isolation.rootDirectory.appendingPathComponent("q17-10-uploads", isDirectory: true)
        let prevOverride = FeedbackAttachmentJob.directoryOverride
        FeedbackAttachmentJob.directoryOverride = uploadDir
        defer { FeedbackAttachmentJob.directoryOverride = prevOverride }

        // 1. Stage a tail Mermaid excerpt -> reload metadata -> draft() -> IncidentReportWindow & repackaged manifest preserve all fields!
        let tailIncident = ErrorFeedback.capture(.mermaid, stage: "render")
        let draft = IncidentDraft(tailIncident)
        draft.includeDocument = true
        draft.materialContext = FeedbackMaterialContext(
            document: "graph TD\nA-->B\n",
            sample: nil,
            originalURL: nil,
            provenance: "captured-quicklook-render-input",
            displayName: "diagram.mmd",
            startLineOffset: 42,
            mode: "document",
            sourceFormat: .mermaid,
            windowScope: .tail,
            startLineUnknown: false
        )
        let tempZip = try draft.prepareDocumentAttachment()
        defer { IncidentDraft.retireTemporaryAttachment(at: tempZip) }
        let staged = try FeedbackAttachmentJob.prepare(draft, zip: tempZip, expectedZipSHA256: draft.attachmentZipSHA256)

        let reloadedMeta = try XCTUnwrap(FeedbackAttachmentJob.allMetadata().first(where: { $0.id == staged.id }))
        XCTAssertEqual(reloadedMeta.sourceFormat, .mermaid)
        XCTAssertEqual(reloadedMeta.windowScope, .tail)
        XCTAssertEqual(reloadedMeta.startLineOffset, 42)
        XCTAssertEqual(reloadedMeta.startLineUnknown, false)

        let restoredDraft = reloadedMeta.draft()
        XCTAssertEqual(restoredDraft.materialContext?.sourceFormat, .mermaid)
        XCTAssertEqual(restoredDraft.materialContext?.windowScope, .tail)
        XCTAssertEqual(restoredDraft.materialContext?.startLineOffset, 42)
        XCTAssertEqual(restoredDraft.materialContext?.startLineUnknown, false)

        let reportWindow = IncidentReportWindow(draft: restoredDraft)
        defer { reportWindow.window?.close() }
        XCTAssertEqual(
            reportWindow.includeDocumentTitleForTesting,
            ErrorFeedback.text("Include captured preview excerpt (end)")
        )

        let rebuiltPkg = try FeedbackReproduction.prepare(
            source: restoredDraft.materialContext?.document ?? "",
            mode: "document",
            diagnostics: "diag",
            incident: tailIncident.id,
            sourceFormat: restoredDraft.materialContext?.sourceFormat,
            windowScope: restoredDraft.materialContext?.windowScope ?? .unknown,
            startLineOffset: restoredDraft.materialContext?.startLineOffset ?? 0,
            startLineUnknown: restoredDraft.materialContext?.startLineUnknown ?? false
        )
        XCTAssertTrue(rebuiltPkg.entries.contains(where: { $0.name == "document.mmd" }))
        let manifestData = try XCTUnwrap(rebuiltPkg.entries.first(where: { $0.name == "manifest.json" })?.data)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        XCTAssertEqual(manifest["sourceFormat"] as? String, "mermaid")
        XCTAssertEqual(manifest["windowScope"] as? String, "tail")
        XCTAssertEqual(manifest["startLineOffset"] as? Int, 42)

        // 2. Legacy job JSON missing new optional keys -> infers format from displayName (.tsv) and uses honest generic unknown label!
        let legacyIncident = ErrorFeedback.capture(.renderer, stage: "render")
        let legacyKey = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        let legacyJob = FeedbackAttachmentJob(
            incident: legacyIncident,
            notes: "",
            includeDiagnostics: true,
            document: "a\tb\n1\t2\n",
            displayName: "table.tsv",
            fingerprint: "fp",
            key: legacyKey
        )
        let legacyDraft = legacyJob.draft()
        XCTAssertEqual(legacyDraft.materialContext?.sourceFormat, .tsv)
        XCTAssertEqual(legacyDraft.materialContext?.windowScope, .unknown)
        XCTAssertEqual(legacyDraft.materialContext?.startLineUnknown, true)
        let legacyWindow = IncidentReportWindow(draft: legacyDraft)
        defer { legacyWindow.window?.close() }
        XCTAssertEqual(
            legacyWindow.includeDocumentTitleForTesting,
            ErrorFeedback.text("Include captured file content")
        )
    }

    // MARK: - Q17-11: Unanswered broker launch expires its lease, bounds waiters, and ignores late settlement

    func testQ17_11_BrokerInFlightLeaseExpiryRetiresWaitersAndIgnoresLateCallback() {
        let coordinator = FeedbackHandoffBrokerCoordinator(ttl: 300, inFlightLeaseTimeout: 0.12)
        let opID = UUID()
        var performCalls = 0
        var lateSettle: ((Bool) -> Void)?
        var replies: [Bool] = []

        coordinator.dispatch(operationID: opID, reply: { replies.append($0) }) { settle in
            performCalls += 1
            lateSettle = settle
        }
        // Retry while first launch is still in-flight -> coalesces.
        coordinator.dispatch(operationID: opID, reply: { replies.append($0) }) { settle in
            performCalls += 1
            settle(true)
        }
        XCTAssertEqual(performCalls, 1)
        XCTAssertEqual(coordinator.retainedWaiterCountForTesting, 2)

        // Wait past lease timeout -> both waiters settle false, waiter retention drops to 0!
        XCTAssertTrue(waitUntil(timeout: 2.0) { replies.count == 2 })
        XCTAssertEqual(replies, [false, false])
        XCTAssertEqual(coordinator.retainedWaiterCountForTesting, 0)

        // Retry with the same opID after expiry gets explicit false without relaunching automatically!
        var retryReply: Bool?
        coordinator.dispatch(operationID: opID, reply: { retryReply = $0 }) { settle in
            performCalls += 1
            settle(true)
        }
        XCTAssertEqual(retryReply, false)
        XCTAssertEqual(performCalls, 1, "Expired unconfirmed opID must not auto-relaunch")

        // Late callback from retired attempt is ignored and does not trigger duplicate replies.
        lateSettle?(true)
        XCTAssertEqual(replies.count, 2)
    }

    // MARK: - Q17-12: Stalled tracking marker persistence never blocks unrelated broker Search launch

    func testQ17_12_StalledDirectRegistrationPersistenceDoesNotBlockUnrelatedSearchLaunch() throws {
        let launcher = DirectFeedbackIssueLauncher(
            coordinator: FeedbackHandoffBrokerCoordinator(ttl: 300),
            registrationIOQueue: DispatchQueue(label: "com.flux.r17.q17-12.io")
        )
        let lock = NSLock()
        var writerStarted = false
        let releaseWriters = DispatchSemaphore(value: 0)
        defer {
            releaseWriters.signal()
            releaseWriters.signal()
        }

        let makeReqData: () throws -> Data = {
            var req = IncidentFeedbackRequest(
                incident: ErrorFeedback.capture(.mermaid, stage: "render"),
                includeDiagnostics: true,
                notes: ""
            )
            req.trackReplies = true
            return try JSONEncoder().encode(req)
        }

        let reply1 = expectation(description: "direct 1 replied")
        let reply2 = expectation(description: "direct 2 replied")
        launcher.launch(
            requestData: try makeReqData(),
            opener: { _ in true },
            persistMarker: { _ in
                lock.lock(); writerStarted = true; lock.unlock()
                _ = releaseWriters.wait(timeout: .now() + 5)
                return true
            },
            reply: { ok in
                XCTAssertTrue(ok)
                reply1.fulfill()
            }
        )
        launcher.launch(
            requestData: try makeReqData(),
            opener: { _ in true },
            persistMarker: { _ in
                _ = releaseWriters.wait(timeout: .now() + 5)
                return true
            },
            reply: { ok in
                XCTAssertTrue(ok)
                reply2.fulfill()
            }
        )

        // Pump main RunLoop until the background marker writer is actively blocked, then confirm
        // BOTH direct replies AND an independent main-queue Search run BEFORE releasing either writer!
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            lock.lock(); defer { lock.unlock() }; return writerStarted
        })
        let searchExecuted = expectation(description: "unrelated main-queue search executed while marker I/O stalled")
        DispatchQueue.main.async {
            searchExecuted.fulfill()
        }
        wait(for: [reply1, reply2, searchExecuted], timeout: 2.0)
        releaseWriters.signal()
        releaseWriters.signal()
    }

    // MARK: - Q17-13: Renaming at recent-document limit preserves displaced tail on confirmed move

    func testQ17_13_RenameAtRecentLimitBackfillsDisplacedTailOnlyForValidMove() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q17-13-recents", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let urlA = dir.appendingPathComponent("A.md")
        let urlB = dir.appendingPathComponent("B.md")
        let urlC = dir.appendingPathComponent("C.md")
        let urlD = dir.appendingPathComponent("D.md")
        for u in [urlA, urlB, urlC, urlD] {
            try "# \(u.lastPathComponent)\n".write(to: u, atomically: true, encoding: .utf8)
        }

        let makeStore: () -> (RecentDocumentHistory, () -> Void) = {
            let suite = "com.flux.r17.q17-13.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            let store = RecentDocumentHistory(
                defaults: defaults,
                limit: 2
            )
            return (store, { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) })
        }

        // 1. Confirmed move with limit=2: [A, C] -> rename A to B -> must become [B, C]!
        let (storeMove, cleanMove) = makeStore()
        defer { cleanMove() }
        storeMove.record(urlC)
        storeMove.record(urlA)
        XCTAssertEqual(storeMove.urls.map(\.lastPathComponent), ["A.md", "C.md"])

        let releaseClassifier = DispatchSemaphore(value: 0)
        defer { releaseClassifier.signal() }
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            _ = releaseClassifier.wait(timeout: .now() + 5)
            return true
        }
        storeMove.recordMountedDocumentURLChange(from: urlA, to: urlB)
        releaseClassifier.signal()
        XCTAssertTrue(waitUntil {
            storeMove.urls.map(\.lastPathComponent) == ["B.md", "C.md"]
        }, "Confirmed move at capacity must backfill displaced tail C -> [B, C]")

        // 2. Save As (classifier returns false): keeps [B, A], does NOT backfill C.
        let (storeSaveAs, cleanSaveAs) = makeStore()
        defer { cleanSaveAs() }
        storeSaveAs.record(urlC)
        storeSaveAs.record(urlA)
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in false }
        storeSaveAs.recordMountedDocumentURLChange(from: urlA, to: urlB)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(storeSaveAs.urls.map(\.lastPathComponent), ["B.md", "A.md"])

        // 3. Intervening open D before move finishes: [D, B] already fills limit=2 -> must NOT evict D for C!
        let (storeIntervening, cleanIntervening) = makeStore()
        defer { cleanIntervening() }
        storeIntervening.record(urlC)
        storeIntervening.record(urlA)
        let entered3 = DispatchSemaphore(value: 0)
        let release3 = DispatchSemaphore(value: 0)
        defer { release3.signal() }
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            entered3.signal()
            _ = release3.wait(timeout: .now() + 5)
            return true
        }
        storeIntervening.recordMountedDocumentURLChange(from: urlA, to: urlB)
        XCTAssertEqual(entered3.wait(timeout: .now() + 3), .success)
        storeIntervening.record(urlD)
        release3.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(storeIntervening.urls.map(\.lastPathComponent), ["D.md", "B.md"])

        // 4. Clear Menu before move finishes: remains empty, must NOT resurrect C!
        let (storeClear, cleanClear) = makeStore()
        defer { cleanClear() }
        storeClear.record(urlC)
        storeClear.record(urlA)
        let entered4 = DispatchSemaphore(value: 0)
        let release4 = DispatchSemaphore(value: 0)
        defer { release4.signal() }
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            entered4.signal()
            _ = release4.wait(timeout: .now() + 5)
            return true
        }
        storeClear.recordMountedDocumentURLChange(from: urlA, to: urlB)
        XCTAssertEqual(entered4.wait(timeout: .now() + 3), .success)
        storeClear.clear()
        release4.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(storeClear.urls.isEmpty, "Clear Menu must prevent stale backfill")
    }

    // MARK: - Q17-14: Same-file language switch refreshes mounted recovery notices in-place

    @MainActor
    func testQ17_14_SameFileLanguageChangeRefreshesMountedNoticeControlsAndLayoutDirection() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let fileURL = isolation.rootDirectory.appendingPathComponent("q17-14.md")
        try "# Short Doc\n[rel](other.md)\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        var openCalls = 0
        vc.readingDocumentOpener = { _, cb in
            openCalls += 1
            cb(true)
        }

        let prepExp = expectation(description: "prep English")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)

        // Click relative link in English to mount native link notice.
        vc.triggerLinkClickForTesting("other.md")
        let notice = try XCTUnwrap(vc.currentAllNoticesForTesting().first(where: { $0.failureKind == .link }))
        let enTitle = notice.primaryRecoveryTitleForTesting
        let enHelp = notice.feedbackControlHelpForTesting.reportA11yHelp
        XCTAssertEqual(enTitle, "Open in FluxMarkdown")

        // Switch host language preference to Arabic and reload the SAME document!
        vc.appearancePreferences.uiLanguage = "ar"
        let reloadExp = expectation(description: "reload in Arabic")
        vc.triggerManualReloadForTesting { _ in reloadExp.fulfill() }
        wait(for: [reloadExp], timeout: 5.0)

        let arNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first(where: { $0.failureKind == .link }))
        XCTAssertTrue(arNotice === notice, "Existing unresolved link notice must remain mounted in place")
        XCTAssertEqual(arNotice.userInterfaceLayoutDirection, .rightToLeft)
        XCTAssertNotEqual(arNotice.primaryRecoveryTitleForTesting, enTitle, "Recovery button title must refresh to Arabic")
        XCTAssertNotEqual(arNotice.feedbackControlHelpForTesting.reportA11yHelp, enHelp, "Accessibility help must refresh to Arabic")

        // Verify the refreshed control remains functional!
        arNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(openCalls, 1)
    }

    // MARK: - Q17-18: Delayed Find success does not dismiss an unrelated newer link toast

    @MainActor
    func testQ17_18_DelayedFindSuccessDoesNotDismissNewerLinkToast() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q17-18.md")
        try "# Doc\n[rel](other.md)\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        let prepExp = expectation(description: "prep")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)

        var pendingFindReply: ((Bool) -> Void)?
        vc.searchDocumentOpener = { _, cb in
            pendingFindReply = cb
        }

        // Start Find handoff (pending).
        vc.triggerSearchRequestForTesting()
        XCTAssertNotNil(pendingFindReply)

        // While Find is pending, user clicks an unsupported local link -> mounts link toast.
        vc.triggerLinkClickForTesting("other.md")
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            vc.lastToastHintForTesting?.contains("Open in FluxMarkdown") == true
        })
        let linkHint = vc.lastToastHintForTesting

        // Now delayed Find succeeds -> MUST NOT dismiss the newer unrelated link toast!
        pendingFindReply?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(vc.lastToastHintForTesting, linkHint, "Delayed Find success must not dismiss an unrelated newer link toast")
    }
}
