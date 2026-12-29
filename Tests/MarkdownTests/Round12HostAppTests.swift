import AppKit
import Foundation
import UserNotifications
import WebKit
import XCTest

private final class R12GitHubURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
        guard let fn else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let (status, headers, body) = fn(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round12HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r12-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Markdown", isDirectory: true)
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        R12GitHubURLProtocol.reset()
        ErrorFeedback.alertPresenterForTesting = nil
        WebRendererHost.beforePDFExportPreflightHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        DocumentPositionStore.shared.onBlockingSymlinkResolveForTesting = nil
        DocumentPositionStore.searchRequests.onBlockingSymlinkResolveForTesting = nil
        DocumentWindowPlacementStore.shared.onBlockingSymlinkResolveForTesting = nil
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
        FeedbackMaterialWindow.clearPreservedStatesForTesting()
    }

    override func tearDown() {
        R12GitHubURLProtocol.reset()
        ErrorFeedback.alertPresenterForTesting = nil
        WebRendererHost.beforePDFExportPreflightHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        DocumentPositionStore.shared.onBlockingSymlinkResolveForTesting = nil
        DocumentPositionStore.searchRequests.onBlockingSymlinkResolveForTesting = nil
        DocumentWindowPlacementStore.shared.onBlockingSymlinkResolveForTesting = nil
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
        FeedbackMaterialWindow.clearPreservedStatesForTesting()
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private var isolatedDefaultSuites: [String] = []

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R12GitHubURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func makeIsolatedDefaults(label: String) -> UserDefaults {
        let suite = "com.xykong.Markdown.r12.\(label).\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeIsolatedPreferences(label: String) -> AppearancePreference {
        let storeURL = isolation.rootDirectory.appendingPathComponent("prefs-\(label)-\(UUID().uuidString).plist")
        return AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: storeURL, alwaysReload: false),
            localStore: makeIsolatedDefaults(label: label),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - H12-01: Quit captures unacknowledged failed telemetry opt-out before UI callback runs

    func testH12_01_QuitCapturesFailedTelemetryOptOutInGapBeforeMainCallback() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("telemetry-h12-01", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let telemetry = UsageTelemetry(directory: dir)
        XCTAssertTrue(telemetry.setEnabled(true))

        // Make directory read-only so disabling fails to persist.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

        let bgUpdated = DispatchSemaphore(value: 0)
        let releaseMainPost = DispatchSemaphore(value: 0)
        telemetry.onBackgroundPreferenceWriteStateUpdatedForTesting = {
            bgUpdated.signal()
            _ = releaseMainPost.wait(timeout: .now() + 5)
        }

        let mainDone = expectation(description: "main UI callback finishes")
        var uiSaved: Bool?
        telemetry.setEnabledAsync(false) { saved in
            uiSaved = saved
            mainDone.fulfill()
        }

        // Wait until background thread has decremented pending count to 0 & updated failed state,
        // BEFORE main-queue `completion(false)` is even posted!
        XCTAssertEqual(bgUpdated.wait(timeout: .now() + 3), .success)
        XCTAssertFalse(telemetry.hasPendingPreferenceWrites)
        let capturedBatchID = telemetry.capturePendingPreferenceWriteBatchID()
        XCTAssertNotNil(capturedBatchID, "Termination snapshot MUST still capture unacknowledged failed telemetry batch")

        let flushExp = expectation(description: "flush reports failed batch")
        var flushResult: Bool?
        telemetry.flushPendingPreferenceWritesAsync(forBatchID: capturedBatchID, timeout: 2.0) { ok in
            flushResult = ok
            flushExp.fulfill()
        }
        releaseMainPost.signal()
        wait(for: [flushExp, mainDone], timeout: 3.0)
        XCTAssertEqual(uiSaved, false)
        XCTAssertEqual(flushResult, false)
        // Once UI/termination has acknowledged the failed batch, later clean quit sees nil.
        XCTAssertNil(telemetry.capturePendingPreferenceWriteBatchID())
    }

    // MARK: - H12-02: Deletion between two comment pages in a single multi-page batch never skips reply 101

    @MainActor
    func testH12_02_IntraBatchCommentDeletionRestartsAndCapturesShiftedReply101() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h12-02.json")
        let id = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        var seeded = FeedbackFollowUpState()
        seeded.register(incident: id, date: baseDate)
        try seeded.associate(
            incident: id,
            candidates: [FeedbackIssue(number: 88, title: "Intra-batch shift", body: "", author: "reporter", createdAt: baseDate)],
            manual: true
        )
        try seeded.save(to: file)

        let iso = ISO8601DateFormatter()
        let stateLock = NSLock()
        var deletedComment1 = false
        var page1ServedCount = 0

        let makeCommentJSON: (Int64) -> String = { cid in
            let ts = iso.string(from: baseDate.addingTimeInterval(Double(cid) * 60))
            return """
            {"id": \(cid), "user": {"login": "dev"}, "body": "reply-\(cid)", "created_at": "\(ts)"}
            """
        }

        R12GitHubURLProtocol.handler = { req in
            let page = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "page" })?.value ?? "1"
            stateLock.lock()
            let wasDeleted = deletedComment1
            if page == "1" {
                page1ServedCount += 1
                // Delete comment 1 right after the FIRST page-1 response (before page 2 in the SAME 20-page batch)!
                if page1ServedCount == 1 {
                    deletedComment1 = true
                }
            }
            stateLock.unlock()
            let allIDs: [Int64] = wasDeleted ? Array(2...102) : Array(1...102)
            let slice = page == "1" ? Array(allIDs.prefix(100)) : Array(allIDs.dropFirst(100))
            let body = "[" + slice.map(makeCommentJSON).joined(separator: ",") + "]"
            let headers = (page == "1" && allIDs.count > 100)
                ? ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues/88/comments?page=2>; rel=\"next\""]
                : [:]
            return (200, headers, Data(body.utf8))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(
            file: file,
            session: session,
            defaults: makeIsolatedDefaults(label: "h12-02"),
            attachmentJobsProvider: { [] }
        )
        // Production default 20-page batch!
        ctrl.refresh(force: true)
        let done = await waitUntilAsync(timeout: 4.0) { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done)
        await ctrl.waitForPersistenceForTesting()

        let unreadIDs = Set(ctrl.state.unread.map(\.reply.id))
        XCTAssertTrue(unreadIDs.contains(101), "Shifted comment 101 must NOT be skipped when comment 1 is deleted between page 1 and page 2")
        XCTAssertTrue(unreadIDs.contains(102))
    }

    // MARK: - H12-03: Discovery validates last scanned page boundary and refuses ambiguous shifted duplicate

    @MainActor
    func testH12_03_DiscoveryShiftedDuplicateRefusesAutoLinkWhenTailBoundaryDrifts() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h12-03.json")
        let inc = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_100_000)
        var seeded = FeedbackFollowUpState()
        seeded.register(incident: inc, date: baseDate)
        try seeded.save(to: file)

        let iso = ISO8601DateFormatter()
        let stateLock = NSLock()
        var deletedRow80 = false

        func buildRows(removeRow80: Bool) -> [[String: Any]] {
            var rows: [[String: Any]] = []
            for idx in 1...101 {
                if removeRow80 && idx == 80 { continue }
                let num = 1000 - idx // descending updated order
                let upd = iso.string(from: baseDate.addingTimeInterval(Double(1000 - idx)))
                let body = (idx == 10 || idx == 101) ? "Incident: \(inc.uuidString)" : "unrelated-\(idx)"
                rows.append([
                    "number": num,
                    "title": "Issue \(num)",
                    "body": body,
                    "created_at": iso.string(from: baseDate),
                    "updated_at": upd,
                    "user": ["login": "reporter"]
                ])
            }
            return rows
        }

        R12GitHubURLProtocol.handler = { req in
            let page = Int(URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "page" })?.value ?? "1") ?? 1
            stateLock.lock()
            let rm80 = deletedRow80
            stateLock.unlock()
            let all = buildRows(removeRow80: rm80)
            let start = (page - 1) * 100
            let slice = start < all.count ? Array(all[start..<min(all.count, start + 100)]) : []
            let hasNext = (start + 100) < all.count
            let headers = hasNext ? ["Link": "<https://api.github.com/issues?page=\(page + 1)>; rel=\"next\""] : [:]
            return (200, headers, try! JSONSerialization.data(withJSONObject: slice))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(
            file: file,
            session: session,
            defaults: makeIsolatedDefaults(label: "h12-03"),
            attachmentJobsProvider: { [] }
        )
        ctrl.discoveryMaxPagesPerBatchForTesting = 1

        // Pass 1: scans rows 1..100, retains match at row 10, saves head=999 & tail=900.
        ctrl.refresh(force: true)
        let pass1Done = await waitUntilAsync(timeout: 4.0) {
            ctrl.state.reports.first?.discoveryProgress?.nextPage == 2 && !ctrl.isRefreshingForTesting
        }
        XCTAssertTrue(pass1Done)
        await ctrl.waitForPersistenceForTesting()
        XCTAssertEqual(ctrl.state.reports.first?.discoveryProgress?.lastPageLastIssueNumber, 900)

        // Delete row 80 before resume: head (row 1 = #999) stays unchanged, while row 101 (#899) shifts onto page 1!
        stateLock.lock(); deletedRow80 = true; stateLock.unlock()

        // Pass 2: tail boundary check detects #899 != #900, invalidates accumulated match, rescans page 1,
        // sees BOTH #990 and #899, marks ambiguous, and refuses auto-association!
        ctrl.refresh(force: true)
        let pass2Done = await waitUntilAsync(timeout: 4.0) { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(pass2Done)
        await ctrl.waitForPersistenceForTesting()
        XCTAssertNil(ctrl.state.reports.first?.issue, "Ambiguous shifted duplicate MUST NOT auto-link")
    }

    // MARK: - H12-04 & H12-05: PDF panel origin snapshot validation & pre-commit print cancellation/deadline

    @MainActor
    func testH12_04_And_H12_05_PDFPanelValidatesOriginAndCancelsPreCommitPrintOnSwitchOrTimeout() throws {
        let docA = isolation.rootDirectory.appendingPathComponent("a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("b.md")
        try "# Doc A".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B".write(to: docB, atomically: true, encoding: .utf8)
        let pdfOut = isolation.rootDirectory.appendingPathComponent("a.pdf")

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = makeIsolatedPreferences(label: "h12-04")
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)

        // H12-04: Capture panel callback while showing A, then switch coordinator to B BEFORE panel confirms.
        var confirmPanel: ((URL?, Double) -> Void)?
        var prepareCalled = false
        coord.pdfSavePanelProviderForTesting = { _, size, cb in
            confirmPanel = cb
            XCTAssertGreaterThan(size, 0)
        }
        coord.pdfPrepareEvaluatorForTesting = { _ in prepareCalled = true }

        coord.triggerExportPDFForTesting()
        XCTAssertNotNil(confirmPanel)

        // Rebind coordinator to B while A's save panel is still open.
        coord.bindForTesting(webView: webView, fileURL: docB, rendererReady: true)
        confirmPanel?(pdfOut, 14)
        XCTAssertFalse(prepareCalled, "Stale PDF panel from A must be rejected after switching to B")
        XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .exportPDF })

        // H12-05: Suspend print in preflight, switch to B, verify pre-commit print cancels, clears isExportingPDF,
        // releases destination ticket, and allows B's render to proceed!
        let coord2 = MarkdownWebView.Coordinator()
        coord2.appearancePreferences = makeIsolatedPreferences(label: "h12-05")
        coord2.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)
        coord2.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        coord2.pdfPrintTimeoutForTesting = 0.08
        // Hold test print runner without ever invoking callback -> host deadline must recover cleanly!
        var capturedTicket: DestinationPublicationQueue.Ticket?
        coord2.pdfPrintOperationRunnerForTesting = { _, ticket, _ in
            capturedTicket = ticket
        }
        var presentedDetached = 0
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in presentedDetached += 1 }

        coord2.exportPDF(webView: webView, to: pdfOut, fontSize: 14)
        XCTAssertTrue(coord2.isExportingPDFForTesting)
        XCTAssertNotNil(capturedTicket)

        // Timeout expires -> clears isExportingPDF and releases destination ticket.
        XCTAssertTrue(waitUntil(timeout: 2.0) { !coord2.isExportingPDFForTesting })
        XCTAssertEqual(DestinationPublicationQueue.shared.inFlightTicketCountForTesting, 0)

        // Also test switching to docB while preflight hook is blocked!
        let preflightEntered = DispatchSemaphore(value: 0)
        let releasePreflight = DispatchSemaphore(value: 0)
        coord2.pdfPrintOperationRunnerForTesting = nil
        coord2.pdfPrintTimeoutForTesting = 10.0
        WebRendererHost.beforePDFExportPreflightHook = {
            preflightEntered.signal()
            _ = releasePreflight.wait(timeout: .now() + 5)
        }
        coord2.exportPDF(webView: webView, to: pdfOut, fontSize: 14)
        XCTAssertEqual(preflightEntered.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(coord2.isExportingPDFForTesting)

        // Switch coordinator to B on the same window/WebView -> cancels pre-commit print immediately!
        coord2.render(
            webView: webView,
            content: "# Doc B",
            fileURL: docB,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false
        )
        XCTAssertFalse(coord2.isExportingPDFForTesting, "Document switch must cancel pre-commit PDF preflight and clear isExportingPDF")
        releasePreflight.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { DestinationPublicationQueue.shared.inFlightTicketCountForTesting == 0 })
        XCTAssertGreaterThanOrEqual(presentedDetached, 1)
    }

    // MARK: - H12-06: CLI timeout settles already-completed PDF off-main without hanging

    func testH12_06_CLITimeoutSettlesCompletedArbiterOffMain() {
        let inputURL = isolation.rootDirectory.appendingPathComponent("in.md")
        let outputURL = isolation.rootDirectory.appendingPathComponent("out.pdf")
        var exitCode: Int32?
        var cancelCalls = 0
        let exporter = CLIExporter(
            rawInputURL: inputURL,
            outputURL: outputURL,
            timeoutSeconds: 60.0,
            exitHandler: { exitCode = $0 }
        )
        let arbiter = PDFPublicationArbiter()
        exporter.attachPrintArbiterForTesting(arbiter, cancelCleanup: { cancelCalls += 1 })

        // Commit begins and completes on background I/O queue before main-queue completion runs.
        XCTAssertTrue(arbiter.tryBeginCommit())
        // While still committing, watchdog MUST NOT interrupt.
        exporter.triggerTimeoutForTesting()
        XCTAssertNil(exitCode, "Must preserve mutual exclusion while commit is still .committing")

        XCTAssertTrue(arbiter.finishCommit(succeeded: true))
        // Now commit is .completed(true); watchdog/signal MUST settle cleanly with exitCode 0 off-main!
        exporter.triggerTimeoutForTesting()
        XCTAssertEqual(exitCode, 0, "Already-completed PDF commit must settle cleanly on watchdog path even if main is blocked")
        XCTAssertEqual(cancelCalls, 0, "Pre-commit cleanup must not run after commit already succeeded")
    }

    // MARK: - H12-07 & H12-19: Theme update deadline & HTML prepare deadline

    @MainActor
    func testH12_07_And_H12_19_StalledThemeAndHTMLPrepareExpireCleanly() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("theme.md")
        try "# Theme".write(to: doc, atomically: true, encoding: .utf8)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = makeIsolatedPreferences(label: "h12-07")
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Theme", fileURL: doc, appearanceMode: .light, resolvedTheme: "light")
        coord.themeTimeoutForTesting = 0.06
        var lateThemeCallback: ((Any?, Error?) -> Void)?
        coord.themeJavaScriptEvaluatorForTesting = { _, cb in lateThemeCallback = cb }

        // Trigger Dark theme (held), then queue Light theme while Dark is stalled.
        coord.render(webView: webView, content: "# Theme", fileURL: doc, viewMode: .preview, appearanceMode: .dark, baseFontSize: 16, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false)
        XCTAssertTrue(coord.hasPendingThemeUpdateForTesting)
        coord.render(webView: webView, content: "# Theme", fileURL: doc, viewMode: .preview, appearanceMode: .light, baseFontSize: 16, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false)

        // Deadline fires -> clears in-flight theme waiter, keeps stale-theme export gate locked (H13-07), invalidates fast path, offers Reload, ignores late callback!
        XCTAssertTrue(waitUntil(timeout: 2.0) { !coord.hasInFlightThemeUpdateForTesting })
        XCTAssertTrue(coord.hasPendingThemeUpdateForTesting)
        XCTAssertNil(coord.appliedThemeForTesting)
        XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .renderer })
        lateThemeCallback?(nil, nil)
        XCTAssertNil(coord.appliedThemeForTesting, "Late theme callback after timeout must be ignored")

        // H12-19: Stalled HTML export prepare times out with export-timeout and ignores late callback!
        let coord2 = MarkdownWebView.Coordinator()
        coord2.appearancePreferences = makeIsolatedPreferences(label: "h12-19")
        coord2.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord2.htmlPrepareTimeoutForTesting = 0.06
        var lateHTMLCallback: ((Result<String, RendererExportFailure>) -> Void)?
        var panelShown = false
        coord2.htmlExportProviderForTesting = { cb in lateHTMLCallback = cb }
        coord2.htmlSavePanelProviderForTesting = { _, cb in panelShown = true; cb(nil) }

        coord2.triggerExportHTMLForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .exportHTML }
        })
        // Late success after timeout MUST NOT display a save panel!
        lateHTMLCallback?(.success("<html>stale</html>"))
        _ = waitUntil(timeout: 0.1) { false }
        XCTAssertFalse(panelShown, "Late HTML export result after timeout must not present save panel")
    }

    // MARK: - H12-08 & H12-09: Same-file rerender preserves Help-blocked search & reload preserves fallback overlay

    @MainActor
    func testH12_08_And_H12_09_SameFileRerenderPreservesSearchWaitAndFallbackOverlay() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("search-h12-08.md")
        try "# Search".write(to: doc, atomically: true, encoding: .utf8)
        let canon = doc.standardizedFileURL.resolvingSymlinksInPath().path
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = makeIsolatedPreferences(label: "h12-08")
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)

        let reqID = DocumentPositionStore.searchRequests.set(.search, for: doc, canonicalPath: canon)
        defer { DocumentPositionStore.searchRequests.discard(for: doc, id: reqID, canonicalPath: canon) }

        var waitCallbacks: [(Result<Any, Error>) -> Void] = []
        var showSearchResults = [false, false, true]
        var showSearchCalls = 0
        let evalStub: (String, @escaping (Any?, Error?) -> Void) -> Void = { _, cb in
            showSearchCalls += 1
            let res = showSearchResults.isEmpty ? true : showSearchResults.removeFirst()
            cb(res, nil)
        }
        let waitStub: (String, @escaping (Result<Any, Error>) -> Void) -> Void = { _, cb in
            waitCallbacks.append(cb)
        }

        // First attempt while Help is open -> installs waiter #1.
        coord.attemptPendingSearch(in: webView, for: doc, requestID: reqID, canonicalPath: canon, evaluator: evalStub, waitEvaluator: waitStub)
        XCTAssertEqual(waitCallbacks.count, 1)

        // Same-file reload promotes a new feedback scope while Help is still open -> replaces waiter #1 with waiter #2
        // WITHOUT discarding reqID!
        _ = coord.errorRegistry.beginDocument()
        coord.attemptPendingSearch(in: webView, for: doc, requestID: reqID, canonicalPath: canon, evaluator: evalStub, waitEvaluator: waitStub)
        XCTAssertEqual(waitCallbacks.count, 2, "Scope change on same file must install a replacement waiter")
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: doc, canonicalPath: canon)?.id, reqID)

        // Help closes: obsolete waiter #1 resolves FIRST -> must NOT discard reqID!
        waitCallbacks[0](.success(true))
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: doc, canonicalPath: canon)?.id, reqID)

        // Active waiter #2 resolves -> opens search and consumes reqID cleanly!
        waitCallbacks[1](.success(true))
        XCTAssertEqual(showSearchCalls, 3)
        XCTAssertNil(DocumentPositionStore.searchRequests.peek(for: doc, canonicalPath: canon))

        // H12-09: Render-commit cleanup removes normal .reload notice but preserves .reload fallback overlay!
        let reloadInc = ErrorFeedback.capture(.reload)
        let normalNotice = IncidentNotice.attach(to: webView, incident: reloadInc, recoveryTitle: "Try Again", recovery: {})
        let fallbackDraft = IncidentDraft(reloadInc)
        IncidentNotice.fallback(in: webView, draft: fallbackDraft)
        XCTAssertTrue(webView.subviews.contains(normalNotice))
        XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.isFallbackOverlay })

        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.triggerRenderForTesting(content: "# Fixed", in: webView, fileURL: doc)
        // Simulate a disk reload commit.
        coord.render(webView: webView, content: "# Fixed 2", fileURL: doc, viewMode: .preview, appearanceMode: .light, baseFontSize: 16, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false)
        XCTAssertTrue(waitUntil(timeout: 2.0) { coord.lastCommittedContentForTesting?.content == "# Fixed 2" })
        XCTAssertTrue(
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.isFallbackOverlay },
            "Successful reload commit MUST preserve mounted feedback fallback overlay"
        )
    }

    // MARK: - H12-10: Automatic discovery linking clears obsolete unlinked conflict on disk

    @MainActor
    func testH12_10_AutoDiscoveryClearsObsoleteUnlinkedConflictOnSave() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h12-10.json")
        let idA = UUID()
        let idB = UUID()
        let now = Date(timeIntervalSince1970: 1_700_200_000)

        // Disk has A linked to #10, and B unlinked carrying obsolete conflict #10.
        var disk = FeedbackFollowUpState()
        disk.register(incident: idA, date: now)
        try disk.associate(incident: idA, candidates: [FeedbackIssue(number: 10, title: "A", body: "", author: "u", createdAt: now)], manual: true)
        var sessionB = FeedbackFollowUpState()
        sessionB.register(incident: idB, date: now)
        try sessionB.associate(incident: idB, candidates: [FeedbackIssue(number: 10, title: "A", body: "", author: "u", createdAt: now)], manual: true)
        sessionB.mergeRecoveredDiskHistory(disk, compact: false)
        try sessionB.save(to: file)
        XCTAssertEqual(sessionB.reports.first(where: { $0.incident == idB })?.conflictingIssue?.number, 10)

        let iso = ISO8601DateFormatter()
        R12GitHubURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues") {
                let rows: [[String: Any]] = [[
                    "number": 30,
                    "title": "B issue",
                    "body": "Incident: \(idB.uuidString)",
                    "created_at": iso.string(from: now),
                    "updated_at": iso.string(from: now),
                    "user": ["login": "u"]
                ]]
                return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
            }
            return (200, [:], Data("[]".utf8))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h12-10"), attachmentJobsProvider: { [] })
        ctrl.refresh(force: true)
        let done10 = await waitUntilAsync(timeout: 4.0) { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done10)
        await ctrl.waitForPersistenceForTesting()

        let reloaded = try FeedbackFollowUpState.load(from: file)
        let reportB = try XCTUnwrap(reloaded.reports.first(where: { $0.incident == idB }))
        XCTAssertEqual(reportB.issue?.number, 30)
        XCTAssertNil(reportB.conflictingIssue, "Auto-discovery linking #30 must clear obsolete unlinked conflict #10 on disk")
    }

    // MARK: - H12-11: Per-Issue notification failure retired by newer acceptance in both callback orders

    @MainActor
    func testH12_11_NewerAcceptedNotificationRetiresObsoleteFailureInBothOrders() async throws {
        let t0 = Date(timeIntervalSince1970: 1_700_300_000)
        let iso = ISO8601DateFormatter()

        // Order 1 (independent controller on Issue 55):
        // Fail older Reply A first -> failure banner mounted; then Reply B arrives & succeeds -> retires failure!
        let file1 = isolation.rootDirectory.appendingPathComponent("follow-h12-11-order1.json")
        let id1 = UUID()
        var s1 = FeedbackFollowUpState()
        s1.register(incident: id1, date: t0)
        try s1.associate(incident: id1, candidates: [FeedbackIssue(number: 55, title: "Notif1", body: "", author: "me", createdAt: t0)], manual: true)
        s1.merge(number: 55, replies: [FeedbackReply(id: 1, author: "dev", body: "A", createdAt: t0.addingTimeInterval(10))])
        try s1.save(to: file1)

        R12GitHubURLProtocol.handler = { _ in
            let rows: [[String: Any]] = [[
                "id": 2,
                "user": ["login": "dev"],
                "body": "B",
                "created_at": iso.string(from: t0.addingTimeInterval(20))
            ]]
            return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
        }
        let session1 = makeMockSession()
        defer { session1.invalidateAndCancel() }
        let ctrl1 = FeedbackFollowUpController(file: file1, session: session1, defaults: makeIsolatedDefaults(label: "h12-11-o1"), attachmentJobsProvider: { [] })
        var cbs1: [String: (Error?) -> Void] = [:]
        ctrl1.notificationAdder = { req, cb in
            let rid = req.content.userInfo["reply"] as? String ?? ""
            cbs1[rid] = cb
        }
        ctrl1.notifyNewReplies()
        XCTAssertNotNil(cbs1["55:1"])
        cbs1["55:1"]?(NSError(domain: "TestNotif", code: 1))
        let failed55 = await waitUntilAsync(timeout: 2.0) { ctrl1.scopedFailures[.notificationDelivery] != nil }
        XCTAssertTrue(failed55)

        ctrl1.refresh(force: true)
        let got55_2 = await waitUntilAsync(timeout: 3.0) { cbs1["55:2"] != nil }
        XCTAssertTrue(got55_2)
        cbs1["55:2"]?(nil)
        let cleared55 = await waitUntilAsync(timeout: 2.0) { ctrl1.scopedFailures[.notificationDelivery] == nil }
        XCTAssertTrue(cleared55, "Accepting newer Reply B must retire obsolete failure for Reply A")

        // B13-41: Order 2 (completely independent controller on Issue 56):
        // Hold older Reply A's callback UNINVOKED across Reply B's refresh + confirmed acceptance,
        // THEN deliver Reply A's late failure ONCE and verify MainActor ignores it!
        let file2 = isolation.rootDirectory.appendingPathComponent("follow-h12-11-order2.json")
        let id2 = UUID()
        var s2 = FeedbackFollowUpState()
        s2.register(incident: id2, date: t0)
        try s2.associate(incident: id2, candidates: [FeedbackIssue(number: 56, title: "Notif2", body: "", author: "me", createdAt: t0)], manual: true)
        s2.merge(number: 56, replies: [FeedbackReply(id: 1, author: "dev", body: "A", createdAt: t0.addingTimeInterval(10))])
        try s2.save(to: file2)

        let defaults2 = makeIsolatedDefaults(label: "h12-11-o2")
        let session2 = makeMockSession()
        defer { session2.invalidateAndCancel() }
        let ctrl2 = FeedbackFollowUpController(file: file2, session: session2, defaults: defaults2, attachmentJobsProvider: { [] })
        var cbs2: [String: (Error?) -> Void] = [:]
        ctrl2.notificationAdder = { req, cb in
            let rid = req.content.userInfo["reply"] as? String ?? ""
            cbs2[rid] = cb
        }
        ctrl2.notifyNewReplies()
        let heldOlderA = try XCTUnwrap(cbs2["56:1"])

        // Keep 56:1 pending (UNINVOKED!) while refreshing and accepting newer Reply B ("56:2")!
        ctrl2.refresh(force: true)
        let got56_2 = await waitUntilAsync(timeout: 3.0) { cbs2["56:2"] != nil }
        XCTAssertTrue(got56_2)
        cbs2["56:2"]?(nil)
        let accepted56_2 = await waitUntilAsync(timeout: 2.0) {
            (defaults2.stringArray(forKey: "feedback.notifiedReplies") ?? []).contains("56:2")
        }
        XCTAssertTrue(accepted56_2, "Newer Reply B acceptance must be confirmed before failing held older Reply A")

        // Now deliver the single late failure for held older Reply A and wait for MainActor processing!
        heldOlderA(NSError(domain: "TestNotif", code: 2))
        var barrier = false
        DispatchQueue.main.async { barrier = true }
        let drained = await waitUntilAsync(timeout: 2.0) { barrier }
        XCTAssertTrue(drained)
        XCTAssertNil(ctrl2.scopedFailures[.notificationDelivery], "Late error for held older Reply A after Reply B succeeded must be ignored")
    }

    // MARK: - H12-12: Termination freeze prevents mid-quit refresh merges and keeps frozen until thaw

    @MainActor
    func testH12_12_FreezeForTerminationBlocksRefreshUntilThawed() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h12-12.json")
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_400_000)
        var s = FeedbackFollowUpState()
        s.register(incident: id, date: t0)
        try s.associate(incident: id, candidates: [FeedbackIssue(number: 99, title: "Quit", body: "", author: "u", createdAt: t0)], manual: true)
        try s.save(to: file)

        var fetchCount = 0
        R12GitHubURLProtocol.handler = { _ in
            fetchCount += 1
            return (200, [:], Data("[]".utf8))
        }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h12-12"), attachmentJobsProvider: { [] })

        ctrl.freezeForTermination()
        XCTAssertTrue(ctrl.isFrozenForTerminationForTesting)
        ctrl.refresh(force: true)
        _ = await waitUntilAsync(timeout: 0.15) { false }
        XCTAssertEqual(fetchCount, 0, "Frozen controller must not start refreshes during deferred quit")

        // Flushing with thawOnFinish: false must keep frozen through final quit decision!
        var flushed = false
        ctrl.flushPendingPersistenceForTermination(timeout: 1.0, thawOnFinish: false) { ok in
            XCTAssertTrue(ok)
            flushed = true
        }
        let flushedOK = await waitUntilAsync(timeout: 2.0) { flushed }
        XCTAssertTrue(flushedOK)
        XCTAssertTrue(ctrl.isFrozenForTerminationForTesting)

        // Cancelling quit thaws controller and allows refresh again.
        ctrl.thawAfterCancelledTermination()
        XCTAssertFalse(ctrl.isFrozenForTerminationForTesting)
        ctrl.refresh(force: true)
        let refreshedAfterThaw = await waitUntilAsync(timeout: 2.0) { fetchCount > 0 && !ctrl.isRefreshingForTesting }
        XCTAssertTrue(refreshedAfterThaw)

        // Verify MarkdownApp.swift termination sequence freezes before checking follow-up flush,
        // keeps frozen until reply, thaws on cancel, and rechecks before affirmative quit.
        let appSrc = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/Markdown/MarkdownApp.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(appSrc.contains("FeedbackFollowUpController.shared.freezeForTermination()"))
        XCTAssertTrue(appSrc.contains("thawOnFinish: false"))
        XCTAssertTrue(appSrc.contains("FeedbackFollowUpController.shared.thawAfterCancelledTermination()"))
        XCTAssertTrue(appSrc.contains("hasPendingTerminationPersistence"))
    }

    // MARK: - H12-13, H12-14, H12-24: Material window 24 MiB ceiling, staged ZIP digest & superseded status

    @MainActor
    func testH12_13_H12_14_H12_24_MaterialCeilingStagedDigestAndSupersededStatus() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("material-spill-h12-13", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // 1. H12-13: Archive a small earlier draft A, then close an oversized (26 MiB) window B.
        let draftA = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        let winA = FeedbackMaterialWindow(draftA)
        winA.setEditorTextForTesting("Small recoverable draft A")
        winA.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertTrue(FeedbackMaterialWindow.preservedInMemoryIncidentIDsForTesting.contains(draftA.incident.id))

        let draftB = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        // Keep active editor text small so AppKit NSTextView stays instant while total state exceeds 24 MiB.
        let bigDoc = String(repeating: "D", count: 15 * 1024 * 1024)
        let bigDiag = String(repeating: "X", count: 12 * 1024 * 1024)
        draftB.customDiagnostics = bigDiag
        draftB.materialContext = FeedbackMaterialContext(
            document: bigDoc,
            sample: "Short sample for oversized spill test",
            originalURL: nil,
            provenance: "test",
            displayName: "big.md",
            mode: "sample"
        )
        let winB = FeedbackMaterialWindow(draftB)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !winB.isSpillRestoreInFlightForTesting })
        winB.windowWillClose(Notification(name: NSWindow.willCloseNotification))

        XCTAssertLessThanOrEqual(
            FeedbackMaterialWindow.totalPreservedInMemoryBytesForTesting,
            24 * 1024 * 1024,
            "Static in-memory archive must NEVER exceed 24 MiB ceiling"
        )
        XCTAssertTrue(
            FeedbackMaterialWindow.preservedInMemoryIncidentIDsForTesting.contains(draftA.incident.id),
            "Oversized closed window B must NOT evict earlier recoverable draft A"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5.0) { ((try? FileManager.default.contentsOfDirectory(atPath: spillDir.path)) ?? []).count == 1 },
            "Oversized closed window B must spill to private 0600 storage"
        )
        // Reopening B restores its 27 MiB edits asynchronously from private spill storage!
        let freshDraftB = IncidentDraft(draftB.incident)
        let reopenedB = FeedbackMaterialWindow(freshDraftB)
        XCTAssertTrue(waitUntil(timeout: 5.0) { !reopenedB.isSpillRestoreInFlightForTesting })
        XCTAssertEqual(reopenedB.draft.incident.id, draftB.incident.id)
        XCTAssertEqual(reopenedB.sampleTextForTesting, "Short sample for oversized spill test")

        // 2. H12-14 & R44 F-10: External replacement between writeZIP publication and Show ZIP readback is rejected!
        //    (a) Replacement BEFORE writePackageAsync finishes verification is caught immediately by writePackageAsync (R44 F-10).
        let earlyTamperDest = isolation.rootDirectory.appendingPathComponent("repro-h12-14-early.zip")
        let draftC = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        let winC = FeedbackMaterialWindow(draftC)
        let pkg = try FeedbackReproduction.prepare(source: "# Hello", mode: "sample", diagnostics: "diag", incident: draftC.incident.id)
        var revealed = false
        winC.fileRevealerForTesting = { _ in revealed = true }
        winC.zipWriterWithDigestForTesting = { package, dest, shouldCancel, beforeCommit in
            let stagedDigest = try package.writeZIP(to: dest, shouldCancel: shouldCancel, beforeCommit: beforeCommit)
            // Attacker / other process replaces destination IMMEDIATELY after atomic publication!
            try Data("REPLACED_ZIP_BYTES".utf8).write(to: dest, options: .atomic)
            return stagedDigest
        }
        var earlyWriteResult: Result<URL, Error>?
        winC.writePackageAsync(to: earlyTamperDest, package: pkg) { res in
            earlyWriteResult = res
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { earlyWriteResult != nil }, "early tamper writePackageAsync did not finish within 5s")
        if case .success = earlyWriteResult {
            XCTFail("R44 F-10: writePackageAsync must reject a destination replaced before readback verification completes")
        }
        winC.perform(Selector(("showZIP")))
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertFalse(revealed, "Show ZIP must not reveal a destination that failed post-write verification")

        //    (b) Replacement AFTER verified writePackageAsync completes and BEFORE Show ZIP is rejected by Show ZIP (H12-14).
        let zipDest = isolation.rootDirectory.appendingPathComponent("repro-h12-14.zip")
        winC.zipWriterWithDigestForTesting = { package, dest, shouldCancel, beforeCommit in
            try package.writeZIP(to: dest, shouldCancel: shouldCancel, beforeCommit: beforeCommit)
        }
        var writeResult: Result<URL, Error>?
        winC.writePackageAsync(to: zipDest, package: pkg) { res in
            writeResult = res
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { writeResult != nil }, "writePackageAsync did not finish within 5s")
        if case .failure(let err) = writeResult {
            XCTFail("writePackageAsync failed unexpectedly: \(err)")
        }
        try Data("REPLACED_ZIP_BYTES".utf8).write(to: zipDest, options: .atomic)
        winC.perform(Selector(("showZIP")))
        _ = waitUntil(timeout: 0.3) { false }
        XCTAssertFalse(revealed, "Show ZIP must reject a destination replaced after writeZIP staged digest")

        // 3. H12-24: Superseded window sharing one destination clears Preparing status with terminal superseded guidance!
        let sharedDest = isolation.rootDirectory.appendingPathComponent("shared-h12-24.zip")
        let win1 = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app)))
        let win2 = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app)))
        let w1Entered = DispatchSemaphore(value: 0)
        let releaseW1 = DispatchSemaphore(value: 0)
        win1.zipWriterWithDigestForTesting = { _, _, shouldCancel, _ in
            w1Entered.signal()
            _ = releaseW1.wait(timeout: .now() + 5)
            if shouldCancel() { throw CancellationError() }
            return "deadbeef"
        }
        win2.zipWriterWithDigestForTesting = { _, dest, _, _ in
            try Data("WIN2".utf8).write(to: dest)
            return FeedbackAttachmentClient.digest(Data("WIN2".utf8))
        }
        var w1Done = false
        var w2Done = false
        win1.writePackageAsync(to: sharedDest, package: pkg) { _ in w1Done = true }
        XCTAssertEqual(w1Entered.wait(timeout: .now() + 3), .success)
        win2.writePackageAsync(to: sharedDest, package: pkg) { _ in w2Done = true }
        releaseW1.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { w1Done && w2Done })
        // Win1 must no longer claim "Preparing ZIP…"!
        let win1Texts = win1.window?.contentView?.subviews.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " ") ?? ""
        XCTAssertFalse(win1Texts.contains("Preparing ZIP"), "Superseded window must clear Preparing status: \(win1Texts)")
    }

    // MARK: - H12-15, H12-16, H12-17, H12-18: Quick Look election exact path, split self role, ledger retire & Settings retry

    func testH12_15_H12_16_H12_17_H12_18_QuickLookRegistrationHardening() throws {
        let appURL = isolation.rootDirectory.appendingPathComponent("Applications/FluxMarkdown.app")
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)

        // H12-15: Backup copy `-` row must NOT make installed `+` copy look disabled or issue `-e ignore`!
        let backupLine = "- \(QuickLookRegistration.identifier)(1.0) id date /Volumes/Backup\(extURL.path)"
        let installedLine = "+ \(QuickLookRegistration.identifier)(1.0) id date \(extURL.path)"
        var ignoreIssued = false
        let res15 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in 0 },
            orderSnapshotProvider: {
                // Force order failure to test whether rollback wrongly runs `-e ignore`!
                QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .unreadable, userHasOrdered: .absent)
            },
            runner: { _, args in
                if args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: "\(installedLine)\n\(backupLine)")
                }
                if args.contains("ignore") { ignoreIssued = true }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(res15.succeeded)
        XCTAssertFalse(ignoreIssued, "Backup volume `-` row must never trigger `-e ignore` rollback for enabled installed copy")

        // H12-16: Split association (viewer=FluxMarkdown, editor=E) where viewer changes to C reports .thirdPartyChanged!
        var liveViewer = "com.xykong.Markdown"
        let res16 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            captureEditors: { Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, "com.example.editor") }) },
            currentEditorProvider: { _ in "com.example.editor" },
            setEditorProvider: { _, _ in 0 },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true))
            },
            runner: { exe, args in
                if exe.hasSuffix("lsregister") {
                    liveViewer = "com.example.otherviewer" // concurrent change to C!
                }
                if args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: installedLine)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: "com.example.editor", viewer: liveViewer, editor: "com.example.editor")
            },
            setRoleHandlerProvider: { _, _, _ in 0 }
        )
        XCTAssertTrue(res16.succeeded)
        XCTAssertEqual(res16.editorVerificationStatus, .thirdPartyChanged, "Changed self viewer in split pair must report .thirdPartyChanged, not .preserved")

        // H12-17: Readable displayOrder mismatch (A -> T -> C) immediately retires wroteDisplayOrder in ledger!
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("ql-ledger-h12-17.json")
        let priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        setenv("FLUX_QL_CHANGE_LEDGER", ledgerURL.path, 1)
        defer {
            if let priorLedgerEnv {
                setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
            } else {
                unsetenv("FLUX_QL_CHANGE_LEDGER")
            }
        }
        var snapshotCalls = 0
        let res17 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in 0 },
            orderSnapshotProvider: {
                snapshotCalls += 1
                switch snapshotCalls {
                case 1: return QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .valid(["com.example.A"]), userHasOrdered: .valid(true))
                case 2: return QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .valid(["com.example.A"]), userHasOrdered: .valid(true))
                default:
                    // Verification sees external order C (diverged from target T)!
                    return QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .valid(["com.example.C"]), userHasOrdered: .valid(true))
                }
            },
            runner: { _, args in
                if args.contains("-m") { return RegistrationCommandResult(status: 0, output: installedLine) }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(res17.succeeded)
        let ledgerObj = try JSONSerialization.jsonObject(with: Data(contentsOf: ledgerURL)) as? [String: Any]
        XCTAssertEqual(ledgerObj?["wroteDisplayOrder"] as? Bool, false, "Diverged displayOrder verification mismatch must immediately retire ownership in ledger")

        // H12-18: Extension Settings launch failure retry re-attempts Settings, NEVER full repair!
        var repairCalls = 0
        var settingsOpenCalls = 0
        var failedResult = QuickLookRepairResult(errors: ["extension-election-rollback-failed"], warnings: [])
        failedResult.pluginElectionRollbackState = "pending"
        var capturedAlertRecovery: (() -> Void)?
        ErrorFeedback.alertPresenterForTesting = { _, _, _, recovery in
            capturedAlertRecovery = recovery
        }
        let pres = QuickLookRepairController.failurePresentation(
            for: failedResult,
            retry: { repairCalls += 1 },
            openExtensionSettings: { _ in settingsOpenCalls += 1; return false }
        )
        pres.recovery()
        XCTAssertEqual(settingsOpenCalls, 1)
        XCTAssertEqual(repairCalls, 0)
        // Clicking the failure alert's retry action calls Settings opener again, NOT repair!
        capturedAlertRecovery?()
        XCTAssertEqual(settingsOpenCalls, 2)
        XCTAssertEqual(repairCalls, 0, "Extension Settings failure retry MUST NEVER trigger full Quick Look repair")
    }

    // MARK: - H12-20, H12-21, H12-25, H12-28: Oversized page step-down, over-limit open error, live localization & all-skipped status

    @MainActor
    func testH12_20_H12_21_H12_25_H12_28_FollowUpSyncHardening() async throws {
        // 1. H12-20: Oversized (>4 MiB) per_page=100 page steps down to per_page=25 at page 1 and succeeds!
        let file = isolation.rootDirectory.appendingPathComponent("follow-h12-20.json")
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_500_000)
        var s = FeedbackFollowUpState()
        s.register(incident: id, date: t0)
        try s.associate(incident: id, candidates: [FeedbackIssue(number: 120, title: "BigPage", body: "", author: "me", createdAt: t0)], manual: true)
        try s.save(to: file)

        let iso = ISO8601DateFormatter()
        var requestedPerPages: [String] = []
        R12GitHubURLProtocol.handler = { req in
            let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let pp = q.first(where: { $0.name == "per_page" })?.value ?? "100"
            requestedPerPages.append(pp)
            if pp == "100" {
                // Return >4 MiB payload so BoundedGitHubStreamDelegate triggers responseTooLarge!
                return (200, [:], Data(repeating: 0x20, count: 4 * 1024 * 1024 + 1024))
            }
            let row: [[String: Any]] = [[
                "id": 501,
                "user": ["login": "dev"],
                "body": "Recovered with smaller page",
                "created_at": iso.string(from: t0.addingTimeInterval(60))
            ]]
            return (200, [:], try! JSONSerialization.data(withJSONObject: row))
        }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h12-20"), attachmentJobsProvider: { [] })
        ctrl.refresh(force: true)
        let done20 = await waitUntilAsync(timeout: 4.0) { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done20)
        await ctrl.waitForPersistenceForTesting()
        XCTAssertTrue(requestedPerPages.contains("100"))
        XCTAssertTrue(requestedPerPages.contains("25"), "Must step down to smaller per_page=25 after >4 MiB page")
        XCTAssertTrue(ctrl.state.unread.contains(where: { $0.reply.id == 501 }))

        // 2. H12-21 & H12-28: Over-limit Issue skipped -> all-skipped status (not "Replies checked") & failing openIssueURL records .browser failure!
        let file2 = isolation.rootDirectory.appendingPathComponent("follow-h12-28.json")
        let id2 = UUID()
        var s2 = FeedbackFollowUpState()
        s2.register(incident: id2, date: t0)
        try s2.associate(incident: id2, candidates: [FeedbackIssue(number: 121, title: "OverLimit", body: "", author: "me", createdAt: t0)], manual: true)
        s2.updateCommentCursor(
            incident: id2,
            issueNumber: 121,
            cursor: FeedbackCommentCursor(sinceISO: iso.string(from: t0), nextPage: 10000, overLimit: true)
        )
        try s2.save(to: file2)

        let ctrl2 = FeedbackFollowUpController(
            file: file2,
            session: session,
            openURL: { _ in false },
            defaults: makeIsolatedDefaults(label: "h12-28"),
            attachmentJobsProvider: { [] }
        )
        ctrl2.refresh(force: true)
        let done28 = await waitUntilAsync(timeout: 3.0) { !ctrl2.isRefreshingForTesting }
        XCTAssertTrue(done28)
        XCTAssertFalse(ctrl2.status.contains("Replies checked"), "All-skipped over-limit scan must not claim Replies checked: \(ctrl2.status)")
        XCTAssertNotNil(ctrl2.scopedFailures[.commentSyncLimit(id2)])

        let issueURL = URL(string: "https://github.com/xykong/flux-markdown/issues/121")!
        XCTAssertFalse(ctrl2.openIssueURL(issueURL, forIncident: id2))
        XCTAssertEqual(ctrl2.scopedFailures[.issueOpen(id2)]?.incident.kind, .browser)
        XCTAssertEqual(ctrl2.state.reports.first?.commentCursor?.isOverLimit, true, "Over-limit record must remain intact")

        // 3. H12-25: Live English -> Arabic language switch updates FollowUpFailure.message and GeneralFeedbackDraftStore.status!
        LocalizationManager.apply(languageCode: "en")
        let enFailureMsg = ctrl2.scopedFailures[.issueOpen(id2)]?.message ?? ""
        let genDraft = GeneralFeedbackDraftStore(languagePreferenceProvider: { LocalizationManager.activeLanguage ?? "en" })
        _ = genDraft.copyReport(using: { _ in true })
        let enCopyStatus = genDraft.localizedStatus
        XCTAssertEqual(enCopyStatus, "Report copied.")

        LocalizationManager.apply(languageCode: "ar")
        ctrl2.applyLocalizationToWindow()
        genDraft.refreshLocalizedStatus()
        let arFailureMsg = ctrl2.scopedFailures[.issueOpen(id2)]?.message ?? ""
        XCTAssertNotEqual(arFailureMsg, enFailureMsg, "FollowUpFailure.message must resolve dynamically in Arabic after live language switch")
        XCTAssertNotEqual(genDraft.localizedStatus, enCopyStatus, "GeneralFeedbackDraftStore status must resolve dynamically in Arabic")
        LocalizationManager.apply(languageCode: "en")
    }

    // MARK: - H12-22 & H12-26: Relaunch failure Quit order & history warning truthfulness

    @MainActor
    func testH12_22_And_H12_26_RelaunchFailureReplyOrderAndHistoryWarningWording() throws {
        // H12-22: Synchronous Quit inside relaunch-failure alert resolves pending termination with true
        // WITHOUT calling nested terminateApp() before completion!
        var events: [String] = []
        let coordQuit = AppRelaunchCoordinator(
            flushPreferencesDetailed: { cb in
                cb(.init(preferencesSaved: true, historySaved: true, historyUnreadableOnDisk: false))
            },
            launchReplacement: { _, cb in cb(false, NSError(domain: "Launch", code: 1)) },
            terminateApp: { events.append("terminateApp") },
            presentFailure: { _, _, recovery in
                events.append("presentFailure")
                recovery() // user chooses Quit FluxMarkdown synchronously
            },
            deferLaunchUntilTerminationConfirmed: true
        )
        coordQuit.requestRelaunch()
        XCTAssertTrue(waitUntil(timeout: 2.0) { coordQuit.hasPendingConfirmedRelaunch })
        events.removeAll()
        var quitCompletionValue: Bool?
        coordQuit.launchPendingReplacementAfterConfirmedTermination { ok in
            events.append("reply(\(ok))")
            quitCompletionValue = ok
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { quitCompletionValue != nil })
        XCTAssertEqual(events, ["presentFailure", "reply(true)"], "Quit choice must resolve pending termination affirmatively without nested terminateApp()")

        // Report / Close path -> resolves reply(false).
        var closeReply: Bool?
        let coordClose = AppRelaunchCoordinator(
            flushPreferencesDetailed: { cb in
                cb(.init(preferencesSaved: true, historySaved: true, historyUnreadableOnDisk: false))
            },
            launchReplacement: { _, cb in cb(false, NSError(domain: "Launch", code: 1)) },
            terminateApp: {},
            presentFailure: { _, _, _ in /* user clicks Close or Report */ },
            deferLaunchUntilTerminationConfirmed: true
        )
        coordClose.requestRelaunch()
        XCTAssertTrue(waitUntil(timeout: 2.0) { coordClose.hasPendingConfirmedRelaunch })
        coordClose.launchPendingReplacementAfterConfirmedTermination { closeReply = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { closeReply != nil })
        XCTAssertEqual(closeReply, false)

        // H12-26: Generic history write failure (historyUnreadableOnDisk == false) must NOT claim preserved file!
        var capturedGuidance: String?
        ErrorFeedback.alertPresenterForTesting = { _, guidance, _, _ in capturedGuidance = guidance }
        let coordHist = AppRelaunchCoordinator(
            flushPreferencesDetailed: { cb in
                cb(.init(preferencesSaved: true, historySaved: false, historyUnreadableOnDisk: false))
            },
            launchReplacement: { _, cb in cb(true, nil) },
            terminateApp: {}
        )
        coordHist.requestRelaunch()
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedGuidance != nil })
        XCTAssertFalse(capturedGuidance?.contains("preserved unchanged") == true, "Non-unreadable failure must not claim an existing file was preserved unchanged")
        XCTAssertTrue(capturedGuidance?.contains("could not be confirmed") == true)
    }

    // MARK: - H12-23: Non-empty position/placement stores never resolve symlinks synchronously on main thread

    @MainActor
    func testH12_23_UIThreadLookupsNeverResolveSymlinksWhenStoreHasUnrelatedPendingEntry() throws {
        let otherDoc = isolation.rootDirectory.appendingPathComponent("other.md")
        let activeDoc = isolation.rootDirectory.appendingPathComponent("active.md")
        try "# Other".write(to: otherDoc, atomically: true, encoding: .utf8)
        try "# Active".write(to: activeDoc, atomically: true, encoding: .utf8)

        let otherCanon = otherDoc.standardizedFileURL.resolvingSymlinksInPath().path
        let posID = DocumentPositionStore.shared.set(.line(5), for: otherDoc, canonicalPath: otherCanon)
        let searchID = DocumentPositionStore.searchRequests.set(.search, for: otherDoc, canonicalPath: otherCanon)
        let placement = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 100, y: 100, width: 800, height: 600), displayID: 1))
        let placeID = DocumentWindowPlacementStore.shared.set(placement, for: otherDoc, canonicalPath: otherCanon)
        defer {
            DocumentPositionStore.shared.discard(for: otherDoc, id: posID, canonicalPath: otherCanon)
            DocumentPositionStore.searchRequests.discard(for: otherDoc, id: searchID, canonicalPath: otherCanon)
            DocumentWindowPlacementStore.shared.discard(for: otherDoc, id: placeID, canonicalPath: otherCanon)
        }

        var mainThreadResolves = 0
        DocumentPositionStore.shared.onBlockingSymlinkResolveForTesting = { onMain in if onMain { mainThreadResolves += 1 } }
        DocumentPositionStore.searchRequests.onBlockingSymlinkResolveForTesting = { onMain in if onMain { mainThreadResolves += 1 } }
        DocumentWindowPlacementStore.shared.onBlockingSymlinkResolveForTesting = { onMain in if onMain { mainThreadResolves += 1 } }

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = makeIsolatedPreferences(label: "h12-23")

        coord.render(webView: webView, content: "# Active", fileURL: activeDoc, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false)
        coord.applyPendingPosition(in: webView, for: activeDoc, canonicalPath: nil)
        _ = WindowAccessor.applyPendingSearchPlacement(to: win, for: activeDoc, canonicalPath: nil)

        XCTAssertEqual(mainThreadResolves, 0, "Mounting/updating unrelated document with nonempty stores must NEVER resolve symlinks on main thread")
    }

    // MARK: - H12-27: Settings-history clear failure freezes separate history-clear incident without touching general draft

    @MainActor
    func testH12_27_SettingsHistoryClearFailureFreezesSeparateIncidentPreservingGeneralDraft() {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "My unrelated rendering bug report"
        let origID = store.trackingIncident.id

        store.applyClearSettingsHistoryResult(cleared: false, expectingIncidentID: origID, regenerate: {})
        XCTAssertEqual(store.notes, "My unrelated rendering bug report")
        XCTAssertEqual(store.trackingIncident.id, origID)
        let failure = store.settingsHistoryClearFailure
        XCTAssertNotNil(failure)
        XCTAssertEqual(failure?.incident.stage, "history-clear")
        XCTAssertNotEqual(failure?.incident.id, origID)

        store.applyClearSettingsHistoryResult(cleared: true, expectingIncidentID: origID, regenerate: {})
        XCTAssertNil(store.settingsHistoryClearFailure)
    }

    // MARK: - H12-29: --quicklook-diagnostics and --default-md-state invalid args emit localized guidance + incident URL across all 6 locales

    func testH12_29_DiagnosticCLIModesEmitLocalizedGuidanceAcrossAllSixLocales() {
        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        let expectedStages: [String: String] = [
            "--quicklook-diagnostics": "diagnostics-validate-arguments",
            "--default-md-state": "default-state-validate-arguments"
        ]
        for modeFlag in ["--quicklook-diagnostics", "--default-md-state"] {
            let parsed = CLIArgumentRouter.parse(["FluxMarkdown", modeFlag, "secret-extra-arg"])
            guard case .invalid(let msg, let mode) = parsed else {
                XCTFail("Expected .invalid for \(modeFlag) with extra argument")
                continue
            }
            XCTAssertEqual(mode, modeFlag)
            let expectedStage = expectedStages[modeFlag]!
            for loc in locales {
                let output = CLIErrorGuidance.formatInvalidInvocation(message: msg, mode: mode, languagePreference: loc)
                XCTAssertTrue(output.contains("Stage: \(expectedStage)"), "Missing stage for \(modeFlag) in \(loc)")
                XCTAssertTrue(output.contains("https://github.com/xykong/flux-markdown/issues/new"), "Missing report URL for \(modeFlag) in \(loc)")
                XCTAssertTrue(output.contains(modeFlag), "Usage guidance should name \(modeFlag) in \(loc)")
                XCTAssertFalse(output.contains("secret-extra-arg"), "Must not echo raw extra argument in \(loc)")
            }
        }
    }
}
