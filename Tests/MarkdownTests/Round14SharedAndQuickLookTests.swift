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
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentNotice.detachedSaveFailurePresenterForTesting = nil
        SafePasteboard.writerOverride = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.onMetadataInspectThreadForTesting = nil
        R14BlockedTelemetryProtocol.reset()
    }

    override func tearDown() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentNotice.detachedSaveFailurePresenterForTesting = nil
        SafePasteboard.writerOverride = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.onMetadataInspectThreadForTesting = nil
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

    @MainActor
    func testQ14_06_BrokerCoalescesDelayedRetryAndHostDeduplicatesOperationID() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q14-06-handoffs", isDirectory: true)
        let coordinator = FeedbackHandoffBrokerCoordinator(ttl: 300)
        let opID = UUID()

        var performCalls = 0
        var delayedFinish: ((Bool) -> Void)?
        var replies: [Bool] = []

        coordinator.dispatch(operationID: opID, reply: { replies.append($0) }) { settle in
            performCalls += 1
            delayedFinish = settle
        }
        // Retry with the exact same operationID while first launch is still delayed!
        coordinator.dispatch(operationID: opID, reply: { replies.append($0) }) { settle in
            performCalls += 1
            settle(true)
        }
        XCTAssertEqual(performCalls, 1, "Broker must coalesce retry into in-flight launch for matching operationID")
        XCTAssertTrue(replies.isEmpty)

        delayedFinish?(true)
        XCTAssertEqual(replies, [true, true], "Both callers must receive one terminal result when delayed launch settles")

        // A third retry after confirmation returns true immediately without relaunching.
        coordinator.dispatch(operationID: opID, reply: { replies.append($0) }) { settle in
            performCalls += 1
            settle(true)
        }
        XCTAssertEqual(performCalls, 1)
        XCTAssertEqual(replies, [true, true, true])

        // Verify Quick Look timeout marks unconfirmed and preserves operationID across retry!
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        var sentOpIDs: [UUID] = []
        var unconfirmedFlags: [Bool] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            XCTAssertEqual(transport, .hostReview)
            if let req = IncidentFeedbackRequest.decode(data), let id = req.operationID {
                sentOpIDs.append(id)
            }
            finish(.unconfirmedTimeout)
        }
        let qlDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .quicklook))
        ErrorFeedback.report(qlDraft, review: true, onDeliveryFailure: { _, unconfirmed in
            unconfirmedFlags.append(unconfirmed)
        })
        ErrorFeedback.report(qlDraft, review: true, onDeliveryFailure: { _, unconfirmed in
            unconfirmedFlags.append(unconfirmed)
        })
        XCTAssertEqual(unconfirmedFlags, [true, true])
        XCTAssertEqual(sentOpIDs.count, 2)
        XCTAssertEqual(sentOpIDs[0], sentOpIDs[1], "Retrying after unconfirmed timeout must reuse the same operationID")

        // Host-side deduplication: if two broker handoffs carry the same operationID, only one draft identity is opened.
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        let baseIncident = ErrorIncident(kind: .renderer, source: .quicklook)
        var req1 = IncidentFeedbackRequest(incident: baseIncident, includeDiagnostics: true, notes: "note")
        req1.review = true
        req1.operationID = opID
        let t1 = try IncidentFeedbackHandoff(request: req1, createdAt: Date()).persist(in: dir)
        let t2 = try IncidentFeedbackHandoff(request: req1, createdAt: Date()).persist(in: dir)

        var presentedIDs: [UUID] = []
        let e1 = expectation(description: "first handoff")
        XCTAssertTrue(ErrorFeedback.receive(IncidentFeedbackHandoff.hostURL(for: t1), handoffDirectory: dir) { draft, _ in
            ErrorFeedback.showDraft(draft, bringForward: false)
            presentedIDs.append(draft.incident.id)
            e1.fulfill()
        })
        wait(for: [e1], timeout: 5.0)
        let e2 = expectation(description: "duplicate operationID handoff")
        XCTAssertTrue(ErrorFeedback.receive(IncidentFeedbackHandoff.hostURL(for: t2), handoffDirectory: dir) { draft, _ in
            ErrorFeedback.showDraft(draft, bringForward: false)
            presentedIDs.append(draft.incident.id)
            e2.fulfill()
        })
        wait(for: [e2], timeout: 5.0)
        XCTAssertEqual(presentedIDs.count, 2)
        XCTAssertEqual(presentedIDs[0], presentedIDs[1], "Host must reuse the single existing draft/editor for duplicate operationID")
        ErrorFeedback.windowForTesting(incidentID: presentedIDs[0])?.close()
    }

    // MARK: - Q14-07: Replacing a notice in place must not swallow a delayed Report failure

    @MainActor
    func testQ14_07_ReplacingLimitNoticeDoesNotSwallowDelayedReportFailure() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        var pendingReply: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in
            pendingReply = finish
        }

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 480))
        let docToken = UUID()
        IncidentNotice.setDocumentToken(docToken, for: host)

        let originalIncident = ErrorIncident(kind: .previewLimit, source: .quicklook)
        let firstNotice = IncidentNotice.attach(to: host, incident: originalIncident, recoveryTitle: "Open in FluxMarkdown", recovery: {})
        firstNotice.triggerReportForTesting()
        let deadline1 = Date().addingTimeInterval(2.0)
        while pendingReply == nil && Date() < deadline1 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNotNil(pendingReply)

        // Replace the notice for the SAME document before the broker failure arrives.
        let replacementIncident = ErrorIncident(kind: .previewLimit, source: .quicklook)
        _ = IncidentNotice.attach(to: host, incident: replacementIncident, recoveryTitle: "Follow Changes", recovery: {})
        XCTAssertNil(firstNotice.superview, "Original notice was replaced")

        // Now deliver delayed failure -> fallback MUST still mount once in host!
        pendingReply?(.failed)
        let fallbacks = host.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.isFallbackOverlay }
        XCTAssertEqual(fallbacks.count, 1, "Replacing a notice for the same document must not swallow delayed Report failure")

        // Genuine document switch drops stale delayed failure.
        var staleReply: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in staleReply = finish }
        let notice2 = IncidentNotice.attach(to: host, incident: ErrorIncident(kind: .renderer, source: .quicklook), recoveryTitle: "Reload", recovery: {})
        notice2.triggerReportForTesting()
        let deadline2 = Date().addingTimeInterval(2.0)
        while staleReply == nil && Date() < deadline2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        IncidentNotice.setDocumentToken(UUID(), for: host)
        for existing in host.subviews.compactMap({ $0 as? IncidentNotice }) where existing.isFallbackOverlay {
            existing.removeFromSuperview()
        }
        staleReply?(.failed)
        XCTAssertEqual(host.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.isFallbackOverlay }.count, 0,
                       "Genuine document change must drop stale delayed Report failure")
    }

    // MARK: - Q14-08: Quick Look diagram Copy PNG recovery stacks above size warning in shared host (incl. Arabic RTL)

    @MainActor
    func testQ14_08_DiagramCopyPNGStacksAboveSizeWarningInSharedHostAndRestoresOnDismiss() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q14-08-big.md")
        try "# Big Diagram\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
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

    func testQ14_09_ClearHistoryExpiresTimelyBehindBlockedSaveAndPreservesHistory() throws {
        let historyFile = isolation.rootDirectory.appendingPathComponent("q14-09-incidents.json")
        let initial = ErrorIncident(kind: .renderer, source: .app)
        let store = ErrorIncidentStore(fileURL: historyFile, asyncPersistence: true)
        store.ordinaryWriteLockTimeoutForTesting = 0.8
        store.record(initial)
        store.flush()
        XCTAssertEqual(store.incidents.count, 1)

        // Hold cross-process flock on `.q14-09-incidents.json.lock`.
        let lockURL = historyFile.deletingLastPathComponent().appendingPathComponent(".\(historyFile.lastPathComponent).lock")
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        defer {
            _ = flock(fd, LOCK_UN)
            Darwin.close(fd)
        }

        // Enqueue an ordinary record (blocks on flock), then request clearAsync(timeout: 0.2).
        let second = ErrorIncident(kind: .images, source: .app)
        store.record(second)
        let start = Date()
        var clearResult: Bool?
        var clearCallbackCount = 0
        store.clearAsync(timeout: 0.2) { ok in
            clearResult = ok
            clearCallbackCount += 1
        }
        XCTAssertTrue(waitUntil(timeout: 1.5) { clearResult != nil })
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(clearResult, false, "Queued clear must fail once its absolute request deadline expires")
        XCTAssertLessThan(elapsed, 0.7, "Clear timeout must fire promptly instead of waiting behind an earlier blocked save")

        // Release external lock and drain queue -> expired clear MUST NOT erase history later!
        _ = flock(fd, LOCK_UN)
        store.flush()
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(clearCallbackCount, 1, "Expired clear must settle exactly once")
        let reloaded = ErrorIncidentStore(fileURL: historyFile, asyncPersistence: false)
        XCTAssertFalse(reloaded.incidents.isEmpty, "Expired clear must never wipe persisted history after lock release")
    }

    // MARK: - Q14-10: Stalled attachment preparation times out without blocking unrelated report windows

    @MainActor
    func testQ14_10_StalledAttachmentPrepareDoesNotBlockSecondWindowAndRecoversWithoutUpload() throws {
        let goodFile = isolation.rootDirectory.appendingPathComponent("q14-10-good.md")
        try "# Good Doc\n".write(to: goodFile, atomically: true, encoding: .utf8)

        let blockDir = isolation.rootDirectory.appendingPathComponent("q14-10-res", isDirectory: true)
        try FileManager.default.createDirectory(at: blockDir, withIntermediateDirectories: true)
        let resA = blockDir.appendingPathComponent("stalled.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: resA)

        // Create a FIFO so reading the resource blocks synchronously like a hung volume!
        let fifoPath = blockDir.appendingPathComponent("hung.png").path
        XCTAssertEqual(mkfifo(fifoPath, 0o600), 0)
        // Hold write-side? No, opening a regular FIFO with O_RDONLY without O_NONBLOCK blocks,
        // whereas BoundedFileReader uses O_NONBLOCK. Instead use metadataInspectorForTesting to block window A cleanly!
        let blockedEntered = DispatchSemaphore(value: 0)
        let releaseBlocked = DispatchSemaphore(value: 0)
        defer { releaseBlocked.signal() }

        let draftA = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        draftA.materialContext = FeedbackMaterialContext(document: "# A", sample: nil, originalURL: goodFile, provenance: "test", displayName: "a.md")
        draftA.includeDocument = false
        let winA = IncidentReportWindow(draft: draftA)
        defer { winA.close() }
        winA.attachmentPrepareTimeoutForTesting = 0.15
        let workerFinished = DispatchSemaphore(value: 0)
        var uploadStartCount = 0
        winA.onUploadStartForTesting = { uploadStartCount += 1 }
        winA.onPrepareWorkerCompletedForTesting = { workerFinished.signal() }
        var blockFirst = true
        winA.metadataInspectorForTesting = { _ in
            if blockFirst {
                blockFirst = false
                blockedEntered.signal()
                _ = releaseBlocked.wait(timeout: .now() + 5)
            }
            return .absent
        }

        // Enable attachment and trigger Continue on window A -> blocks inside prepareAttachment!
        winA.setIncludeDocumentForTesting(true)
        winA.clickSubmitForTesting()
        XCTAssertEqual(blockedEntered.wait(timeout: .now() + 3), .success)

        // Window B for an unrelated incident must prepare its local ZIP immediately while A is blocked!
        let draftB = IncidentDraft(ErrorIncident(kind: .images, source: .app))
        draftB.materialContext = FeedbackMaterialContext(document: "# B", sample: nil, originalURL: goodFile, provenance: "test", displayName: "b.md")
        draftB.includeDocument = true
        let winB = IncidentReportWindow(draft: draftB)
        defer { winB.close() }
        winB.metadataInspectorForTesting = { _ in .absent }
        winB.setIncludeDocumentForTesting(true)
        XCTAssertTrue(waitUntil(timeout: 3.0) { winB.isRevealEnabledForTesting && draftB.attachmentURL != nil },
                      "Unrelated report window B must prepare local ZIP without waiting on stalled window A")

        // Window A hits its prepare timeout -> restores controls, displays exact localized timeout message, and discards pendingConsent (B17-28).
        let expectedTimeoutMessage = ErrorFeedback.text(
            "Preparing the attachment timed out. You can try again, choose another document, or continue without an attachment."
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { !winA.isPreparingForTesting && winA.isSubmitEnabledForTesting })
        XCTAssertEqual(winA.statusTextForTesting, expectedTimeoutMessage)

        // Release A's stalled worker, wait deterministically for the worker + main queue to drain,
        // and require ZERO upload starts before explicit retry (B17-28).
        releaseBlocked.signal()
        XCTAssertEqual(workerFinished.wait(timeout: .now() + 3), .success)
        let drainedMain = expectation(description: "drain main after late prepare")
        DispatchQueue.main.async { drainedMain.fulfill() }
        wait(for: [drainedMain], timeout: 3.0)
        XCTAssertEqual(uploadStartCount, 0, "Late timed-out prepare must NEVER start an automatic upload")
        XCTAssertFalse(winA.isUploadingOrDeletingForTesting)

        // Window A can now recover cleanly on retry!
        winA.attachmentPrepareTimeoutForTesting = nil
        winA.setIncludeDocumentForTesting(true)
        XCTAssertTrue(waitUntil(timeout: 3.0) { winA.isRevealEnabledForTesting && draftA.attachmentURL != nil })
        XCTAssertEqual(uploadStartCount, 0, "Local re-prepare without explicit Continue must not start upload")
    }

    // MARK: - Q14-11: Confirmed report save failures survive window closure and concurrent save to destination B

    @MainActor
    func testQ14_11_DetachedReportSaveFailureSurfacesAfterCloseAndAfterSecondSaveToDifferentDest() throws {
        let queue = DestinationPublicationQueue()
        let destA = isolation.rootDirectory.appendingPathComponent("report-A.md")
        let destB = isolation.rootDirectory.appendingPathComponent("report-B.md")
        let destRetry = isolation.rootDirectory.appendingPathComponent("report-retry.md")

        let aStarted = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)

        let draft = IncidentDraft(ErrorIncident(kind: .exportPDF, source: .app))
        draft.notes = "Exact snapshot notes"
        let win = IncidentReportWindow(draft: draft)
        win.reportPublicationQueue = queue
        var nextDest = destA
        win.saveReportDestinationProviderForTesting = { nextDest }
        win.saveReportFileWriterForTesting = { text, url in
            if url == destA {
                aStarted.signal()
                _ = releaseA.wait(timeout: .now() + 5)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        var detachedFailures: [(String, URL, () -> Void)] = []
        win.detachedSaveFailurePresenterForTesting = { _, reportText, url, _, retry in
            detachedFailures.append((reportText, url, retry))
        }

        // Start failing Save A, then immediately save to different destination B (succeeds).
        win.saveReportForTesting()
        XCTAssertEqual(aStarted.wait(timeout: .now() + 3), .success)
        nextDest = destB
        win.saveReportForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { FileManager.default.fileExists(atPath: destB.path) })

        // Flush waiter must report failedCount == 1 when A fails!
        var summary: DestinationPublicationQueue.FlushSummary?
        queue.flushPendingWritesWithSummaryAsync(timeout: 5.0) { summary = $0 }
        releaseA.signal()

        XCTAssertTrue(waitUntil(timeout: 3.0) { detachedFailures.count == 1 && summary != nil })
        XCTAssertEqual(summary?.drained, true)
        XCTAssertEqual(summary?.failedCount, 1, "PublicationQueue must report failed outcome to drain waiters")
        XCTAssertEqual(summary?.allSucceeded, false)
        XCTAssertEqual(detachedFailures[0].1, destA)
        XCTAssertTrue(detachedFailures[0].0.contains("Exact snapshot notes"))

        // Triggering retry from detached failure writes the exact snapshot to destRetry!
        nextDest = destRetry
        detachedFailures[0].2()
        XCTAssertTrue(waitUntil(timeout: 3.0) { FileManager.default.fileExists(atPath: destRetry.path) })
        XCTAssertTrue((try String(contentsOf: destRetry, encoding: .utf8)).contains("Exact snapshot notes"))

        // Repeat with window closure while Save A is in flight!
        let a2Started = DispatchSemaphore(value: 0)
        let releaseA2 = DispatchSemaphore(value: 0)
        let destA2 = isolation.rootDirectory.appendingPathComponent("report-A2.md")
        win.saveReportFileWriterForTesting = { _, url in
            if url == destA2 {
                a2Started.signal()
                _ = releaseA2.wait(timeout: .now() + 5)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
        }
        nextDest = destA2
        win.saveReportForTesting()
        XCTAssertEqual(a2Started.wait(timeout: .now() + 3), .success)
        win.close()
        releaseA2.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { detachedFailures.count == 2 })
        XCTAssertEqual(detachedFailures[1].1, destA2)
    }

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

    @MainActor
    func testQ14_14_FullAttachmentJournalReturnsCapacityReachedAndExposesMyFeedbackAction() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q14-14-jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = dir
        defer { FeedbackAttachmentJob.directoryOverride = nil }

        // Populate 100 UUID directories to hit the global 100-job capacity cap.
        for _ in 0..<100 {
            let folder = dir.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        let freshIncident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(freshIncident)
        draft.materialContext = FeedbackMaterialContext(document: "# Fresh doc", sample: nil, originalURL: nil, provenance: "test", displayName: "fresh.md")
        draft.includeDocument = true
        let zip = try draft.prepareDocumentAttachment()
        let sha = try XCTUnwrap(draft.attachmentZipSHA256)

        // Direct API must throw distinct `.capacityReached` (NOT `.busy`).
        XCTAssertThrowsError(try FeedbackAttachmentJob.prepare(draft, zip: zip, expectedZipSHA256: sha)) { err in
            XCTAssertEqual(err as? FeedbackAttachmentError, .capacityReached)
        }

        // Report window for fresh incident (no local job -> Delete hidden) shows Open My Feedback action!
        var followUpOpened = false
        ErrorFeedback.showFollowUp = { followUpOpened = true }
        let win = IncidentReportWindow(draft: draft)
        defer { win.close() }
        XCTAssertTrue(waitUntil(timeout: 3.0) { win.isRevealEnabledForTesting })
        win.clickSubmitForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isManageAttachmentsHiddenForTesting })
        XCTAssertTrue(win.isDeleteAttachmentHiddenForTesting, "Fresh incident has no local job so Delete stays hidden")
        XCTAssertTrue(win.statusTextForTesting.contains("100"))
        win.clickManageAttachmentsForTesting()
        XCTAssertTrue(followUpOpened, "Open My Feedback button must open attachment manager directly")
    }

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

    @MainActor
    func testQ14_17_QuickLookReportVsReviewRoutesDistinctlyAcrossAllSixLocales() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        var observed: [(transport: ErrorFeedback.QuickLookFeedbackTransport, review: Bool, includeDocument: Bool?)] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            let req = IncidentFeedbackRequest.decode(data)
            observed.append((transport, req?.review ?? false, req?.includeDocument))
            finish(.confirmed)
        }

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 480))
        let notice = IncidentNotice.attach(to: host, incident: ErrorIncident(kind: .renderer, source: .quicklook), recoveryTitle: "Reload", recovery: {})
        notice.triggerReportForTesting()
        let deadlineReport = Date().addingTimeInterval(2.0)
        while observed.count < 1 && Date() < deadlineReport {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        notice.triggerReviewForTesting()
        let deadlineReview = Date().addingTimeInterval(2.0)
        while observed.count < 2 && Date() < deadlineReview {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        XCTAssertEqual(observed.count, 2)
        XCTAssertEqual(observed[0].transport, .directGitHub, "Primary Report This Problem in Quick Look must use direct diagnostics-only GitHub path")
        XCTAssertEqual(observed[0].review, false)
        XCTAssertNil(observed[0].includeDocument)
        XCTAssertEqual(observed[1].transport, .hostReview, "Explicit Review Feedback must open FluxMarkdown's local review editor")
        XCTAssertEqual(observed[1].review, true)

        // Verify distinct localized help strings in all 6 locales for both targets!
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        for target in ["Sources/Markdown", "Sources/MarkdownPreview"] {
            for locale in locales {
                let path = root.appendingPathComponent("\(target)/\(locale).lproj/Localizable.strings")
                let dict = try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String])
                let reportHelp = try XCTUnwrap(dict["Opens GitHub with this error and system information. You confirm publication there."])
                let reviewHelp = try XCTUnwrap(dict["Opens FluxMarkdown to review this error and system information before you confirm on GitHub."])
                XCTAssertFalse(reportHelp.isEmpty)
                XCTAssertFalse(reviewHelp.isEmpty)
                XCTAssertNotEqual(reportHelp, reviewHelp, "Report and Review guidance must be distinct in \(target)/\(locale)")
                XCTAssertNotNil(dict["FluxMarkdown did not confirm opening this report in time. If the report window did not open, copy the report or try again."])
                XCTAssertNotNil(dict["Preparing the attachment timed out. You can try again, choose another document, or continue without an attachment."])
                XCTAssertNotNil(dict["The attachment storage limit (100 saved attachments) has been reached. Open My Feedback to delete an older attachment, then try again, or exclude the file to continue."])
                XCTAssertNotNil(dict["Open My Feedback"])
                XCTAssertNotNil(dict["Choose another folder to save this report, or copy it to the clipboard instead."])
            }
        }
    }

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
