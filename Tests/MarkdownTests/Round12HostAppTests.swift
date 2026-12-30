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
    }

    override func tearDown() {
        R12GitHubURLProtocol.reset()
        ErrorFeedback.alertPresenterForTesting = nil
        WebRendererHost.beforePDFExportPreflightHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        DocumentPositionStore.shared.onBlockingSymlinkResolveForTesting = nil
        DocumentPositionStore.searchRequests.onBlockingSymlinkResolveForTesting = nil
        DocumentWindowPlacementStore.shared.onBlockingSymlinkResolveForTesting = nil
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


    // MARK: - H12-11: Per-Issue notification failure retired by newer acceptance in both callback orders


    // MARK: - H12-12: Termination freeze prevents mid-quit refresh merges and keeps frozen until thaw


    // MARK: - H12-13, H12-14, H12-24: Material window 24 MiB ceiling, staged ZIP digest & superseded status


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
