import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R14BlockedTelemetryProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _requestCount = 0
    static var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _requestCount
    }
    static func reset() {
        lock.lock(); _requestCount = 0; lock.unlock()
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self._requestCount += 1; Self.lock.unlock()
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }
    override func stopLoading() {}
}

final class Round14SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r14-shared")
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        SafePasteboard.writerOverride = nil
        R14BlockedTelemetryProtocol.reset()
    }

    override func tearDown() {
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        SafePasteboard.writerOverride = nil
        R14BlockedTelemetryProtocol.reset()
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
        let suite = "com.markdownquicklook.r14.\(UUID().uuidString)"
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

    private func makeRevision(size: UInt64, sec: Int = 1000, ino: ino_t = 42) -> PreviewFileRevision {
        PreviewFileRevision.syntheticForTesting(size: size, modifiedSec: sec, inode: ino)
    }

    private func makeFindEvent() -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "f",
            charactersIgnoringModifiers: "f",
            isARepeat: false,
            keyCode: 3
        )!
    }

    // MARK: - Q14-01: Early Find during unstable 40 MiB prepare still submits first render once stable

    @MainActor
    func testQ14_01_EarlyFindOnUnstableOversizedPrepareStillRendersStableHeadWithoutLaunchingHost() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q14-01-growing.md")
        try "# Growing Head\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        let headPrefix = "# Growing Oversized Document\nBody content"
        let size40MB: UInt64 = 40 * 1024 * 1024
        var prepareCalls = 0
        vc.prepareFileReaderForTesting = { _, _, _ in
            prepareCalls += 1
            let rev = self.makeRevision(size: size40MB + UInt64(prepareCalls * 1024), sec: 1000 + prepareCalls)
            return PreviewFileReader.Snapshot(
                content: headPrefix,
                isTruncated: true,
                revision: rev,
                changedDuringRead: true
            )
        }
        var reloadCalls = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            reloadCalls += 1
            let rev = self.makeRevision(size: size40MB + 4096, sec: 1005)
            return PreviewFileReader.Snapshot(
                content: headPrefix,
                isTruncated: true,
                revision: rev,
                changedDuringRead: false
            )
        }
        var renderSubmissions = 0
        vc.asyncScriptRunnerForTesting = { _, cb in
            renderSubmissions += 1
            cb(.success(["status": ["status": "completed"]]))
        }
        var hostSearchLaunches = 0
        vc.searchDocumentOpener = { _, cb in
            hostSearchLaunches += 1
            cb(true)
        }

        let prepared = expectation(description: "prepare completed")
        vc.preparePreviewOfFile(at: file) { err in
            XCTAssertNil(err)
            prepared.fulfill()
        }
        // Press Cmd+F while initial preparation is in flight.
        XCTAssertTrue(vc.performKeyEquivalent(with: makeFindEvent()))
        wait(for: [prepared], timeout: 5.0)

        XCTAssertTrue(waitUntil(timeout: 5.0) { renderSubmissions == 1 && vc.webView?.isHidden == false })
        XCTAssertEqual(prepareCalls, 3)
        XCTAssertGreaterThanOrEqual(reloadCalls, 1)
        XCTAssertEqual(renderSubmissions, 1, "Stable reread with matching prefix must still submit the initial render once")
        XCTAssertEqual(vc.webView?.isHidden, false, "WebView must become visible after stable first render")
        XCTAssertEqual(hostSearchLaunches, 0, "40 MiB file must resolve Find locally without launching host app")
        vc.viewWillDisappear()
    }

    // MARK: - Q14-02: Find while size is unsettled (changedDuringRead) holds pending & rechecks instead of launching host

    @MainActor
    func testQ14_02_FindDuringUnsettledOversizedPollAndRenderCompletionNeverLaunchesHost() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q14-02-oversized.md")
        try "# Big\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        let size40MB: UInt64 = 40 * 1024 * 1024
        let stableRev = makeRevision(size: size40MB, sec: 100)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Big v1\n", isTruncated: true, revision: stableRev, changedDuringRead: false)
        }
        var pendingRenderCallback: ((Result<Any, Error>) -> Void)?
        vc.asyncScriptRunnerForTesting = { _, cb in
            pendingRenderCallback = cb
        }
        var hostSearchLaunches = 0
        vc.searchDocumentOpener = { _, cb in
            hostSearchLaunches += 1
            cb(true)
        }

        let prepared = expectation(description: "initial prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepared.fulfill() }
        wait(for: [prepared], timeout: 5.0)
        XCTAssertTrue(waitUntil { pendingRenderCallback != nil })
        pendingRenderCallback?(.success(["status": ["status": "completed"]]))
        pendingRenderCallback = nil
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Poll 1 observes changedDuringRead = true on the 40 MiB file, starting a render while unstable.
        var reloadCall = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            reloadCall += 1
            if reloadCall == 1 {
                return PreviewFileReader.Snapshot(
                    content: "# Big v2\n",
                    isTruncated: true,
                    revision: self.makeRevision(size: size40MB + 2048, sec: 101),
                    changedDuringRead: true
                )
            }
            // Subsequent bounded rechecks stabilize at 40 MiB.
            return PreviewFileReader.Snapshot(
                content: "# Big v2\n",
                isTruncated: true,
                revision: self.makeRevision(size: size40MB + 4096, sec: 102),
                changedDuringRead: false
            )
        }
        vc.triggerPollUnchangedCheckForTesting()
        XCTAssertTrue(waitUntil { pendingRenderCallback != nil })

        // Press Cmd+F while size is unsettled AND finish the render while changedDuringRead was true!
        XCTAssertTrue(vc.performKeyEquivalent(with: makeFindEvent()))
        pendingRenderCallback?(.success(["status": ["status": "completed"]]))
        pendingRenderCallback = nil

        XCTAssertTrue(waitUntil(timeout: 3.0) { reloadCall >= 2 })
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(hostSearchLaunches, 0, "Direct Cmd+F and render completion during unsettled size must NEVER launch host app")
        let searchNotices = vc.view.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .search }
        XCTAssertEqual(searchNotices.count, 1, "Oversized Find must resolve locally with a search notice")
        vc.viewWillDisappear()
    }

    // MARK: - Q14-03: Unchanged metadata poll must not dismiss an unresolved forced content-read failure

    @MainActor
    func testQ14_03_UnchangedMetadataPollKeepsReloadFailureUntilContentReadSucceeds() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q14-03.md")
        try "# Head\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        let rev = makeRevision(size: 16, sec: 200)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Head\n", isTruncated: false, revision: rev, changedDuringRead: false)
        }
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }

        let prepared = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepared.fulfill() }
        wait(for: [prepared], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting && vc.webView?.isHidden == false })

        // Step 1: Manual reload fails reading data (EIO).
        var mode = "fail"
        vc.reloadFileReaderForTesting = { _, _, onlyIfChanged, _, _, _, _, _ in
            switch mode {
            case "fail":
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            case "unchanged":
                return onlyIfChanged ? nil : PreviewFileReader.Snapshot(content: "# Head\n", isTruncated: false, revision: rev)
            default:
                return PreviewFileReader.Snapshot(content: "# Head\n", isTruncated: false, revision: rev)
            }
        }
        var manualOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { manualOutcome = $0 }
        XCTAssertTrue(waitUntil { manualOutcome == .failed })
        XCTAssertTrue(vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .reload })

        // Step 2: Unchanged metadata poll returns nil -> MUST keep the .reload notice intact!
        mode = "unchanged"
        var pollOutcome: QuickLookReloadOutcome?
        vc.triggerPollUnchangedCheckForTesting { pollOutcome = $0 }
        XCTAssertTrue(waitUntil { pollOutcome == .succeeded })
        XCTAssertTrue(
            vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .reload },
            "Metadata-only unchanged poll must NOT dismiss an unresolved content-read failure"
        )

        // Step 3: Next scheduled poll performs bounded content retry (onlyIfChanged: false) -> succeeds and clears notice!
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            !vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .reload }
        }, "Actual successful content read must clear the unresolved reload failure")
        vc.viewWillDisappear()
    }

    // MARK: - Q14-04: Repeated reload timeouts hold physical slot and bound simultaneous blocked reads

    @MainActor
    func testQ14_04_StalledReloadBoundsPhysicalConcurrencyAndKeepsCapacityForOtherDocument() throws {
        let stalledFile = isolation.rootDirectory.appendingPathComponent("q14-04-stalled.md")
        let healthyFile = isolation.rootDirectory.appendingPathComponent("q14-04-healthy.md")
        try "# Stalled\n".write(to: stalledFile, atomically: true, encoding: .utf8)
        try "# Healthy\n".write(to: healthyFile, atomically: true, encoding: .utf8)

        let tracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 4, maxPerPathSlots: 1)

        let vcA = makeIsolatedController()
        vcA.physicalReloadTracker = tracker
        _ = vcA.view
        vcA.webView?.stopLoading()
        vcA.setWebViewLoadedForTesting(true)
        vcA.fileReadTimeoutIntervalForTesting = 0.08
        let revA = makeRevision(size: 10, sec: 300, ino: 101)
        vcA.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Stalled\n", isTruncated: false, revision: revA)
        }
        vcA.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        let prepA = expectation(description: "prep A")
        vcA.preparePreviewOfFile(at: stalledFile) { _ in prepA.fulfill() }
        wait(for: [prepA], timeout: 5.0)
        XCTAssertTrue(waitUntil { vcA.hasCommittedUsableRenderForTesting })

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var currentConcurrent = 0
        var maxConcurrent = 0
        var totalStalledCalls = 0
        var shouldBlock = true
        vcA.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            lock.lock()
            totalStalledCalls += 1
            currentConcurrent += 1
            maxConcurrent = max(maxConcurrent, currentConcurrent)
            let blocking = shouldBlock
            lock.unlock()
            defer {
                lock.lock()
                currentConcurrent -= 1
                lock.unlock()
            }
            if blocking {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            }
            return PreviewFileReader.Snapshot(content: "# Recovered\n", isTruncated: false, revision: self.makeRevision(size: 12, sec: 301, ino: 101))
        }

        // Trigger initial stalled reload and wait past multiple shortened deadlines + repeated polls.
        var firstOutcome: QuickLookReloadOutcome?
        vcA.triggerManualReloadForTesting { firstOutcome = $0 }
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(waitUntil(timeout: 3.0) { firstOutcome == .failed })

        // Fire 5 more poll ticks while the physical worker is STILL blocked!
        for _ in 0..<5 {
            vcA.triggerFollowPollTickForTesting()
            _ = waitUntil(timeout: 0.05) { false }
        }
        lock.lock()
        let observedMax = maxConcurrent
        let observedCalls = totalStalledCalls
        lock.unlock()
        XCTAssertEqual(observedMax, 1, "Stalled file must never accumulate more than 1 simultaneous physical reload read")
        XCTAssertEqual(observedCalls, 1, "Repeated ticks while physically blocked must coalesce instead of spawning workers")
        XCTAssertEqual(tracker.totalActiveCount, 1)

        // Meanwhile, an unrelated document B on another controller must read immediately!
        let vcB = makeIsolatedController()
        vcB.physicalReloadTracker = tracker
        _ = vcB.view
        vcB.webView?.stopLoading()
        vcB.setWebViewLoadedForTesting(true)
        let revB = makeRevision(size: 10, sec: 400, ino: 202)
        vcB.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Healthy\n", isTruncated: false, revision: revB)
        }
        vcB.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(content: "# Healthy v2\n", isTruncated: false, revision: self.makeRevision(size: 13, sec: 401, ino: 202))
        }
        vcB.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        let prepB = expectation(description: "prep B")
        vcB.preparePreviewOfFile(at: healthyFile) { _ in prepB.fulfill() }
        wait(for: [prepB], timeout: 5.0)
        var outcomeB: QuickLookReloadOutcome?
        vcB.triggerManualReloadForTesting { outcomeB = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { outcomeB == .succeeded }, "Unrelated document must retain capacity while A is stalled")

        // Release blocked worker on A -> coalesced recovery read succeeds and releases all slots!
        lock.lock(); shouldBlock = false; lock.unlock()
        release.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { vcA.pendingMarkdown == "# Recovered\n" && tracker.totalActiveCount == 0 })
        vcA.viewWillDisappear()
        vcB.viewWillDisappear()
    }

    // MARK: - Q14-05: Timed-out image scan releases PreviewViewController before blocked hook returns

    @MainActor
    func testQ14_05_StalledImageAnalysisDoesNotRetainPreviewControllerAcrossTimeoutAndTeardown() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q14-05.md")
        try "# Image Test\n![alt](img.png)\n".write(to: file, atomically: true, encoding: .utf8)

        let scanEntered = DispatchSemaphore(value: 0)
        let releaseScan = DispatchSemaphore(value: 0)
        defer { releaseScan.signal() }

        weak var weakVC: PreviewViewController?
        autoreleasepool {
            let vc = makeIsolatedController()
            weakVC = vc
            _ = vc.view
            vc.webView?.stopLoading()
            vc.setWebViewLoadedForTesting(true)
            vc.imageAnalysisTimeoutIntervalForTesting = 0.08
            vc.beforeImageAnalysisCompleteForTesting = {
                scanEntered.signal()
                _ = releaseScan.wait(timeout: .now() + 5)
            }
            let rev = makeRevision(size: 32, sec: 500)
            vc.prepareFileReaderForTesting = { _, _, _ in
                PreviewFileReader.Snapshot(content: "# Image Test\n![alt](img.png)\n", isTruncated: false, revision: rev)
            }
            let prep = expectation(description: "prep")
            vc.preparePreviewOfFile(at: file) { _ in prep.fulfill() }
            wait(for: [prep], timeout: 5.0)
            XCTAssertEqual(scanEntered.wait(timeout: .now() + 3), .success)

            // Wait for image analysis timeout, then tear down while the hook is STILL blocked!
            XCTAssertTrue(waitUntil(timeout: 3.0) {
                vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .renderer }
            })
            vc.viewWillDisappear()
        }

        // Controller must deallocate BEFORE releasing the blocked analysis hook!
        XCTAssertTrue(waitUntil(timeout: 2.0) { weakVC == nil }, "Stalled image scan must not keep PreviewViewController alive")
        releaseScan.signal()
    }

    // MARK: - Q14-06: Delayed XPC launch + retry coalesces by operationID and preserves single editor


    // MARK: - Q14-07: Replacing a notice in place must not swallow a delayed Report failure


    // MARK: - Q14-08: Quick Look diagram Copy PNG recovery stacks above size warning in shared host (incl. Arabic RTL)

    @MainActor
    func testQ14_08_DiagramCopyPNGStacksAboveSizeWarningInSharedHostAndRestoresOnDismiss() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q14-08-big.md")
        try "# Big Diagram\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        let offscreenWin = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 760, height: 520),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        offscreenWin.alphaValue = 0
        offscreenWin.ignoresMouseEvents = true
        offscreenWin.contentView = vc.view
        offscreenWin.orderBack(nil)
        defer { offscreenWin.orderOut(nil) }
        vc.view.frame = NSRect(x: 0, y: 0, width: 760, height: 520)
        vc.view.userInterfaceLayoutDirection = .rightToLeft
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        let rev = makeRevision(size: 40 * 1024 * 1024, sec: 600)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Big Diagram\n", isTruncated: true, revision: rev)
        }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        let prep = expectation(description: "prep big")
        vc.preparePreviewOfFile(at: file) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Limit notice is mounted on vc.view.
        let limitNoticesBefore = vc.view.subviews.compactMap { $0 as? IncidentNotice }
            .filter { [.previewLimit, .previewLimitBeyondApp].contains($0.failureKind) && $0.noticeGroupKey == nil }
        XCTAssertEqual(limitNoticesBefore.count, 1)
        XCTAssertFalse(limitNoticesBefore[0].isHidden)

        // Trigger diagram Save PNG on this >32 MiB file -> Copy PNG notice must mount on vc.view (NOT webView) above limit notice!
        let req = DiagramExportRequest(
            id: "1",
            generation: vc.currentFeedbackScopeForTesting,
            action: "png",
            svg: "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'><rect width='10' height='10'/></svg>"
        )
        vc.triggerDiagramActionForTesting(req)

        XCTAssertEqual(vc.webView?.subviews.compactMap { $0 as? IncidentNotice }.count, 0,
                       "Quick Look diagram fallback must mount in controller's shared notice host, not inside webView")
        let allNotices = vc.view.subviews.compactMap { $0 as? IncidentNotice }
        let diagramNotice = try XCTUnwrap(allNotices.first { $0.noticeGroupKey == "diagram-export" })
        XCTAssertFalse(diagramNotice.isHidden, "Diagram Copy PNG notice must be visible on top")
        XCTAssertEqual(diagramNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Copy PNG"))
        XCTAssertTrue(limitNoticesBefore[0].isHidden, "Underlying size limit notice must hide while diagram fallback is active")

        vc.view.layoutSubtreeIfNeeded()
        // Hit test at the bottom-center of the visible diagram notice hits the diagram notice (not obscured by limit notice).
        let probePoint = NSPoint(x: diagramNotice.frame.midX, y: diagramNotice.frame.midY)
        let hit = vc.view.hitTest(probePoint)
        XCTAssertNotNil(hit)
        XCTAssertTrue(hit === diagramNotice || (hit?.isDescendant(of: diagramNotice) ?? false),
                      "Hit testing in RTL layout must reach the diagram Copy PNG recovery notice")

        // Dismissing diagram fallback restores the underlying size limit notice!
        diagramNotice.triggerCloseForTesting()
        XCTAssertFalse(limitNoticesBefore[0].isHidden, "Dismissing diagram Copy PNG fallback must restore the limit notice")
        vc.viewWillDisappear()
    }

    // MARK: - Q14-09: Clear History enforces absolute deadline behind a blocked save and never clears after expiry


    // MARK: - Q14-10: Stalled attachment preparation times out without blocking unrelated report windows


    // MARK: - Q14-11: Confirmed report save failures survive window closure and concurrent save to destination B


    // MARK: - Q14-12: Persistent incident delays first usage sample until disclosure is visibly shown

    @MainActor
    func testQ14_12_PersistentLimitNoticePreventsUndisclosedUsageRecordingThroughDismissal() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("telemetry-q14-12", isDirectory: true)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R14BlockedTelemetryProtocol.self]
        let telemetry = UsageTelemetry(directory: dir, configuration: cfg)
        defer {
            telemetry.setEnabled(false)
            telemetry.drainQueueForTesting()
        }
        XCTAssertTrue(telemetry.setEnabled(true))

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let notice = IncidentNotice.attach(to: host, incident: ErrorFeedback.capture(.previewLimit))

        let session = UsageTelemetrySession(source: "quicklook", telemetry: telemetry)
        session.attach(host, document: isolation.rootDirectory.appendingPathComponent("big.md"))
        session.setHostVisible(true)
        session.rendered()
        for offset in 1...16 {
            session.simulateTickForTesting(seconds: 1, now: Date().addingTimeInterval(TimeInterval(offset)))
        }
        session.stop()
        telemetry.drainQueueForTesting()

        let state = try XCTUnwrap(telemetry.readSnapshot())
        XCTAssertFalse(state.disclosed, "Disclosure must not be marked shown while persistent notice hid it")
        let buckets = telemetry.transaction { $0.buckets } ?? []
        let totalViews = buckets.reduce(0) { $0 + $1.documents_viewed }
        let totalSeconds = buckets.reduce(0) { $0 + $1.active_seconds }
        XCTAssertEqual(totalViews, 0, "Zero views may be recorded before first-use explanation is visible")
        XCTAssertEqual(totalSeconds, 0, "Zero reading seconds may be recorded before first-use explanation is visible")
        XCTAssertEqual(R14BlockedTelemetryProtocol.requestCount, 0, "No telemetry upload may be attempted before disclosure")
        _ = notice
    }

    // MARK: - Q14-13: Repeated renderer failure with changed settings captures fresh incident preserving earlier draft

    func testQ14_13_RepeatedNativeFailureWithChangedSettingsProducesDistinctIncident() {
        let registry = RendererErrorRegistry()
        _ = registry.beginDocument()

        let first = registry.nativeFailure(
            .renderer,
            settingsOverrides: ["baseFontSize": 16, "uiLanguage": "en"]
        )
        let duplicateSameSettings = registry.nativeFailure(
            .renderer,
            settingsOverrides: ["baseFontSize": 16, "uiLanguage": "en"]
        )
        XCTAssertEqual(first.id, duplicateSameSettings.id, "Equivalent repeated error with same settings must deduplicate")

        let secondChangedSettings = registry.nativeFailure(
            .renderer,
            settingsOverrides: ["baseFontSize": 22, "uiLanguage": "zh-Hans"]
        )
        XCTAssertNotEqual(first.id, secondChangedSettings.id, "Changed settings must capture a fresh incident")
        XCTAssertEqual(first.settings["baseFontSize"], "16")
        XCTAssertEqual(secondChangedSettings.settings["baseFontSize"], "22")
        XCTAssertEqual(secondChangedSettings.settings["uiLanguage"], "zh-Hans")
    }

    // MARK: - Q14-14: 100-job attachment limit surfaces capacityReached + Open My Feedback directly


    // MARK: - Q14-15: Closing unrendered preview preserves legacy scroll offset; genuine scroll to 0 still saves 0

    @MainActor
    func testQ14_15_ClosingUnrenderedPreviewPreservesLegacyScrollWhileVisibleScrollToTopSavesZero() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q14-15.md")
        try "# Scroll\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.appearancePreferences.setScrollPosition(for: file.path, value: 420)

        var evalCalls = 0
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("scrollY") {
                evalCalls += 1
                cb(0.0, nil)
            } else {
                cb(nil, nil)
            }
        }
        vc.prepareFileReaderForTesting = { _, _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        let prepFail = expectation(description: "prep fail")
        vc.preparePreviewOfFile(at: file) { _ in prepFail.fulfill() }
        wait(for: [prepFail], timeout: 5.0)
        vc.viewWillDisappear()
        XCTAssertEqual(evalCalls, 0, "Unrendered/failed preview must not query empty page scrollY")
        XCTAssertEqual(vc.appearancePreferences.getScrollPosition(for: file.path), 420,
                       "Closing an unrendered preview must preserve the saved reading offset")

        // Now render visibly and close with genuine scrollY == 0 -> saves 0!
        let vc2 = makeIsolatedController()
        vc2.appearancePreferences = vc.appearancePreferences
        _ = vc2.view
        vc2.webView?.stopLoading()
        vc2.setWebViewLoadedForTesting(true)
        let rev = makeRevision(size: 16, sec: 700)
        vc2.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# Scroll\n", isTruncated: false, revision: rev)
        }
        vc2.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc2.evalScriptRunnerForTesting = { script, cb in
            if script.contains("scrollY") {
                cb(0.0, nil)
            } else {
                cb(nil, nil)
            }
        }
        let prepOK = expectation(description: "prep ok")
        vc2.preparePreviewOfFile(at: file) { _ in prepOK.fulfill() }
        wait(for: [prepOK], timeout: 5.0)
        XCTAssertTrue(waitUntil {
            vc2.hasCommittedUsableRenderForTesting
                && vc2.webView?.isHidden == false
                && vc2.isLegacyScrollFallbackResolvedForCurrentDocumentForTesting
        })
        vc2.viewWillDisappear()
        XCTAssertEqual(vc2.appearancePreferences.getScrollPosition(for: file.path), 0,
                       "Genuine visible scroll back to top must save 0")
    }

    // MARK: - Q14-16: Rejected external HTTP(S) open uses browser incident + Copy Link + selectable fallback on both paths

    @MainActor
    func testQ14_16_ExternalBrowserFailureUsesBrowserIncidentAndCopyLinkWithSelectableFallback() throws {
        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.externalURLOpenerForTesting = { _ in false }
        var copiedTexts: [String] = []
        var allowPasteboard = false
        SafePasteboard.writerOverride = { text in
            copiedTexts.append(text)
            return allowPasteboard
        }

        // Path 1: JS linkClicked message path
        vc.triggerLinkClickForTesting("https://example.com/docs/guide")
        let browserNotice1 = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.last)
        XCTAssertEqual(browserNotice1.failureKind, .browser, "External HTTP(S) failure must capture .browser, not .link")
        XCTAssertEqual(browserNotice1.primaryRecoveryTitleForTesting, ErrorFeedback.text("Copy Link"))
        // Pasteboard fails -> reveals selectable URL without dismissing notice!
        browserNotice1.performPrimaryRecoveryForTesting()
        XCTAssertEqual(copiedTexts.last, "https://example.com/docs/guide")
        XCTAssertNotNil(browserNotice1.superview)
        XCTAssertTrue(browserNotice1.allTextFieldStringsForTesting.contains("https://example.com/docs/guide"))
        browserNotice1.removeFromSuperview()

        // Path 2: Native navigation delegate HTTP(S) path
        allowPasteboard = true
        vc.triggerNativeExternalNavigationForTesting(URL(string: "https://example.org/release")!)
        let browserNotice2 = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.last)
        XCTAssertEqual(browserNotice2.failureKind, .browser)
        browserNotice2.performPrimaryRecoveryForTesting()
        XCTAssertEqual(copiedTexts.last, "https://example.org/release")
        XCTAssertNil(browserNotice2.superview, "Successful Copy Link dismisses notice")
        vc.viewWillDisappear()
    }

    // MARK: - Q14-17: Report uses direct diagnostics-only GitHub path while Review opens FluxMarkdown editor in all 6 locales


    // MARK: - W14-05 (Swift Contract): <picture> group succeeds when selected/fallback survives, fails only when none survive

    func testW14_05_HTMLExportAssemblerPictureGroupSurvivalAndFailureSemantics() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("w14-05-pic", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let heroPNG = dir.appendingPathComponent("hero.png")
        let fallbackPNG = dir.appendingPathComponent("fallback.png")
        let minimalPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        try minimalPNG.write(to: heroPNG)
        try minimalPNG.write(to: fallbackPNG)

        let heroCanonical = heroPNG.standardizedFileURL.resolvingSymlinksInPath()
        let fallbackCanonical = fallbackPNG.standardizedFileURL.resolvingSymlinksInPath()
        let heroKey = "local-md://" + (heroCanonical.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? heroCanonical.path)
        let fallbackKey = "local-md://" + (fallbackCanonical.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fallbackCanonical.path)

        let handler = LocalSchemeHandler()
        handler.allowedFileURLs = [heroPNG, fallbackPNG]
        let snapshot = handler.currentAuthorizedResourcesSnapshot()

        // Case 1: Selected <source> hero.png exists; unused <img src="fallback.png"> fails -> MUST SUCCEED and backfill <img>!
        let pkgHeroOnly = HTMLExportPackage(
            html: "<picture><source srcset=\"__S0__\"><img src=\"__S1__\"></picture>",
            slots: [
                ExportImageSlot(
                    token: "__S0__",
                    attribute: "srcset",
                    required: false,
                    candidates: [ExportImageCandidate(url: heroKey, descriptor: nil, isLocal: true, fragment: nil, selected: true)],
                    groupId: "picture-0"
                ),
                ExportImageSlot(
                    token: "__S1__",
                    attribute: "src",
                    required: true,
                    candidates: [ExportImageCandidate(url: fallbackKey, descriptor: nil, isLocal: true, fragment: nil, selected: false)],
                    groupId: "picture-0"
                ),
            ]
        )
        let res1 = HTMLExportAssembler.assemble(package: pkgHeroOnly, snapshot: snapshot) { resource, _, _ in
            if resource.canonicalURL == heroCanonical { return minimalPNG }
            throw CocoaError(.fileReadNoSuchFile)
        }
        guard case .success(let html1) = res1 else {
            return XCTFail("Expected picture group with surviving selected <source> to succeed, got \(res1)")
        }
        let expectedDataURI = "data:image/png;base64," + minimalPNG.base64EncodedString()
        XCTAssertTrue(html1.contains("srcset=\"\(expectedDataURI)\""))
        XCTAssertTrue(html1.contains("src=\"\(expectedDataURI)\""), "Missing <img> fallback should backfill from surviving group URI")

        // Case 2: Neither <source> nor <img> survives -> MUST FAIL with .missingResource!
        let res2 = HTMLExportAssembler.assemble(package: pkgHeroOnly, snapshot: snapshot) { _, _, _ in
            throw CocoaError(.fileReadNoSuchFile)
        }
        guard case .failure(let fail2) = res2 else {
            return XCTFail("Expected picture group with ZERO surviving representations to fail")
        }
        if case .missingResource = fail2 {
            // expected
        } else {
            XCTFail("Expected .missingResource, got \(fail2)")
        }

        // Case 3: <source> missing, <img src="fallback.png"> exists -> MUST SUCCEED!
        let res3 = HTMLExportAssembler.assemble(package: pkgHeroOnly, snapshot: snapshot) { resource, _, _ in
            if resource.canonicalURL == fallbackCanonical { return minimalPNG }
            throw CocoaError(.fileReadNoSuchFile)
        }
        guard case .success(let html3) = res3 else {
            return XCTFail("Expected picture group with surviving <img> fallback to succeed")
        }
        XCTAssertTrue(html3.contains("src=\"\(expectedDataURI)\""))
    }

    // MARK: - W14-08 (Swift Contract): BlockCopyBridge rejects empty text without clearing existing pasteboard

    func testW14_08_BlockCopyBridgeRejectsEmptyTextWithoutClearingPasteboard() {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        XCTAssertTrue(pb.setString("Existing clipboard text", forType: .string))

        XCTAssertNil(
            BlockCopyBridge.request(["id": "1", "generation": "gen-1", "text": ""], generation: "gen-1", enabled: true),
            "Empty copy text must be rejected at bridge request validation"
        )
        XCTAssertFalse(BlockCopyBridge.write("", to: pb), "BlockCopyBridge.write must reject empty text")
        XCTAssertEqual(pb.string(forType: .string), "Existing clipboard text", "Empty copy must not clear existing clipboard")
    }
}
