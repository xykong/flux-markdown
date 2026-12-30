import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round33HostMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func setHandler(_ newHandler: ((URLRequest) -> (Int, [String: String], Data))?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let h: ((URLRequest) -> (Int, [String: String], Data))?
        Self.lock.lock()
        h = Self.handler
        Self.lock.unlock()
        guard let h, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (status, headers, data) = h(req)
            if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            }
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 33 Wave R33-3 (Host App & CLI: H-01..H-23).
final class Round33HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r33-host")
        Round33HostMockProtocol.setHandler(nil)
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        AppDelegate.presentOpenFailureForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            for win in openedMaterialWindows {
                win.window?.isReleasedWhenClosed = false
                win.close()
            }
            openedMaterialWindows.removeAll()
            Self.resetMainActorHooks()
        }
        Round33HostMockProtocol.setHandler(nil)
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        AppDelegate.presentOpenFailureForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    @MainActor
    private static func resetMainActorHooks() {
        MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.shared.resetLimitsForTesting(maxGlobalPending: 2)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    private func makeIsolatedTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r33-host-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func writeUTF8(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @MainActor
    private func seedDiskSpillState(incidentID: UUID, sampleText: String, in spillDir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "sampleSlot": [
                "text": sampleText,
                "provenance": "sample",
                "resources": [],
            ],
            "activeModeIndex": 0,
            "includeDiagnostics": true,
            "diagnosticsEditRevision": 1,
            "diagnosticsContentRevision": 1,
            "explicitDiagnosticsChoice": false,
            "notes": "",
            "textEditRevision": 0,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        let url = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        try data.write(to: url)
        return url
    }

    private func makeIsolatedFollowUpDefaults(_ suffix: String) -> UserDefaults {
        let suite = "com.xykong.Markdown.tests.r33.\(suffix).\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    // MARK: - H-01 (P0): Stale earlier-session recovery row cannot reappear or discard live materials edits


    // MARK: - H-02 (P1): Saving oldest draft retains an alternate's excluded user-edited diagnostics


    // MARK: - H-03 (P1): Persistent material read error still allows explicit report-only recovery


    // MARK: - H-04 (P1): Current-version copy & save reject a sample edited while disk scan is in flight


    // MARK: - H-05 (P1): Failed final commit write preserves single disk-only file & sole unreadable file


    // MARK: - H-06 (P1): Failed-save writes verified intent marker before payload & preserves unowned well-formed payloads


    // MARK: - H-07 (P1): Archive export suppresses notes cleared or redacted in parent after closing materials window


    // MARK: - H-08 (P2): Delayed symlink open cannot overtake a newer request for the same symlink

    @MainActor
    func testH33_08_delayedSymlinkOpenCannotOvertakeNewerRequestForSameSymlink() throws {
        let tmp = try makeIsolatedTempDir("h08")
        let fileA = tmp.appendingPathComponent("a.md")
        let fileB = tmp.appendingPathComponent("b.md")
        let linkURL = tmp.appendingPathComponent("current.md")
        try writeUTF8("# Doc A\n", to: fileA)
        try writeUTF8("# Doc B\n", to: fileB)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileA)

        let canonA = DocumentOpenSupport.canonicalPhysicalPath(for: fileA)
        let canonB = DocumentOpenSupport.canonicalPhysicalPath(for: fileB)

        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()
        let delegate = AppDelegate()

        var resolveCallbacks: [(URL, (Result<(url: URL, canonicalPath: String), Error>) -> Void)] = []
        var openedURLs: [URL] = []
        var supersededCount = 0

        let urlReqA = try XCTUnwrap(DocumentOpenRequest.searchURL(
            for: linkURL,
            placement: SearchWindowPlacement(frame: NSRect(x: 100, y: 100, width: 600, height: 400), displayID: 1)
        ))
        let reqA = try XCTUnwrap(DocumentOpenRequest(url: urlReqA))
        delegate.handleDocumentOpenRequest(
            reqA,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { url, cb in resolveCallbacks.append((url, cb)) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )

        // Retarget same symlink to B and send request 2 WITHOUT Find.
        try FileManager.default.removeItem(at: linkURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileB)
        var compsB = URLComponents()
        compsB.scheme = "markdownpreview"
        compsB.host = "open"
        compsB.queryItems = [URLQueryItem(name: "path", value: linkURL.path)]
        let reqB = try XCTUnwrap(DocumentOpenRequest(url: try XCTUnwrap(compsB.url)))
        delegate.handleDocumentOpenRequest(
            reqB,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { url, cb in resolveCallbacks.append((url, cb)) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        XCTAssertEqual(resolveCallbacks.count, 2)

        // B finishes resolving FIRST -> opens B cleanly!
        resolveCallbacks[1].1(.success((url: fileB, canonicalPath: canonB)))
        XCTAssertEqual(openedURLs, [fileB])

        // Delayed request 1 finishes resolving to A AFTER B -> MUST be rejected as superseded!
        resolveCallbacks[0].1(.success((url: fileA, canonicalPath: canonA)))
        XCTAssertEqual(openedURLs, [fileB], "H33-08: Delayed symlink open for A must NOT open A after B")
        XCTAssertEqual(supersededCount, 1)
        XCTAssertNil(searchStore.peek(for: fileA, canonicalPath: canonA), "Superseded Find intent for A must not be queued")
        XCTAssertNil(placementStore.peekID(for: fileA, canonicalPath: canonA), "Superseded placement for A must not be queued")
    }

    // MARK: - H-09 (P2): Retrying position jump after renderer loss preserves target across reload

    @MainActor
    func testH33_09_retryingPositionJumpAfterRendererLossPreservesTarget() throws {
        let tmp = try makeIsolatedTempDir("h09")
        let doc = tmp.appendingPathComponent("jump.md")
        try writeUTF8("# Top\n\nline 42\n", to: doc)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: doc)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.setCanonicalFilePathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.positionNavigationTimeoutForTesting = 0.06
        var renderCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderCount += 1
        }

        // Initial mount.
        coord.render(
            webView: webView, content: "# Top\n\nline 42\n", fileURL: doc,
            viewMode: .preview, appearanceMode: .system, baseFontSize: 16,
            enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true,
            codeHighlightTheme: "github", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { renderCount == 1 && coord.isDOMMountedForTesting })

        // Let line-42 jump time out so Try Again notice appears.
        var attemptedLines: [Int] = []
        var answerJump = false
        coord.positionNavigatorForTesting = { pos, cb in
            if case .line(let n) = pos { attemptedLines.append(n) }
            if answerJump { cb(.success(true)) }
        }
        coord.navigateToExplicitPosition(.line(42), in: webView, for: doc, canonicalPath: canon, pendingID: nil)
        XCTAssertTrue(waitUntil {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        })
        let jumpNotice = try XCTUnwrap(
            webView.subviews.compactMap { $0 as? IncidentNotice }.first { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        )

        // Simulate renderer process termination (unmounts DOM & shows renderer notice).
        coord.webViewWebContentProcessDidTerminate(webView)
        XCTAssertFalse(coord.isDOMMountedForTesting)

        // User dismisses renderer notice and clicks Try Again on the revealed jump notice!
        answerJump = true
        jumpNotice.performRecoveryForTesting()

        // Complete renderer reconstruction & DOM mount -> queued one-shot target MUST execute line 42!
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.render(
            webView: webView, content: "# Top\n\nline 42\n", fileURL: doc,
            viewMode: .preview, appearanceMode: .system, baseFontSize: 16,
            enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true,
            codeHighlightTheme: "github", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 0
        )
        XCTAssertTrue(
            waitUntil { attemptedLines == [42, 42] },
            "H33-09: Retrying timed-out jump after renderer loss must jump to line 42 after reload; got \(attemptedLines)"
        )
    }

    // MARK: - H-10 (P2): Successful Find handoff retires prior Find failure without stripping position-jump notice

    @MainActor
    func testH33_10_successfulFindHandoffRetiresPriorFindFailureWithoutStrippingPositionJumpNotice() throws {
        let tmp = try makeIsolatedTempDir("h10")
        let doc = tmp.appendingPathComponent("find.md")
        try writeUTF8("# Find Test\n\nline 88\n", to: doc)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: doc)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.setCanonicalFilePathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.positionNavigationTimeoutForTesting = 0.06
        coord.searchOverlayWaitTimeoutForTesting = 0.06
        coord.searchEvaluationTimeoutForTesting = 0.06
        var renderCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderCount += 1
        }
        coord.render(
            webView: webView, content: "# Find Test\n\nline 88\n", fileURL: doc,
            viewMode: .preview, appearanceMode: .system, baseFontSize: 16,
            enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true,
            codeHighlightTheme: "github", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { renderCount == 1 && coord.isDOMMountedForTesting })

        // 1. Create an independent position-jump failure notice.
        coord.positionNavigatorForTesting = { _, _ in } // times out
        coord.navigateToExplicitPosition(.line(88), in: webView, for: doc, canonicalPath: canon, pendingID: nil)
        XCTAssertTrue(waitUntil {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        })

        // 2. Create a Find failure notice via showSearchExplicitly failing.
        coord.showSearchExplicitly(
            in: webView,
            allowOverlayWait: false,
            evaluator: { _, cb in cb(false, nil) }
        )
        XCTAssertTrue(waitUntil {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey == "document-find" }
        })

        // 3. Deliver a fresh successful Find handoff via showSearchExplicitly -> retires ONLY `document-find`!
        coord.showSearchExplicitly(
            in: webView,
            allowOverlayWait: false,
            evaluator: { _, cb in cb(true, nil) }
        )
        XCTAssertTrue(waitUntil {
            !webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey == "document-find" }
        }, "H33-10: Successful Find must retire prior document-find failure notice")
        XCTAssertTrue(
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true },
            "H33-10: Independent position-jump notice must NOT be stripped by Find success"
        )
    }

    // MARK: - H-11 (P2): Unavailable file-monitor polls surface deduplicated reload failure and recover

    @MainActor
    func testH33_11_unavailableFileMonitorPollTriggersReconciliationAndRecovers() throws {
        let tmp = try makeIsolatedTempDir("h11")
        let subDir = tmp.appendingPathComponent("guarded", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let doc = subDir.appendingPathComponent("watch.md")
        try writeUTF8("# Initial content\n", to: doc)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: subDir.path) }

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.pollingIntervalForTesting = 0.08
        var renderCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderCount += 1
        }
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.startFileMonitoringForTesting()
        coord.render(
            webView: webView, content: "# Initial content\n", fileURL: doc,
            viewMode: .preview, appearanceMode: .system, baseFontSize: 16,
            enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true,
            codeHighlightTheme: "github", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { renderCount >= 1 })

        // Revoke directory search permission so `stat` returns unavailable (EACCES) without a vnode write event.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: subDir.path)
        XCTAssertTrue(
            waitUntil(timeout: 3.0) {
                webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.incidentForTesting.kind == .reload }
            },
            "H33-11: Unavailable file-monitor poll must surface actionable reload failure notice"
        )
        let reloadNotices = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.incidentForTesting.kind == .reload }
        XCTAssertEqual(reloadNotices.count, 1, "Repeated unavailable polls must deduplicate to a single reload notice")

        // Restore directory search permission -> reconciliation succeeds and clears the reload notice!
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: subDir.path)
        XCTAssertTrue(
            waitUntil(timeout: 3.0) {
                !webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.incidentForTesting.kind == .reload }
            },
            "H33-11: Restoring directory access must reconcile cleanly and retire the reload failure notice"
        )
    }

    // MARK: - H-12 (P2): Bounded HTML assembly rejects when saturated and releases cancelled payloads immediately

    @MainActor
    func testH33_12_boundedHTMLAssemblyRejectsWhenSaturatedAndReleasesCancelledPayloads() {
        let coordinator = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.shared
        coordinator.resetLimitsForTesting(maxGlobalPending: 2)
        defer { coordinator.resetLimitsForTesting(maxGlobalPending: 2) }

        let emptySnapshot = LocalSchemeHandler.AuthorizedResourcesSnapshot(
            generation: 1,
            resources: [:],
            prefixAliases: [],
            limits: MarkdownImageDataCollector.Limits(maxImageCount: 10, maxImageBytes: 1024 * 1024, maxTotalBytes: 4 * 1024 * 1024)
        )
        let pkg = HTMLExportPackage(html: "<html>big-payload</html>", slots: [])
        let o1 = NSObject()
        let o2 = NSObject()
        let o3 = NSObject()
        let o4 = NSObject()
        let o5 = NSObject()
        let w1 = ObjectIdentifier(o1)
        let w2 = ObjectIdentifier(o2)
        let w3 = ObjectIdentifier(o3)
        let w4 = ObjectIdentifier(o4)
        let w5 = ObjectIdentifier(o5)
        defer { _ = (o1, o2, o3, o4, o5) }

        let worker1Started = DispatchSemaphore(value: 0)
        let worker2Started = DispatchSemaphore(value: 0)
        let releaseWorkers = DispatchSemaphore(value: 0)
        defer {
            releaseWorkers.signal()
            releaseWorkers.signal()
            _ = waitUntil(timeout: 2.0) {
                coordinator.activeWorkerCountForTesting == 0 && coordinator.pendingRequestCountForTesting == 0
            }
        }

        // Fill both active workers with blocked reads.
        let tok1 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box1 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w1, token: tok1, box: box1, work: {
            worker1Started.signal()
            _ = releaseWorkers.wait(timeout: .now() + 5.0)
        }, onCancelledOrBusy: { _ in })

        let tok2 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box2 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w2, token: tok2, box: box2, work: {
            worker2Started.signal()
            _ = releaseWorkers.wait(timeout: .now() + 5.0)
        }, onCancelledOrBusy: { _ in })

        XCTAssertEqual(worker1Started.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(worker2Started.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(coordinator.activeWorkerCountForTesting, 2)

        // Queue pending request for w3, then cancel its token -> PayloadBox MUST release immediately!
        let tok3 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box3 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        var w3Cancelled = false
        coordinator.enqueueOrRun(windowKey: w3, token: tok3, box: box3, work: {}, onCancelledOrBusy: { _ in w3Cancelled = true })
        XCTAssertEqual(coordinator.pendingRequestCountForTesting, 1)
        XCTAssertTrue(box3.hasPayloadForTesting)

        tok3.cancel()
        XCTAssertFalse(box3.hasPayloadForTesting, "H33-12: Cancelling a queued attempt must immediately release its HTML/resource payload")
        XCTAssertTrue(w3Cancelled)
        XCTAssertEqual(coordinator.pendingRequestCountForTesting, 0)

        // Fill the 2 global pending slots (w3 + w4), then verify w5 is refused BEFORE capturing another package!
        let tok3b = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box3b = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w3, token: tok3b, box: box3b, work: {}, onCancelledOrBusy: { _ in })

        let tok4 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box4 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w4, token: tok4, box: box4, work: {}, onCancelledOrBusy: { _ in })

        XCTAssertFalse(coordinator.canAdmitCapture(for: w5), "H33-12: New window must be rejected before capture when saturated")
        XCTAssertTrue(coordinator.canAdmitCapture(for: w3), "Existing window may still replace its own single pending slot")

        // Replacing w3's pending slot releases box3b immediately!
        let tok3c = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box3c = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        coordinator.enqueueOrRun(windowKey: w3, token: tok3c, box: box3c, work: {}, onCancelledOrBusy: { _ in })
        XCTAssertFalse(box3b.hasPayloadForTesting, "Replacing a window's pending request must immediately drop the superseded payload")
        XCTAssertEqual(coordinator.pendingRequestCountForTesting, 2)

        // Enqueueing for saturated w5 immediately rejects with busy=true and drops payload!
        let tok5 = MarkdownWebView.Coordinator.ExportAttemptCancellationToken()
        let box5 = MarkdownWebView.Coordinator.BoundedHTMLAssemblyCoordinator.PayloadBox(package: pkg, snapshot: emptySnapshot)
        var w5Busy = false
        coordinator.enqueueOrRun(windowKey: w5, token: tok5, box: box5, work: {}, onCancelledOrBusy: { busy in w5Busy = busy })
        XCTAssertTrue(w5Busy)
        XCTAssertFalse(box5.hasPayloadForTesting)

        tok3c.cancel()
        tok4.cancel()
    }

    // MARK: - H-13 (P2): CLI PDF success format is precomputed in memory with a literal fallback

    func testH33_13_cliPDFSuccessFormatPrecomputedWithLiteralFallback() {
        let enStrings = CLIErrorGuidance.precomputeTimeoutStrings(languagePreference: "en")
        XCTAssertTrue(enStrings.pdfExportedSuccessFormat.contains("%@"))
        XCTAssertEqual(String(format: enStrings.pdfExportedSuccessFormat, "/tmp/out.pdf"), "✅ PDF exported to: /tmp/out.pdf")

        let zhStrings = CLIErrorGuidance.precomputeTimeoutStrings(languagePreference: "zh-Hans")
        XCTAssertTrue(zhStrings.pdfExportedSuccessFormat.contains("%@"))
        XCTAssertTrue(String(format: zhStrings.pdfExportedSuccessFormat, "/tmp/out.pdf").contains("/tmp/out.pdf"))

        XCTAssertEqual(CLIErrorGuidance.pdfExportedSuccessFallbackFormat, "✅ PDF exported to: %@")
    }

    // MARK: - H-14 (P2): Malformed long options never echo inline operands to stderr

    func testH33_14_malformedLongOptionsNeverEchoInlineOperandsToStderr() {
        let cases: [([String], String)] = [
            (["FluxMarkdown", "--export-pdf=/Users/alice/secret-report.md"], "Usage: FluxMarkdown --export-pdf [--] <input.md> [output.pdf]"),
            (["FluxMarkdown", "--editor-state={\"secret\":\"token\"}"], "Option --editor-state requires a mode flag"),
            (["FluxMarkdown", "--register-only=/Users/alice/private.md"], "Unexpected arguments for --register-only"),
            (["FluxMarkdown", "--unknown-flag=/Users/alice/private-key.md"], "Unknown option: --unknown-flag"),
            (["FluxMarkdown", "--bad$flag=/Users/alice/secret.md"], "Unknown option: --<invalid>"),
        ]
        for (argv, expectedRaw) in cases {
            guard case .invalid(let message, _) = CLIArgumentRouter.parse(argv) else {
                XCTFail("Expected .invalid for \(argv)")
                continue
            }
            XCTAssertEqual(message, expectedRaw)
            XCTAssertFalse(message.contains("alice"), "Raw path must never appear in CLI error: \(message)")
            XCTAssertFalse(message.contains("secret"), "Inline operand must never appear in CLI error: \(message)")
            let localized = CLIErrorGuidance.localizeInvalidInvocationMessage(message, languagePreference: "en")
            XCTAssertFalse(localized.contains("alice"), "Localized stderr must never echo path: \(localized)")
            XCTAssertFalse(localized.contains("secret"), "Localized stderr must never echo operand: \(localized)")
        }
    }

    // MARK: - H-15 (P2): Failed materials scan preserves known rows and surfaces contextual notice + rescan


    // MARK: - H-16 (P2): Stalled recovered-draft discard unwinds on deadline and captures row-scoped ErrorIncident


    // MARK: - H-17 (P2): Two failed saves of identical text update destination & error while preserving diagnostics choice


    // MARK: - H-18 (P2): Startup promotion enforces maxFailedSaveIndexBytes and preserves prior index & markers


    // MARK: - H-19 (P2) & H-20 (P2): First saved alternate announces once; switching drafts clears prior ZIP banner


    // MARK: - H-21 (P3): Successful copy retry clears prior clipboard error while preserving unrelated warnings


    // MARK: - H-22 (P3): Dock badge updates immediately after opening last reply even if persistence fails


    // MARK: - H-23 (P3): Exclusion overflow shows manual-link state and avoids misleading Replies checked status

}
