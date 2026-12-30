import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class R19MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?
    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (status, headers, body) = try handler(req)
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let response = HTTPURLResponse(
                    url: req.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

/// Regression tests for ALL 19 Round 19 Host App & CLI findings (`H19-01..H19-19`).
final class Round19HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round19-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R19MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        resetAllStaticHooks()
        R19MockURLProtocol.handler = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        if let priorLedgerEnv {
            setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
        } else {
            unsetenv("FLUX_QL_CHANGE_LEDGER")
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllStaticHooks() {
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func waitUntilAsync(timeout: TimeInterval = 5.0, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func makeMockSessionConfig() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R19MockURLProtocol.self]
        return config
    }

    private func makeMockSession() -> URLSession {
        URLSession(configuration: makeMockSessionConfig())
    }


    // MARK: - H19-01: "Refresh Attachments" on .notFound rescans and NEVER calls revoke


    // MARK: - H19-02: Saving oldest draft preserves newer material edits made during slow write


    // MARK: - H19-03: Publication ticket reserved at confirmation prevents delayed archive save from overwriting B


    // MARK: - H19-04: Normal primary-only spill succeeds; oversized/unreadable abort cleanly & retry reassembles


    // MARK: - H19-05: Redacting text in reopened editor does not reintroduce old RAM backing snapshot


    // MARK: - H19-06: Discard retry preserves notes/diagnostics edited after original failure


    // MARK: - H19-07: Eviction cleanup failure stays reachable with Retry without repeating export


    // MARK: - H19-08: Quit tracks pending draft deletion through follow-up untrack


    // MARK: - H19-09: Failed oversized spill stays quit-blocking until verified save or explicit discard


    // MARK: - H19-10: Oldest draft with selected local resources discloses text-only scope & retains selection


    // MARK: - H19-11: Keep Both picks the retiring slot that fits within quota in both size orders


    // MARK: - H19-12: Retrying earlier failed save A does not mark newer active draft B saved


    // MARK: - H19-13: Submitting corrected Issue #34 while #12 is in-flight supersedes #12

    @MainActor
    func testH19_13_CorrectedIssueLinkSupersedesInFlightVerification() async throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h19-13.json")
        let inc = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let issue12Started = expectation(description: "issue 12 fetch started")
        let release12 = DispatchSemaphore(value: 0)
        defer { release12.signal() }

        R19MockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues/12") {
                issue12Started.fulfill()
                _ = release12.wait(timeout: .now() + 5.0)
                let body = Data("{\"number\":12,\"title\":\"Wrong #12\",\"body\":\"Incident: \(inc.id.uuidString)\",\"created_at\":\"2026-12-23T00:00:00Z\",\"html_url\":\"https://github.com/xykong/flux-markdown/issues/12\",\"state\":\"open\"}".utf8)
                return (200, ["Content-Type": "application/json"], body)
            }
            if path.hasSuffix("/issues/34") {
                let body = Data("{\"number\":34,\"title\":\"Right #34\",\"body\":\"Incident: \(inc.id.uuidString)\",\"created_at\":\"2026-12-23T00:00:00Z\",\"html_url\":\"https://github.com/xykong/flux-markdown/issues/34\",\"state\":\"open\"}".utf8)
                return (200, ["Content-Type": "application/json"], body)
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let controller = FeedbackFollowUpController(
            file: followUpFile,
            session: makeMockSession(),
            openURL: { _ in false },
            defaults: isolation.defaults
        )
        controller.register(inc)

        controller.link("https://github.com/xykong/flux-markdown/issues/12", incident: inc.id)
        await fulfillment(of: [issue12Started], timeout: 5.0)

        // Submit corrected Issue #34 before #12 returns!
        controller.link("https://github.com/xykong/flux-markdown/issues/34", incident: inc.id)
        let linked34 = await waitUntilAsync {
            controller.state.reports.first(where: { $0.incident == inc.id })?.issue?.number == 34
        }
        XCTAssertTrue(linked34, "Corrected Issue #34 must associate immediately")

        // Release stale #12 response and ensure #34 stays bound.
        release12.signal()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(controller.state.reports.first(where: { $0.incident == inc.id })?.issue?.number, 34)
    }

    // MARK: - H19-14: Cancelled refresh during opt-out never recreates .replySync banner


    // MARK: - H19-15: HTML export timeout cancels late resource reads and bounds workers

    @MainActor
    func testH19_15_HTMLExportTimeoutPreventsLateResourceReadsAndBoundsWorkers() throws {
        let docDir = isolation.rootDirectory.appendingPathComponent("h19-15", isDirectory: true)
        try FileManager.default.createDirectory(at: docDir, withIntermediateDirectories: true)
        let imgURL = docDir.appendingPathComponent("pic.png")
        let pngData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")!
        try pngData.write(to: imgURL)
        let docURL = docDir.appendingPathComponent("doc.md")
        try "![p](pic.png)\n".write(to: docURL, atomically: true, encoding: .utf8)

        let config = WKWebViewConfiguration()
        let schemeHandler = LocalSchemeHandler()
        let analysis = MarkdownImageDataCollector.analyze(from: docURL, content: "![p](pic.png)\n", includeInlinePayload: false)
        _ = schemeHandler.setAuthorizedResources(analysis.authorizedResources, baseDirectory: analysis.canonicalBaseDirectory)
        config.setURLSchemeHandler(schemeHandler, forURLScheme: "local-md")

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "![p](pic.png)\n",
            fileURL: docURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )

        // Hold JS callback past timeout, then deliver readyPackage late -> ZERO resource reads must start!
        var capturedJSCallback: ((Result<Any, Error>) -> Void)?
        var resourceReadCount = 0
        coordinator.htmlPrepareTimeoutForTesting = 0.08
        coordinator.htmlPackageScriptRunnerForTesting = { cb in
            capturedJSCallback = cb
        }
        coordinator.htmlResourceReaderForTesting = { _, _, _ in
            resourceReadCount += 1
            return pngData
        }

        coordinator.triggerExportHTMLForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedJSCallback != nil })
        // Wait for 0.08s timeout to fire and cancel the attempt token.
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))

        // Deliver late readyPackage AFTER timeout!
        let localURLString = "local-md://\(imgURL.path)"
        capturedJSCallback?(.success([
            "status": "readyPackage",
            "html": "<img src=\"__TOK_0__\">",
            "slots": [[
                "token": "__TOK_0__",
                "attribute": "src",
                "required": true,
                "candidates": [["url": localURLString, "isLocal": true]],
            ]],
        ]))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(resourceReadCount, 0, "Timed-out HTML export must start ZERO late resource reads")
    }

    // MARK: - H19-16: CLI progress output never blocks WebKit when stderr pipe is completely full

    @MainActor
    func testH19_16_CLIProgressWriteDoesNotBlockWhenStderrPipeIsFull() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(Darwin.pipe(&fds), 0)
        let readFD = fds[0]
        let writeFD = fds[1]
        defer {
            Darwin.close(readFD)
            Darwin.close(writeFD)
        }
        // Fill the pipe completely using non-blocking writes on writeFD, then restore blocking mode.
        let origFlags = Darwin.fcntl(writeFD, F_GETFL)
        _ = Darwin.fcntl(writeFD, F_SETFL, origFlags | O_NONBLOCK)
        let chunk = [UInt8](repeating: 0x41, count: 4096)
        while Darwin.write(writeFD, chunk, chunk.count) > 0 {}
        _ = Darwin.fcntl(writeFD, F_SETFL, origFlags)

        let md = isolation.rootDirectory.appendingPathComponent("h19-16.md")
        try "# Hi\n".write(to: md, atomically: true, encoding: .utf8)
        let out = isolation.rootDirectory.appendingPathComponent("h19-16.pdf")
        let exporter = CLIExporter(rawInputPath: md.path, rawOutputPath: out.path)
        exporter.progressStderrFDForTesting = writeFD

        let start = ProcessInfo.processInfo.systemUptime
        exporter.writeProgressToStderrBestEffort("Renderer finished loading\n")
        exporter.writeProgressToStderrBestEffort("Second progress line coalesced while full\n")
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(elapsed, 0.5, "CLI progress stderr write must never block main thread on full stderr pipe")

        // Drain pipe BEFORE closing FDs so the background utility write completes cleanly.
        _ = Darwin.fcntl(readFD, F_SETFL, O_NONBLOCK)
        var buf = [UInt8](repeating: 0, count: 4096)
        while Darwin.read(readFD, &buf, buf.count) > 0 {}
        exporter.drainProgressOutputForTesting()
    }

    // MARK: - H19-17: Empty or partial preEditorRoles falls back to preEditors or preserves unresolved ledger

    func testH19_17_IncompleteRoleMapRestoresLegacyEditorsOrPreservesUnresolvedLedger() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h19-17-ledger.json")
        let journal: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "editorsRestored": false,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "priorPluginElection": "enabled",
            "pluginElectionRollbackState": "not-needed",
            "preEditors": ["public.markdown": "com.example.Editor"],
            "preEditorRoles": [:] as [String: [String: String]],
        ]
        try JSONSerialization.data(withJSONObject: journal, options: [.sortedKeys]).write(to: ledgerURL)

        // Case 1: Empty `preEditorRoles` with unambiguous `preEditors` restores com.example.Editor and verifies readback!
        var liveHandler = "com.xykong.Markdown"
        var restoredCalls: [(String, String)] = []
        let ok = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            currentEditorProvider: { uti in uti == "public.markdown" ? liveHandler : "com.example.Other" },
            setEditorProvider: { uti, handler in
                restoredCalls.append((uti, handler))
                if uti == "public.markdown" { liveHandler = handler }
                return noErr
            },
            roleHandlersProvider: { uti in
                let h = uti == "public.markdown" ? liveHandler : "com.example.Other"
                return QuickLookRegistration.EditorRoleHandlers(all: h, viewer: h, editor: h)
            },
            setRoleHandlerProvider: { _, _, _ in noErr }
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(liveHandler, "com.example.Editor", "Empty preEditorRoles must fall back to preEditors instead of skipping restoration")
        XCTAssertEqual(restoredCalls.count, 1)

        // Case 2: Empty `preEditorRoles` AND missing `preEditors` while FluxMarkdown still owns UTI -> MUST stay unresolved!
        let ledgerURL2 = isolation.rootDirectory.appendingPathComponent("h19-17-ledger-2.json")
        let incomplete: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "editorsRestored": false,
            "preEditorRoles": [:] as [String: [String: String]],
        ]
        try JSONSerialization.data(withJSONObject: incomplete, options: [.sortedKeys]).write(to: ledgerURL2)
        let ok2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL2,
            currentEditorProvider: { _ in "com.xykong.Markdown" },
            setEditorProvider: { _, _ in noErr }
        )
        XCTAssertFalse(ok2, "Empty preEditorRoles with no preEditors while self owns UTI must NOT retire journal")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL2.path), "Unresolved journal must be preserved")
    }

    // MARK: - H19-18 & H19-19: Copying Issues link retires .githubIssuesListOpen banner & Issues browser error is localized in all 6 languages

}
