import AppKit
import Foundation
import UniformTypeIdentifiers
import UserNotifications
import WebKit
import XCTest

private final class R13GitHubURLProtocol: URLProtocol {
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

final class Round13HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r13-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Markdown", isDirectory: true)
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        R13GitHubURLProtocol.reset()
        ErrorFeedback.alertPresenterForTesting = nil
        WebRendererHost.beforePDFExportPreflightHook = nil
        WebRendererHost.beforePDFDestinationProbeHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        MarkdownWebView.Coordinator.pdfDocumentOpenerForTesting = nil
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.zipInputLimitForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = nil
        AppDelegate.terminationPublicationFlusherForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        DestinationPublicationQueue.shared.canonicalPathResolverForTesting = nil
    }

    override func tearDown() {
        R13GitHubURLProtocol.reset()
        ErrorFeedback.alertPresenterForTesting = nil
        WebRendererHost.beforePDFExportPreflightHook = nil
        WebRendererHost.beforePDFDestinationProbeHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        MarkdownWebView.Coordinator.pdfDocumentOpenerForTesting = nil
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.zipInputLimitForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = nil
        AppDelegate.terminationPublicationFlusherForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        DestinationPublicationQueue.shared.canonicalPathResolverForTesting = nil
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

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R13GitHubURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func makeIsolatedDefaults(label: String) -> UserDefaults {
        let suite = "com.xykong.Markdown.r13.\(label).\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - H13-01 (P1): Transient spill read failure preserves spill file across fallback close and restores on retry

    @MainActor
    func testH13_01_TransientSpillReadFailurePreservesSpillAndRestoresOnReopen() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h13-01", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4096
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32768
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65536

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let oversizedText = String(repeating: "A", count: 8192)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: "small initial", originalURL: nil, provenance: "user-edited-sample", mode: "sample")

        let win1 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win1.isSpillRestoreInFlightForTesting })
        win1.setSourceTextForTesting(oversizedText)
        let dummyWindow = win1.window!
        // Oversized close runs spill asynchronously off-main, then closes window cleanly (H15-16).
        XCTAssertFalse(win1.windowShouldClose(dummyWindow))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win1.isSpillSaveInFlightForTesting && win1.isClosedForTesting })

        let spillFile = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillFile.path))

        // Simulate transient I/O read failure on reopen -> MUST NOT delete spill file!
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in
            throw CocoaError(.fileReadUnknown)
        }
        let win2 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win2.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(win2.hasProtectedUnreadableSpillForTesting)
        XCTAssertTrue(win2.isReportFailureVisibleForTesting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillFile.path), "Failed spill read must NEVER delete the spill file")

        // Closing the smaller fallback window MUST ALSO keep the protected spill file intact!
        XCTAssertTrue(win2.windowShouldClose(win2.window!))
        win2.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win2.window!))
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillFile.path), "Closing fallback editor must preserve protected unreadable spill")

        // Reopen once reads recover -> exact bytes restore cleanly while keeping durable disk copy
        // intact until explicit discard or durable replacement (H13-01, H20-03).
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        let win3 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win3.isSpillRestoreInFlightForTesting })
        XCTAssertFalse(win3.hasProtectedUnreadableSpillForTesting)
        XCTAssertEqual(win3.editorTextForTesting.utf8.count, oversizedText.utf8.count)
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillFile.path), "Durable disk copy must remain intact while restored draft is open")
        win3.window?.close()
    }

    // MARK: - H13-02: Quit defers for confirmed DestinationPublicationQueue writes and lets user cancel

    @MainActor
    func testH13_02_QuitDefersForPendingConfirmedSaveAndHonorsCancel() throws {
        let dest = isolation.rootDirectory.appendingPathComponent("confirmed-save.html")
        let queue = DestinationPublicationQueue.shared
        let resolveEntered = DispatchSemaphore(value: 0)
        let releaseResolve = DispatchSemaphore(value: 0)
        defer { releaseResolve.signal() }

        queue.canonicalPathResolverForTesting = { url in
            resolveEntered.signal()
            _ = releaseResolve.wait(timeout: .now() + 5)
            return url.standardizedFileURL.path
        }

        var writeRan = false
        queue.enqueueConfirmedWrite(to: dest) { _, done in
            writeRan = true
            try? Data("<html>ok</html>".utf8).write(to: dest)
            done()
        }
        XCTAssertEqual(resolveEntered.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(queue.hasPendingConfirmedWrites)

        // All other quit flags are clean; ONLY the pending confirmed write requires deferring termination.
        let delegate = AppDelegate()
        AppDelegate.terminationNeedsFlushOverrideForTesting = (prefs: false, followUp: false, telemetry: false)
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = queue.hasPendingConfirmedWrites
        AppDelegate.terminationFlushTimeoutForTesting = 0.08
        var cancelRequestedByUser = false
        AppDelegate.terminationFailureDeciderFullForTesting = { _, _, pubAndTelOK in
            cancelRequestedByUser = !pubAndTelOK
            return false // User cancels quitting!
        }

        let reply = delegate.applicationShouldTerminate(NSApp)
        XCTAssertEqual(reply, .terminateLater, "Quit must defer while a confirmed file write is in flight")
        XCTAssertTrue(waitUntil(timeout: 2.0) { cancelRequestedByUser })

        // Release blocked resolver -> confirmed write finishes cleanly!
        releaseResolve.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { writeRan && !queue.hasPendingConfirmedWrites })
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
    }

    // MARK: - H13-03: Termination freeze blocks completing manual Issue link and thaws on cancel

    @MainActor
    func testH13_03_FreezeForTerminationDefersInFlightManualLinkUntilThawed() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h13-03.json")
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_500_000)
        var s = FeedbackFollowUpState()
        s.register(incident: id, date: t0)
        try s.save(to: file)

        let fetchLock = NSLock()
        var fetchEntered = false
        let releaseFetch = DispatchSemaphore(value: 0)
        defer { releaseFetch.signal() }
        var fetchCount = 0
        let iso = ISO8601DateFormatter()
        R13GitHubURLProtocol.handler = { req in
            fetchLock.lock()
            fetchCount += 1
            let isFirst = (fetchCount == 1)
            if isFirst { fetchEntered = true }
            fetchLock.unlock()
            if isFirst {
                _ = releaseFetch.wait(timeout: .now() + 5)
            }
            if req.url?.path.hasSuffix("/issues/88") == true {
                let obj: [String: Any] = [
                    "number": 88,
                    "title": "Linked Issue",
                    "body": "Incident: \(id.uuidString)",
                    "user": ["login": "reporter"],
                    "created_at": iso.string(from: t0),
                ]
                return (200, [:], try! JSONSerialization.data(withJSONObject: obj))
            }
            return (200, [:], Data("[]".utf8))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h13-03"), attachmentJobsProvider: { [] })

        // Start manual link, hold its fetch, then freeze for relaunch/termination!
        ctrl.link("https://github.com/xykong/flux-markdown/issues/88", incident: id)
        let reachedFetch = await waitUntilAsync(timeout: 3.0) {
            fetchLock.lock(); defer { fetchLock.unlock() }
            return fetchEntered
        }
        XCTAssertTrue(reachedFetch)
        ctrl.freezeForTermination()
        releaseFetch.signal()
        _ = await waitUntilAsync(timeout: 0.2) { false }

        // While frozen, the completing manual link MUST NOT mutate state or queue a late write!
        XCTAssertNil(ctrl.state.reports.first(where: { $0.incident == id })?.issue)
        XCTAssertFalse(ctrl.hasPendingTerminationPersistence)

        // When relaunch/quit is cancelled and thawed, the deferred manual link resumes and links #88!
        ctrl.thawAfterCancelledTermination()
        let linked = await waitUntilAsync(timeout: 3.0) {
            ctrl.state.reports.first(where: { $0.incident == id })?.issue?.number == 88
        }
        XCTAssertTrue(linked, "Thawing after cancelled termination must resume deferred manual link")
    }

    // MARK: - H13-04: One stalled drop provider times out cleanly without blocking valid dropped files

    func testH13_04_StalledDropProviderDoesNotBlockValidFileInBatch() throws {
        let validURL = isolation.rootDirectory.appendingPathComponent("good.md")
        try "# Good\n".write(to: validURL, atomically: true, encoding: .utf8)

        let pGood = NSItemProvider()
        let pStalled = NSItemProvider()
        let stalledProgress = Progress(totalUnitCount: 1)
        var lateCallbackForStalled: ((NSSecureCoding?, Error?) -> Void)?

        var resolvedURLs: [URL] = []
        var resolvedFailures: [(error: Error, url: URL?)] = []
        var finished = false

        WelcomeView.resolveDroppedProviders([pGood, pStalled], timeout: 0.08, loader: { provider, cb in
            if provider === pGood {
                cb(validURL as NSURL, nil)
                return nil
            } else {
                lateCallbackForStalled = cb
                return stalledProgress
            }
        }) { urls, failures in
            resolvedURLs = urls
            resolvedFailures = failures
            finished = true
        }

        XCTAssertTrue(waitUntil(timeout: 2.0) { finished })
        XCTAssertEqual(resolvedURLs, [validURL], "Valid dropped file must still open despite stalled sibling provider")
        XCTAssertEqual(resolvedFailures.count, 1, "Stalled provider must be accounted for in batch failures")
        XCTAssertTrue(stalledProgress.isCancelled, "Timed-out provider progress should be cancelled")

        // Late callback from timed-out provider must be ignored cleanly (no crash or double leave).
        lateCallbackForStalled?(validURL as NSURL, nil)
    }

    // MARK: - H13-05 & H17-35: Click on previous document A during A->B rebind gap does not resolve against B's folder

    @MainActor
    func testH13_05_LinkClickDuringRebindGapIsRejectedBeforeNewDOMCommits() throws {
        let dirA = isolation.rootDirectory.appendingPathComponent("dirA", isDirectory: true)
        let dirB = isolation.rootDirectory.appendingPathComponent("dirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let docA = dirA.appendingPathComponent("a.md")
        let docB = dirB.appendingPathComponent("b.md")
        let notesB = dirB.appendingPathComponent("notes.md")
        try "# A".write(to: docA, atomically: true, encoding: .utf8)
        try "# B".write(to: docB, atomically: true, encoding: .utf8)
        try "# B notes".write(to: notesB, atomically: true, encoding: .utf8)

        let webView = ResizableWKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = isolation.preference
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# A", fileURL: docA, appearanceMode: .light, resolvedTheme: "default")

        var openedURLs: [URL] = []
        coord.documentOpenerForTesting = { url, done in
            openedURLs.append(url)
            done(nil)
        }

        // Rebind coordinator to docB while holding B's render JS evaluation until we explicitly release it.
        var heldRenderCompletion: ((Result<Any, Error>) -> Void)?
        var heldRenderScript: String?
        coord.renderJavaScriptEvaluatorForTesting = { script, completion in
            if script.contains("renderMarkdown") {
                heldRenderScript = script
                heldRenderCompletion = completion
            } else {
                completion(.success(true))
            }
        }
        coord.render(
            webView: webView,
            content: "# B",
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
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { heldRenderCompletion != nil },
            "Held B render must actually reach the injected JavaScript evaluator"
        )
        XCTAssertTrue(heldRenderScript?.contains("renderMarkdown") == true)

        // Click a relative link `notes.md` still visible from A's DOM -> MUST be ignored (0 opens, 0 alerts)!
        var alertPresented = false
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in alertPresented = true }
        coord.handleLinkClickForTesting(href: "notes.md")
        _ = waitUntil(timeout: 0.15) { !openedURLs.isEmpty }
        XCTAssertTrue(openedURLs.isEmpty, "Link click during A->B transition gap must open ZERO documents; opened \(openedURLs)")
        XCTAssertFalse(alertPresented)
        XCTAssertFalse(webView.subviews.contains { $0 is IncidentNotice })

        // Now let B's render commit and click `notes.md` again -> MUST open B/notes.md exactly once!
        heldRenderCompletion?(.success(true))
        // Extract the staged generation from the renderMarkdown call or settle DOM commit.
        if let script = heldRenderScript,
           let range = script.range(of: #""generation":"([^"]+)""#, options: .regularExpression) {
            let token = String(script[range]).replacingOccurrences(of: "\"generation\":\"", with: "").replacingOccurrences(of: "\"", with: "")
            coord.handleDOMCommittedForTesting(generation: token)
        } else {
            coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# B", fileURL: docB, appearanceMode: .light, resolvedTheme: "default")
        }
        coord.handleLinkClickForTesting(href: "notes.md")
        XCTAssertTrue(waitUntil(timeout: 2.0) { openedURLs.count == 1 })
        XCTAssertEqual(openedURLs.map { $0.standardizedFileURL.resolvingSymlinksInPath().path },
                       [notesB.standardizedFileURL.resolvingSymlinksInPath().path],
                       "After B commits, relative link notes.md must open B/notes.md exactly once")
    }

    // MARK: - H13-06: Same-file reload scope promotion preserves pending Find request when Help closes before render finishes

    @MainActor
    func testH13_06_SameFileReloadScopePromotionRetainsPendingFindRequest() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("find-h13-06.md")
        try "# Find Me\n".write(to: doc, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: doc)

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let coord = MarkdownWebView.Coordinator()
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Find Me\n", fileURL: doc, appearanceMode: .light, resolvedTheme: "default")

        let reqID = DocumentPositionStore.searchRequests.set(.search, for: doc, canonicalPath: canon)
        defer { DocumentPositionStore.searchRequests.discard(for: doc, id: reqID, canonicalPath: canon, allowBlockingResolve: false) }

        var waitCallback: ((Result<Any, Error>) -> Void)?
        var findAttempts = 0
        coord.attemptPendingSearch(
            in: webView,
            for: doc,
            requestID: reqID,
            canonicalPath: canon,
            evaluator: { _, cb in
                findAttempts += 1
                // First attempt sees Help overlay blocking search (`false`); later attempt succeeds (`true`).
                cb(findAttempts > 1, nil)
            },
            waitEvaluator: { _, cb in
                waitCallback = cb
            }
        )
        XCTAssertNotNil(waitCallback)

        // Promote a NEW scope (simulating `domCommitted` during same-file reload before final render completes).
        let newGen = coord.stageDocumentScopeForTesting()
        coord.handleDOMCommittedForTesting(generation: newGen)

        // User closes Help NOW (before new render installs waiter 2): pending Find request MUST stay alive!
        waitCallback?(.success(true))
        XCTAssertTrue(
            findAttempts >= 2 || DocumentPositionStore.searchRequests.peek(for: doc, canonicalPath: canon, allowBlockingResolve: false)?.id == reqID,
            "Pending Find request must NOT be discarded solely due to same-file scope promotion"
        )
    }

    // MARK: - H13-07: Failed or timed-out theme update blocks HTML export until recovered

    @MainActor
    func testH13_07_FailedOrTimedOutThemeUpdateBlocksStaleThemeExport() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("theme-h13-07.md")
        try "# Theme\n".write(to: doc, atomically: true, encoding: .utf8)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let coord = MarkdownWebView.Coordinator()
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)

        // Case 1: JS evaluation error on fast-path theme switch to dark -> export MUST stay blocked!
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Theme\n", fileURL: doc, appearanceMode: .light, resolvedTheme: "light")
        coord.themeJavaScriptEvaluatorForTesting = { _, cb in
            cb(nil, NSError(domain: WKErrorDomain, code: 4))
        }
        coord.render(
            webView: webView,
            content: "# Theme\n",
            fileURL: doc,
            viewMode: .preview,
            appearanceMode: .dark,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false
        )
        XCTAssertTrue(coord.hasPendingThemeUpdateForTesting, "Failed theme update must mark theme uncommitted for export")

        // Case 2: Theme watchdog timeout -> export MUST stay blocked!
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Theme\n", fileURL: doc, appearanceMode: .light, resolvedTheme: "light")
        coord.themeTimeoutForTesting = 0.06
        coord.themeJavaScriptEvaluatorForTesting = { _, _ in /* stall forever */ }
        coord.render(
            webView: webView,
            content: "# Theme\n",
            fileURL: doc,
            viewMode: .preview,
            appearanceMode: .dark,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { webView.subviews.compactMap({ $0 as? IncidentNotice }).contains { $0.failureKind == .renderer } })
        XCTAssertTrue(coord.hasPendingThemeUpdateForTesting, "Timed-out theme update must keep export blocked until recovered")
    }

    // MARK: - H13-08: CLI cancels stalled destination probe before commit AND bounds stalled final commit

    func testH13_08_CLIHandlesStalledDestinationProbeAndStalledFinalCommit() throws {
        // 1. Stalled destination probe runs BEFORE `.committing` -> single real timer cancels cleanly!
        let input = isolation.rootDirectory.appendingPathComponent("in.md")
        let output = isolation.rootDirectory.appendingPathComponent("out.pdf")
        let staging = isolation.rootDirectory.appendingPathComponent(".flux-pdf-probe.pdf")
        try "# CLI\n".write(to: input, atomically: true, encoding: .utf8)
        try Data("%PDF-1.4".utf8).write(to: staging)

        let arbiter1 = PDFPublicationArbiter()
        var exit1: Int32?
        let cli1 = CLIExporter(rawInputPath: input.path, rawOutputPath: output.path, timeoutSeconds: 0.12) { code in
            exit1 = code
        }
        cli1.attachPrintArbiterForTesting(arbiter1, cancelCleanup: {})
        cli1.armWallClockDeadline()

        let probeLock = NSLock()
        var probeEntered = false
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        WebRendererHost.beforePDFDestinationProbeHook = {
            probeLock.lock(); probeEntered = true; probeLock.unlock()
            _ = releaseProbe.wait(timeout: .now() + 5)
        }
        let runner1 = PDFPrintOperationRunner(
            stagingURL: staging,
            destinationURL: output,
            protectedInputURLs: [input],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "test.h13-08.probe"),
            arbiter: arbiter1,
            beginCommit: nil,
            onCommitSettledOffMain: { ok in cli1.completePrintForTesting(succeeded: ok) },
            completion: { _ in }
        )
        let dummyOp = NSPrintOperation(view: NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10)))
        runner1.printOperationDidRun(dummyOp, success: true, contextInfo: nil)

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            probeLock.lock(); defer { probeLock.unlock() }
            return probeEntered
        })
        XCTAssertTrue(waitUntil(timeout: 2.0) { exit1 != nil }, "Real CLI timer MUST cancel a stalled destination probe")
        XCTAssertEqual(exit1, 1)
        XCTAssertTrue(arbiter1.isCancelled)
        WebRendererHost.beforePDFDestinationProbeHook = nil
        releaseProbe.signal()

        // 2. Stalled final replaceItemAt inside `.committing` -> bounded commit watchdog settles with indeterminate failure!
        let arbiter2 = PDFPublicationArbiter()
        XCTAssertTrue(arbiter2.tryBeginCommit())
        var exit2: Int32?
        let cli2 = CLIExporter(rawInputPath: input.path, rawOutputPath: output.path, timeoutSeconds: 0.08) { code in
            exit2 = code
        }
        cli2.commitWatchdogGraceSecondsForTesting = 0.08
        cli2.attachPrintArbiterForTesting(arbiter2, cancelCleanup: {})
        cli2.armWallClockDeadline()

        XCTAssertTrue(waitUntil(timeout: 2.0) { exit2 != nil }, "Stalled final commit must settle via bounded commit watchdog instead of hanging forever")
        XCTAssertEqual(exit2, 1)
    }

    // MARK: - H13-10: Teardown during PDF printing delivers one detached failure, retires deferred renders, releases ticket

    @MainActor
    func testH13_10_TeardownDuringPDFPrintDeliversDetachedFailureWithoutRenderingIntoDismantledView() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("pdf-teardown.md")
        let dest = isolation.rootDirectory.appendingPathComponent("pdf-teardown.pdf")
        try "# PDF\n".write(to: doc, atomically: true, encoding: .utf8)

        let hostWindow = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.alphaValue = 0
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        hostWindow.contentView = webView
        let coord = MarkdownWebView.Coordinator()
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# PDF\n", fileURL: doc, appearanceMode: .light, resolvedTheme: "default")
        coord.pdfSavePanelProviderForTesting = { _, size, cb in cb(dest, size) }
        coord.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }

        var heldPrintFinish: ((Bool) -> Void)?
        var capturedTicket: DestinationPublicationQueue.Ticket?
        coord.pdfPrintOperationRunnerForTesting = { _, ticket, finish in
            capturedTicket = ticket
            heldPrintFinish = finish
        }
        var renderCallsAfterExport = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            renderCallsAfterExport += 1
            cb(.success(["status": "completed"]))
        }

        var detachedIncidents: [ErrorIncident] = []
        ErrorFeedback.alertPresenterForTesting = { incident, _, _, _ in
            detachedIncidents.append(incident)
        }

        coord.triggerExportPDFForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { heldPrintFinish != nil })
        XCTAssertNotNil(capturedTicket)

        // Queue a deferred render while PDF export is active, then tear down!
        coord.render(
            webView: webView,
            content: "# Updated while printing\n",
            fileURL: doc,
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
        coord.teardown(webView: webView)

        XCTAssertEqual(detachedIncidents.count, 1, "Teardown during in-flight PDF print must deliver ONE detached failure")
        XCTAssertEqual(detachedIncidents.first?.kind, .exportPDF)
        XCTAssertEqual(renderCallsAfterExport, 0, "Teardown must retire deferred renders instead of rendering into dismantled view")
        XCTAssertFalse(webView.subviews.contains { $0 is IncidentNotice }, "Teardown must not attach notice to dying view")
        XCTAssertEqual(DestinationPublicationQueue.shared.inFlightTicketCountForTesting, 0, "Destination ticket must be released on teardown")
        // Late callback from held runner must be ignored.
        heldPrintFinish?(false)
        XCTAssertEqual(detachedIncidents.count, 1)
    }

    // MARK: - H13-11, H13-12, H13-13: Discard Edits no-rewrite, Plain Text save >20 MiB, 64 MiB spill cap fail-closed

    @MainActor
    func testH13_11_12_13_MaterialWindowDiscardPlainTextAndSpillBudget() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h13-11", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4096
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 24576
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 20480
        FeedbackMaterialWindow.zipInputLimitForTesting = 3072

        // H13-11: First spill fails transiently, writes recover while alert open, user picks Discard Edits -> ZERO spill written!
        var spillWrites = 0
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            spillWrites += 1
            if spillWrites == 1 { throw CocoaError(.fileWriteUnknown) }
            try PrivateFileWriter.writeAtomic(data, to: url)
        }
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .discardAndClose }

        let incident11 = ErrorIncident(kind: .renderer, source: .app)
        let draft11 = IncidentDraft(incident11)
        let win11 = FeedbackMaterialWindow(draft11)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win11.isSpillRestoreInFlightForTesting })
        win11.setSourceTextForTesting(String(repeating: "D", count: 6144))
        XCTAssertFalse(win11.windowShouldClose(win11.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win11.isSpillSaveInFlightForTesting && win11.isClosedForTesting })
        XCTAssertEqual(spillWrites, 1, "Discard Edits must NOT retry spill write in windowWillClose")
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillDir.appendingPathComponent("\(incident11.id.uuidString).json").path))

        // Normal successful oversized close must write spill ONLY ONCE (not twice!).
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            spillWrites += 1
            try PrivateFileWriter.writeAtomic(data, to: url)
        }
        spillWrites = 0
        let incidentOnce = ErrorIncident(kind: .renderer, source: .app)
        let winOnce = FeedbackMaterialWindow(IncidentDraft(incidentOnce))
        XCTAssertTrue(waitUntil(timeout: 2.0) { !winOnce.isSpillRestoreInFlightForTesting })
        winOnce.setSourceTextForTesting(String(repeating: "O", count: 6144))
        XCTAssertFalse(winOnce.windowShouldClose(winOnce.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !winOnce.isSpillSaveInFlightForTesting && winOnce.isClosedForTesting })
        XCTAssertEqual(spillWrites, 1, "Successful oversized close must write spill exactly once")

        // H13-12: Single >ZIP-cap sample offers Save Plain Text (NOT ZIP) and saves full bytes locally!
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        var win12Prompted = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            win12Prompted = true
            return .keepOpen
        }
        let win12 = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app)))
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win12.isSpillRestoreInFlightForTesting })
        let sample25 = String(repeating: "P", count: 6144)
        // Force spill failure to trigger close recovery choice:
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        win12.setSourceTextForTesting(sample25)
        XCTAssertFalse(win12.windowShouldClose(win12.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win12.isSpillSaveInFlightForTesting && win12Prompted })
        XCTAssertFalse(FeedbackMaterialWindow.lastOversizedCloseOfferedZIPForTesting, ">20 MiB single sample must not offer doomed ZIP action")
        XCTAssertTrue(FeedbackMaterialWindow.lastOversizedCloseOfferedPlainTextForTesting, ">20 MiB single sample must offer Save Plain Text")

        let plainDest = isolation.rootDirectory.appendingPathComponent("oversized-draft.md")
        win12.savePlainTextDestinationProviderForTesting = { plainDest }
        var plainOK: Bool?
        win12.savePlainTextDraftForTesting { plainOK = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { plainOK == true })
        XCTAssertEqual(try Data(contentsOf: plainDest).count, sample25.utf8.count)
        XCTAssertEqual(win12.statusBannerToneForTesting, .success)

        // H13-13: Undeletable existing 12 KiB spill blocks committing second 12 KiB spill (>20 KiB cap)!
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        let spillDir13 = isolation.rootDirectory.appendingPathComponent("spill-h13-13", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir13, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir13
        let existingSpill = spillDir13.appendingPathComponent("\(UUID().uuidString).json")
        try Data(repeating: 0x41, count: 12288).write(to: existingSpill)

        FeedbackMaterialWindow.spillFileRemoverForTesting = { _ in throw CocoaError(.fileWriteNoPermission) }
        var win13Prompted = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            win13Prompted = true
            return .keepOpen
        }
        let inc13 = ErrorIncident(kind: .renderer, source: .app)
        let win13 = FeedbackMaterialWindow(IncidentDraft(inc13))
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win13.isSpillRestoreInFlightForTesting })
        win13.setSourceTextForTesting(String(repeating: "B", count: 12288))
        XCTAssertFalse(win13.windowShouldClose(win13.window!), "Undeletable old entry exceeding 64 MiB budget must fail closed and keep window open")
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win13.isSpillSaveInFlightForTesting && win13Prompted })
        XCTAssertFalse(win13.isClosedForTesting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillDir13.appendingPathComponent("\(inc13.id.uuidString).json").path))

        // Failed directory listing must also fail closed!
        win13Prompted = false
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in throw CocoaError(.fileReadNoPermission) }
        XCTAssertFalse(win13.windowShouldClose(win13.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win13.isSpillSaveInFlightForTesting && win13Prompted })
        XCTAssertFalse(win13.isClosedForTesting)
    }

    // MARK: - H13-14 & H13-15: Restarted discovery revalidates page 1 AND applies page-size ladder to probes

    @MainActor
    func testH13_14_RestartedDiscoveryRevalidatesPage1AndDetectsShiftedDuplicate() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h13-14.json")
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_600_000)
        let iso = ISO8601DateFormatter()
        let sinceISO = iso.string(from: t0.addingTimeInterval(-300))

        var s = FeedbackFollowUpState()
        s.register(incident: id, date: t0)
        // Seed a resumable cursor whose head will drift so discovery restarts from page 1.
        s.updateDiscoveryProgress(
            incident: id,
            progress: FeedbackDiscoveryProgress(
                sinceISO: sinceISO,
                nextPage: 2,
                firstIssueNumber: 999,
                firstIssueUpdatedAt: iso.string(from: t0),
                lastPageLastIssueNumber: 900,
                lastPageLastIssueUpdatedAt: iso.string(from: t0),
                scanGeneration: 1,
                perPage: 2
            )
        )
        try s.save(to: file)

        // Track phase: before page 2 is fetched, page 1 has [match #10, filler #20] and page 2 has [match #30, filler #40].
        // When page 2 is requested, delete filler #20 so match #30 shifts onto page 1 (row 2)!
        // Without revalidating page 1, concatenating old page 1 + shifted page 2 ([filler #40]) would see ONLY #10!
        var shifted = false
        func row(_ num: Int, body: String) -> [String: Any] {
            ["number": num, "title": "Issue \(num)", "body": body, "user": ["login": "u"], "created_at": iso.string(from: t0), "updated_at": iso.string(from: t0.addingTimeInterval(Double(num)))]
        }
        R13GitHubURLProtocol.handler = { req in
            let q = req.url?.query ?? ""
            if q.contains("page=1") {
                let rows = shifted
                    ? [row(10, body: "Incident: \(id.uuidString)"), row(30, body: "Incident: \(id.uuidString)")]
                    : [row(10, body: "Incident: \(id.uuidString)"), row(20, body: "unrelated")]
                let link = "<https://api.github.com/repos/xykong/flux-markdown/issues?page=2>; rel=\"next\""
                return (200, ["Link": link], try! JSONSerialization.data(withJSONObject: rows))
            }
            if q.contains("page=2") {
                shifted = true
                let rows = [row(40, body: "unrelated")]
                return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
            }
            return (200, [:], Data("[]".utf8))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h13-14"), attachmentJobsProvider: { [] })
        ctrl.discoveryMaxPagesPerBatchForTesting = 4
        ctrl.refresh(force: true)

        let settled = await waitUntilAsync(timeout: 3.0) { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(settled)
        XCTAssertNil(ctrl.state.reports.first(where: { $0.incident == id })?.issue, "Ambiguous shifted duplicate MUST NOT auto-link #10")
    }

    @MainActor
    func testH13_15_OversizedDiscoveryProbesStepDownPerPageAndRestartFromPage1() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h13-15.json")
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_610_000)
        let iso = ISO8601DateFormatter()
        let sinceISO = iso.string(from: t0.addingTimeInterval(-300))

        var s = FeedbackFollowUpState()
        s.register(incident: id, date: t0)
        s.updateDiscoveryProgress(
            incident: id,
            progress: FeedbackDiscoveryProgress(
                sinceISO: sinceISO,
                nextPage: 21,
                firstIssueNumber: 500,
                firstIssueUpdatedAt: iso.string(from: t0),
                lastPageLastIssueNumber: 400,
                lastPageLastIssueUpdatedAt: iso.string(from: t0),
                scanGeneration: 1,
                perPage: 100
            )
        )
        try s.save(to: file)

        var seenPerPages: [Int] = []
        R13GitHubURLProtocol.handler = { req in
            let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
            let pp = Int(comps?.queryItems?.first(where: { $0.name == "per_page" })?.value ?? "100") ?? 100
            seenPerPages.append(pp)
            if pp == 100 {
                // Exceed the 4 MiB response cap on page-1 head probe!
                return (200, [:], Data(repeating: 0x20, count: 4 * 1024 * 1024 + 64))
            }
            let rows: [[String: Any]] = [[
                "number": 505,
                "title": "Matched",
                "body": "Incident: \(id.uuidString)",
                "user": ["login": "u"],
                "created_at": iso.string(from: t0),
                "updated_at": iso.string(from: t0),
            ]]
            return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h13-15"), attachmentJobsProvider: { [] })
        ctrl.refresh(force: true)

        let linked = await waitUntilAsync(timeout: 3.0) {
            ctrl.state.reports.first(where: { $0.incident == id })?.issue?.number == 505
        }
        XCTAssertTrue(linked, "Oversized head probe must step down per_page and discover #505")
        XCTAssertTrue(seenPerPages.contains(100))
        XCTAssertTrue(seenPerPages.contains(25))
    }

    // MARK: - H13-16: Comment cursor lacking lastPageLastCommentID normalizes to page 1

    @MainActor
    func testH13_16_CommentCursorWithoutBoundaryIDRestartsFromPage1() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h13-16.json")
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_620_000)
        let iso = ISO8601DateFormatter()
        let sinceISO = iso.string(from: t0.addingTimeInterval(-1))

        var s = FeedbackFollowUpState()
        s.register(incident: id, date: t0)
        try s.associate(incident: id, candidates: [FeedbackIssue(number: 61, title: "Comments", body: "", author: "reporter", createdAt: t0)], manual: true)
        // Saved cursor at nextPage=2 WITHOUT lastPageLastCommentID!
        s.updateCommentCursor(
            incident: id,
            issueNumber: 61,
            cursor: FeedbackCommentCursor(sinceISO: sinceISO, nextPage: 2, lastPageLastCommentID: nil, scanGeneration: 1, perPage: 2)
        )
        try s.save(to: file)

        // Reply #101 shifted onto page 1, reply #102 is on page 2.
        R13GitHubURLProtocol.handler = { req in
            let q = req.url?.query ?? ""
            if q.contains("page=1") {
                let rows: [[String: Any]] = [[
                    "id": 101, "user": ["login": "maintainer"], "body": "Shifted reply 101",
                    "created_at": iso.string(from: t0.addingTimeInterval(60))
                ]]
                let link = "<https://api.github.com/repos/xykong/flux-markdown/issues/61/comments?page=2>; rel=\"next\""
                return (200, ["Link": link], try! JSONSerialization.data(withJSONObject: rows))
            }
            let rows: [[String: Any]] = [[
                "id": 102, "user": ["login": "maintainer"], "body": "Reply 102",
                "created_at": iso.string(from: t0.addingTimeInterval(300))
            ]]
            return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h13-16"), attachmentJobsProvider: { [] })
        ctrl.refresh(force: true)

        let settled = await waitUntilAsync(timeout: 3.0) { !ctrl.isRefreshingForTesting && ctrl.state.unread.count == 2 }
        XCTAssertTrue(settled, "Both shifted reply 101 and reply 102 must be discovered when cursor lacks boundary ID")
        XCTAssertEqual(Set(ctrl.state.unread.map(\.reply.id)), Set([101, 102]))
    }

    // MARK: - H13-17: Late success for older reply A does NOT clear newer reply B's notification failure

    @MainActor
    func testH13_17_LateSuccessForOlderReplyDoesNotClearNewerNotificationFailure() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h13-17.json")
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_630_000)
        let iso = ISO8601DateFormatter()
        var s = FeedbackFollowUpState()
        s.register(incident: id, date: t0)
        try s.associate(incident: id, candidates: [FeedbackIssue(number: 62, title: "Notif", body: "", author: "u", createdAt: t0)], manual: true)
        s.merge(number: 62, replies: [FeedbackReply(id: 1, author: "dev", body: "A", createdAt: t0.addingTimeInterval(10))])
        try s.save(to: file)

        R13GitHubURLProtocol.handler = { _ in
            let rows: [[String: Any]] = [[
                "id": 2, "user": ["login": "dev"], "body": "B",
                "created_at": iso.string(from: t0.addingTimeInterval(20))
            ]]
            return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h13-17"), attachmentJobsProvider: { [] })
        var cbs: [String: (Error?) -> Void] = [:]
        ctrl.notificationAdder = { req, cb in
            let rid = req.content.userInfo["reply"] as? String ?? ""
            cbs[rid] = cb
        }

        // Hold older reply A ("62:1").
        ctrl.notifyNewReplies()
        XCTAssertNotNil(cbs["62:1"])

        // Persist newer reply B ("62:2"), enqueue its notification, and FAIL B first!
        ctrl.refresh(force: true)
        let queuedB = await waitUntilAsync(timeout: 3.0) { cbs["62:2"] != nil }
        XCTAssertTrue(queuedB)
        cbs["62:2"]?(NSError(domain: "Notif", code: 9))
        let failedB = await waitUntilAsync(timeout: 2.0) { ctrl.scopedFailures[.notificationDelivery] != nil }
        XCTAssertTrue(failedB)

        // Now complete OLDER reply A successfully -> MUST NOT clear newer reply B's failure!
        cbs["62:1"]?(nil)
        _ = await waitUntilAsync(timeout: 0.2) { false }
        XCTAssertNotNil(ctrl.scopedFailures[.notificationDelivery], "Late success for older reply A must NOT clear newer reply B's failure")
    }

    // MARK: - H13-18: Conflict resolution failure uses `.conflictResolve` instead of `.manualLink`

    @MainActor
    func testH13_18_ConflictResolutionFailureUsesDedicatedConflictScope() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h13-18.json")
        let idA = UUID()
        let idB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_640_000)

        var disk = FeedbackFollowUpState()
        disk.register(incident: idA, date: t0)
        try disk.associate(incident: idA, candidates: [FeedbackIssue(number: 10, title: "Ten", body: "", author: "u", createdAt: t0)], manual: true)
        disk.register(incident: idB, date: t0)
        try disk.associate(incident: idB, candidates: [FeedbackIssue(number: 20, title: "Twenty", body: "", author: "u", createdAt: t0)], manual: true)

        // Create conflict on idA (primary 10, conflicting 20) while idB ALSO owns 20!
        var local = FeedbackFollowUpState()
        local.register(incident: idA, date: t0)
        try local.associate(incident: idA, candidates: [FeedbackIssue(number: 20, title: "Twenty", body: "", author: "u", createdAt: t0)], manual: true)
        local.mergeRecoveredDiskHistory(disk)
        try local.save(to: file)

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h13-18"), attachmentJobsProvider: { [] })

        // Switching idA to #20 fails because #20 is already owned by idB -> must record `.conflictResolve(idA)`, NOT `.manualLink(idA)`!
        ctrl.resolveIssueConflict(incident: idA, adoptConflicting: true)
        XCTAssertNil(ctrl.scopedFailures[.manualLink(idA)])
        XCTAssertNotNil(ctrl.scopedFailures[.conflictResolve(idA)])
        XCTAssertEqual(ctrl.scopedFailures[.conflictResolve(idA)]?.recoveryTitle, "Keep Current Issue")

        // Keeping current primary (#10) succeeds and clears `.conflictResolve(idA)`!
        ctrl.resolveIssueConflict(incident: idA, adoptConflicting: false)
        XCTAssertNil(ctrl.scopedFailures[.conflictResolve(idA)])
    }

    // MARK: - H13-19, H13-20, H13-21, H13-22, H13-31: QuickLookRegistration & rollback guidance

    func testH13_19_CoherentRoleSnapshotDoesNotRestoreStaleAppAOverNewerAppB() throws {
        let app = isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)

        var lsRegistered = false
        var liveRoles = QuickLookRegistration.EditorRoleHandlers(all: "com.example.AppB", viewer: "com.example.AppB", editor: "com.example.AppB")
        var writtenRoles: [(LSRolesMask, String)] = []

        let res = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            captureEditors: { ["net.daringfireball.markdown": "com.example.AppA"] },
            currentEditorProvider: { _ in liveRoles.all },
            orderSnapshotProvider: { .init(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                }
                if exec.hasSuffix("lsregister") {
                    lsRegistered = true
                    liveRoles = QuickLookRegistration.EditorRoleHandlers(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { _ in liveRoles },
            setRoleHandlerProvider: { _, role, bundleID in
                writtenRoles.append((role, bundleID))
                if role == .all {
                    liveRoles = .init(all: bundleID, viewer: bundleID, editor: bundleID)
                }
                return noErr
            }
        )
        XCTAssertTrue(lsRegistered)
        XCTAssertTrue(res.succeeded)
        XCTAssertEqual(liveRoles.all, "com.example.AppB", "Latest coherent snapshot AppB must NOT be overwritten by stale AppA")
        XCTAssertFalse(writtenRoles.contains { $0.1 == "com.example.AppA" })
    }

    func testH13_20_21_22_LedgerIntentResetAbsentElectionRollbackAndRetireFailure() throws {
        let app = isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)

        // H13-21: Empty pre-read (`absent`), `-e use` succeeds, displayOrder fails -> MUST roll back with `-e default`!
        var liveElection = "absent"
        var pluginkitCalls: [[String]] = []
        let res21 = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" {
                    pluginkitCalls.append(args)
                    if args.first == "-e", args.count >= 2 {
                        liveElection = (args[1] == "use") ? "enabled" : "default"
                        return RegistrationCommandResult(status: 0, output: "")
                    }
                    if args.first == "-m" {
                        if liveElection == "absent" { return RegistrationCommandResult(status: 0, output: "") }
                        let prefix = (liveElection == "enabled") ? "+    " : "     "
                        return RegistrationCommandResult(status: 0, output: "\(prefix)\(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    return RegistrationCommandResult(status: 1, output: "fail")
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(res21.succeeded)
        XCTAssertTrue(pluginkitCalls.contains(["-e", "default", "-i", QuickLookRegistration.identifier]), "Absent pre-read must roll back explicit enable via `-e default` on later failure")
        XCTAssertEqual(liveElection, "default")
        XCTAssertEqual(res21.pluginElectionRollbackState, "retired")

        // H13-20 + H13-22: Failing ledger write on userHasOrdered intent resets `wroteUserHasOrdered = false` BEFORE displayOrder rollback writes ledger;
        // AND failing the retirement ledger write after verified election rollback surfaces `extension-election-ledger-retire`!
        let ledgerDir = isolation.rootDirectory.appendingPathComponent("ledger-h13-20", isDirectory: true)
        try FileManager.default.createDirectory(at: ledgerDir, withIntermediateDirectories: true)
        let ledgerFile = ledgerDir.appendingPathComponent("ledger.json")
        let priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        setenv("FLUX_QL_CHANGE_LEDGER", ledgerFile.path, 1)
        defer {
            if let priorLedgerEnv {
                setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
            } else {
                unsetenv("FLUX_QL_CHANGE_LEDGER")
            }
        }

        var liveOrder: [String]? = nil
        var liveElec20 = "default"
        let res20 = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            orderSnapshotProvider: {
                .init(displayOrder: liveOrder.map { .valid($0) } ?? .absent, userHasOrdered: .valid(false))
            },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" {
                    if args.first == "-m" {
                        let prefix = (liveElec20 == "enabled") ? "+    " : "     "
                        return RegistrationCommandResult(status: 0, output: "\(prefix)\(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    if args.first == "-e", args.count >= 2 {
                        liveElec20 = (args[1] == "use") ? "enabled" : "default"
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                }
                if exec == "/usr/bin/defaults" && args.first == "write" && args.contains("displayOrder") {
                    liveOrder = Array(args.dropFirst(4))
                    // Make ledger directory read-only so the NEXT ledger write (`userHasOrdered` intent) fails!
                    try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: ledgerDir.path)
                    return RegistrationCommandResult(status: 0, output: "")
                }
                if exec == "/usr/bin/defaults" && args.first == "delete" && args.contains("displayOrder") {
                    liveOrder = nil
                    // Restore writable ledger dir right before rollback writes ledger (tests H13-20: wroteUserHasOrdered must be false!).
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ledgerDir.path)
                    return RegistrationCommandResult(status: 0, output: "")
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ledgerDir.path)
        XCTAssertFalse(res20.succeeded)
        let ledgerJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: ledgerFile)) as? [String: Any])
        XCTAssertEqual(ledgerJSON["wroteUserHasOrdered"] as? Bool, false, "Failed intent write must reset wroteUserHasOrdered before rollback rewrites ledger")

        // H13-22: Fail ONLY the final election retirement ledger write -> distinct `extension-election-ledger-retire` stage!
        let ledgerDir22 = isolation.rootDirectory.appendingPathComponent("ledger-h13-22", isDirectory: true)
        try FileManager.default.createDirectory(at: ledgerDir22, withIntermediateDirectories: true)
        let ledgerFile22 = ledgerDir22.appendingPathComponent("ledger.json")
        setenv("FLUX_QL_CHANGE_LEDGER", ledgerFile22.path, 1)
        var elec22 = "default"
        let res22 = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            orderSnapshotProvider: { .init(displayOrder: .unreadable, userHasOrdered: .absent) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" {
                    if args.first == "-m" {
                        let prefix = (elec22 == "enabled") ? "+    " : "     "
                        return RegistrationCommandResult(status: 0, output: "\(prefix)\(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    if args.first == "-e", args.count >= 2 {
                        elec22 = (args[1] == "use") ? "enabled" : "default"
                        if args[1] == "default" {
                            // Make ledger dir read-only right when election rollback completes so ONLY retirement fails!
                            try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: ledgerDir22.path)
                        }
                    }
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ledgerDir22.path)
        XCTAssertEqual(res22.failureStage, "extension-election-ledger-retire")
        XCTAssertEqual(res22.pluginElectionRollbackState, "retired-ledger-failed")

        // H13-31: GUI & CLI rollback guidance distinguishes prior `default` vs `disabled` election!
        var defaultFail = QuickLookRepairResult(errors: ["extension-election-rollback-failed"], priorPluginElection: "default")
        let defaultPres = QuickLookRepairController.failurePresentation(for: defaultFail, retry: {}, openExtensionSettings: { _ in true })
        XCTAssertTrue(defaultPres.guidance?.contains("default") == true)
        XCTAssertFalse(defaultPres.guidance?.contains("disabled") == true)

        defaultFail.priorPluginElection = "disabled"
        let disabledPres = QuickLookRepairController.failurePresentation(for: defaultFail, retry: {}, openExtensionSettings: { _ in true })
        XCTAssertTrue(disabledPres.guidance?.contains("disabled") == true)

        let cliRollback = CLIErrorGuidance.formatQuickLookRepairFailure(result: defaultFail, languagePreference: "en")
        XCTAssertFalse(cliRollback.contains("Retry `FluxMarkdown --repair-quicklook`"), "CLI rollback failure must not recommend re-enabling automatically")
        XCTAssertTrue(cliRollback.contains("System Settings"))
    }

    // MARK: - H13-23: PDF recovery reopen uses DocumentOpenSupport failure path

    @MainActor
    func testH13_23_PDFRecoveryReopenSurfacesDocumentOpenSupportFailure() throws {
        let missing = isolation.rootDirectory.appendingPathComponent("vanished.md")
        var captured: (incident: ErrorIncident, recoveryTitle: String?)?
        ErrorFeedback.alertPresenterForTesting = { incident, _, recoveryTitle, _ in
            captured = (incident, recoveryTitle)
        }
        MarkdownWebView.Coordinator.reopenDocumentWithGuidance(missing)
        XCTAssertTrue(waitUntil(timeout: 2.0) { captured != nil })
        XCTAssertEqual(captured?.incident.kind, .fileRead)
        XCTAssertNotNil(captured?.recoveryTitle)

        // Existing file whose NSDocumentController open fails also surfaces guided failure!
        let readable = isolation.rootDirectory.appendingPathComponent("readable.md")
        try "# Hi\n".write(to: readable, atomically: true, encoding: .utf8)
        captured = nil
        MarkdownWebView.Coordinator.pdfDocumentOpenerForTesting = { _, cb in
            cb(CocoaError(.fileReadCorruptFile))
        }
        MarkdownWebView.Coordinator.reopenDocumentWithGuidance(readable)
        XCTAssertTrue(waitUntil(timeout: 2.0) { captured != nil })
        XCTAssertEqual(captured?.incident.kind, .fileRead)
    }

    // MARK: - H13-24 & H13-25: Invalid CLI vectors emit localized guidance/report; CLI timeout preserves selected language

    func testH13_24_AllRejectedCLIVectorsEmitGuidanceAndAllowlistedReport() {
        let vectors: [[String]] = [
            ["FluxMarkdown", "--register-only", "secret-extra-arg"],
            ["FluxMarkdown", "--probe-token"],
            ["FluxMarkdown", "--export-pfd", "/private/secret.md"],
        ]
        for args in vectors {
            guard case .invalid(let message, let mode) = CLIArgumentRouter.parse(args) else {
                XCTFail("Expected invalid mode for \(args)")
                continue
            }
            let out = CLIErrorGuidance.formatInvalidInvocation(message: message, mode: mode, languagePreference: "en")
            XCTAssertTrue(out.contains("Next step:"), "Missing actionable guidance for \(args)")
            XCTAssertTrue(out.contains("https://github.com/xykong/flux-markdown/issues/new"), "Missing prefilled report URL for \(args)")
            XCTAssertTrue(out.contains("Safe diagnostic summary"), "Missing safe summary for \(args)")
            XCTAssertFalse(out.contains("/private/secret.md"), "Raw file paths must never leak into CLI report")
        }
    }

    func testH13_25_CLITimeoutPreservesSelectedLanguageDuringPathStall() throws {
        // Leave process bundle in English so fastInMemory alone would return English; preferences choose German ("de")!
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        let input = isolation.rootDirectory.appendingPathComponent("de-timeout.md")
        try "# DE\n".write(to: input, atomically: true, encoding: .utf8)

        let pathEntered = DispatchSemaphore(value: 0)
        let releasePath = DispatchSemaphore(value: 0)
        defer { releasePath.signal() }

        var capturedReport = ""
        var exitCode: Int32?
        let cli = CLIExporter(rawInputPath: input.path, rawOutputPath: nil, timeoutSeconds: 0.12) { code in
            exitCode = code
        }
        cli.renderingPreferencesProvider = {
            WebRendererHost.RenderingPreferences(fromSnapshot: ["uiLanguage": "de"])
        }
        cli.beforePathResolutionHook = {
            pathEntered.signal()
            _ = releasePath.wait(timeout: .now() + 5)
        }
        cli.reportOutputHandlerForTesting = { capturedReport = $0 }
        cli.run()

        XCTAssertEqual(pathEntered.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(waitUntil(timeout: 2.0) { exitCode != nil })
        releasePath.signal()
        XCTAssertEqual(exitCode, 1)
        XCTAssertTrue(capturedReport.contains("Nächster Schritt:"), "Timeout report must use precomputed German labels: \(capturedReport)")
    }

    // MARK: - H13-26, H13-27, H13-28: Material window resource clear, ZIP verify incident, success banner tone

    @MainActor
    func testH13_26_27_28_MaterialWindowResourceClearZIPVerifyIncidentAndSuccessTone() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("mat-h13-26", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc = dir.appendingPathComponent("doc.md")
        let img = dir.appendingPathComponent("pic.png")
        try "![pic](pic.png)\n".write(to: doc, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)

        let draft = IncidentDraft(ErrorIncident(kind: .images, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: "![pic](pic.png)\n", sample: nil, originalURL: doc, provenance: "captured", mode: "document")
        let win = FeedbackMaterialWindow(draft)
        defer { win.window?.close() }

        // H13-26: Fail validation, then succeed on valid retry -> stale error message MUST disappear!
        var done1 = false
        win.applyResourceSelectionAsync([img], validator: { _, _, _, _ in false }) { _ in done1 = true }
        XCTAssertTrue(waitUntil(timeout: 2.0) { done1 })
        XCTAssertTrue(win.isReportFailureVisibleForTesting)
        XCTAssertFalse(win.statusTextForTesting.isEmpty)

        var done2 = false
        win.applyResourceSelectionAsync([img], validator: { _, _, _, _ in true }) { _ in done2 = true }
        XCTAssertTrue(waitUntil(timeout: 2.0) { done2 })
        XCTAssertFalse(win.isReportFailureVisibleForTesting)
        XCTAssertTrue(win.statusTextForTesting.isEmpty, "Valid retry must clear previous validation error text")

        // H13-28: Successful ZIP save MUST use `.success` tone before AND after language switch!
        let zipDest = dir.appendingPathComponent("out.zip")
        let pkg = try FeedbackReproduction.prepare(source: "![pic](pic.png)\n", mode: "document", diagnostics: "", incident: draft.incident.id, originalURL: doc, resources: [img])
        let zipBytes = Data("FAKEZIP".utf8)
        win.zipWriterWithDigestForTesting = { _, url, _, beforeCommit in
            XCTAssertTrue(beforeCommit())
            try zipBytes.write(to: url)
            return FeedbackAttachmentClient.digest(zipBytes)
        }
        var writeDone = false
        win.writePackageAsync(to: zipDest, package: pkg) { _ in writeDone = true }
        XCTAssertTrue(waitUntil(timeout: 3.0) { writeDone })
        XCTAssertEqual(win.statusBannerToneForTesting, .success, "Successful ZIP save must use success tone")
        win.applyLocalization()
        XCTAssertEqual(win.statusBannerToneForTesting, .success, "Success tone must persist across language refresh")

        // H13-27: Externally changed ZIP on Show ZIP captures incident & exposes failure controls + Save ZIP!
        try Data("TAMPERED".utf8).write(to: zipDest)
        win.clickShowZIPForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.isReportFailureVisibleForTesting })
        XCTAssertEqual(win.lastFailureIncidentForTesting?.stage, "material-zip-verify")
        XCTAssertTrue(win.isSaveEnabledForTesting)
        XCTAssertFalse(win.lastFailureIncidentForTesting?.report.contains(zipDest.path) == true)
    }

    // MARK: - H13-29 & H13-30: Normal Issue title routes through openIssueURL; initial load published distinctly

    @MainActor
    func testH13_29_30_IssueOpenFailureAndInitialLoadingState() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h13-30.json")
        let loadEntered = DispatchSemaphore(value: 0)
        let releaseLoad = DispatchSemaphore(value: 0)
        defer { releaseLoad.signal() }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(
            file: file,
            session: session,
            openURL: { _ in false },
            defaults: makeIsolatedDefaults(label: "h13-30"),
            attachmentJobsProvider: { [] },
            deferInitialLoad: true,
            beforeInitialLoadHook: {
                loadEntered.signal()
                _ = releaseLoad.wait(timeout: .now() + 5)
            }
        )

        // Initial load starts asynchronously -> published `isLoadingInitialHistory` MUST be true while blocked!
        XCTAssertTrue(ctrl.isLoadingInitialHistory)
        XCTAssertEqual(loadEntered.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(ctrl.isLoadingInitialHistory)

        releaseLoad.signal()
        let loadFinished = await waitUntilAsync(timeout: 3.0) { !ctrl.isLoadingInitialHistory }
        XCTAssertTrue(loadFinished)
        XCTAssertFalse(ctrl.historyUnavailable)

        // H13-29: Failing browser opener on normal Issue URL records `.issueOpen` `.browser` failure!
        let incidentID = UUID()
        let issueURL = URL(string: "https://github.com/xykong/flux-markdown/issues/42")!
        XCTAssertFalse(ctrl.openIssueURL(issueURL, forIncident: incidentID))
        XCTAssertEqual(ctrl.scopedFailures[.issueOpen(incidentID)]?.incident.kind, FailureKind.browser)
        XCTAssertEqual(ctrl.scopedFailures[.issueOpen(incidentID)]?.recoveryTitle, "Copy Link")
    }

    // MARK: - H13-32: Star reminder probe rejects active Diagram Focus modal

    func testH13_32_StarReminderProbeChecksDiagramFocusAndOverlayGate() {
        let script = StarReminderSession.interactionProbeJavaScript
        XCTAssertTrue(script.contains("isSearchBlockedByOverlay"), "Star probe must consult shared isSearchBlockedByOverlay()")
        XCTAssertTrue(script.contains("#diagram-focus[role=\"dialog\"]"), "Star probe must reject active Diagram Focus modal")
    }
}
