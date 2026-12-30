import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers
import WebKit
import XCTest

private final class Round8MockGitHubProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler: ((URLRequest) -> (Int, [String: String], Data))?
        Self.lock.lock()
        currentHandler = Self.handler
        Self.lock.unlock()
        guard let currentHandler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, headers, data) = currentHandler(request)
        if let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Regression tests for Round 8 Wave R8-3 (Host App, UI & CLI: H8-01..H8-33).
final class Round8HostAppTests: XCTestCase {
    private var iso: TestEnvironmentIsolationGuard!
    private var savedAlertPresenter: ((ErrorIncident, String?, String?, (() -> Void)?) -> Void)?
    private var extraDefaultSuites: [String] = []

    private var rootDir: URL { iso.rootDirectory }

    private func makeIsolatedDefaults() throws -> UserDefaults {
        let suite = "flux.test.r8host.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable(suite)
        }
        extraDefaultSuites.append(suite)
        return defaults
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        iso = try TestEnvironmentIsolationGuard(label: "r8-host")
        savedAlertPresenter = ErrorFeedback.alertPresenterForTesting
        ErrorFeedback.clearHistory()
    }

    override func tearDown() {
        ErrorFeedback.clearHistory()
        ErrorFeedback.alertPresenterForTesting = savedAlertPresenter
        WebRendererHost.beforePDFExportPreflightHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        Round8MockGitHubProtocol.lock.lock()
        Round8MockGitHubProtocol.handler = nil
        Round8MockGitHubProtocol.lock.unlock()
        for suite in extraDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        extraDefaultSuites.removeAll()
        iso?.tearDown()
        iso = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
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

    private func makeFakeAppBundle(in dir: URL) throws -> URL {
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)
        return appURL
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Round8MockGitHubProtocol.self]
        return URLSession(configuration: config)
    }

    // MARK: - H8-01: Pending Find waits once on Help overlay using renderer predicate without spinning

    func testH8_01_PendingSearchWaitsOnceOnHelpOverlayWithoutSpinLoop() {
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = iso.preference
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let fileURL = iso.rootDirectory.appendingPathComponent("help-wait.md")
        coord.currentWebView = webView
        coord.currentFileURL = fileURL
        let reqID = DocumentPositionStore.searchRequests.set(.search, for: fileURL)
        defer { DocumentPositionStore.searchRequests.discard(for: fileURL, id: reqID) }

        var helpOpen = true
        var showSearchCalls = 0
        var waitCalls = 0
        var capturedWaitJS: String?
        var releaseOverlayWait: ((Result<Any, Error>) -> Void)?

        coord.attemptPendingSearch(
            in: webView,
            for: fileURL,
            requestID: reqID,
            evaluator: { _, cb in
                showSearchCalls += 1
                cb(!helpOpen, nil)
            },
            waitEvaluator: { js, cb in
                waitCalls += 1
                capturedWaitJS = js
                releaseOverlayWait = cb
            }
        )

        XCTAssertEqual(showSearchCalls, 1, "Must attempt showSearch once while Help is open")
        XCTAssertEqual(waitCalls, 1, "Must register a single bounded wait without polling/spinning")
        XCTAssertTrue(capturedWaitJS?.contains("window.waitForSearchAvailable") == true,
                      "Host wait must delegate to renderer's own waitForSearchAvailable predicate")
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: fileURL)?.id, reqID)

        // Dismiss Help and complete the wait -> exactly one retry opens Find and consumes reqID.
        helpOpen = false
        releaseOverlayWait?(.success(true))
        XCTAssertEqual(showSearchCalls, 2)
        XCTAssertEqual(waitCalls, 1)
        XCTAssertNil(DocumentPositionStore.searchRequests.peek(for: fileURL))
    }

    // MARK: - H8-02: Deferred Find discards ONLY matching ID on timeout, error, file switch, or teardown

    func testH8_02_PendingSearchDiscardsOnlyMatchingIDOnTimeoutErrorAndTeardown() {
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = iso.preference
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let fileURL = iso.rootDirectory.appendingPathComponent("timeout-wait.md")
        coord.currentWebView = webView
        coord.currentFileURL = fileURL

        // Case 1: Timeout (waitForSearchAvailable returns false) discards req1.
        let req1 = DocumentPositionStore.searchRequests.set(.search, for: fileURL)
        var releaseWait1: ((Result<Any, Error>) -> Void)?
        coord.attemptPendingSearch(
            in: webView,
            for: fileURL,
            requestID: req1,
            evaluator: { _, cb in cb(false, nil) },
            waitEvaluator: { _, cb in releaseWait1 = cb }
        )
        releaseWait1?(.success(false))
        XCTAssertNil(DocumentPositionStore.searchRequests.peek(for: fileURL), "Timed-out Find request must be discarded")

        // Case 2: Newer request supersedes req2 before req2's wait times out -> newer req3 survives!
        let req2 = DocumentPositionStore.searchRequests.set(.search, for: fileURL)
        var releaseWait2: ((Result<Any, Error>) -> Void)?
        coord.attemptPendingSearch(
            in: webView,
            for: fileURL,
            requestID: req2,
            evaluator: { _, cb in cb(false, nil) },
            waitEvaluator: { _, cb in releaseWait2 = cb }
        )
        let req3 = DocumentPositionStore.searchRequests.set(.search, for: fileURL)
        releaseWait2?(.success(false))
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: fileURL)?.id, req3,
                       "Older timeout completion must never discard a newer superseding Find request")

        // Case 3: Teardown discards active waiting request ID.
        coord.attemptPendingSearch(
            in: webView,
            for: fileURL,
            requestID: req3,
            evaluator: { _, cb in cb(false, nil) },
            waitEvaluator: { _, _ in }
        )
        coord.teardown(webView: webView)
        XCTAssertNil(DocumentPositionStore.searchRequests.peek(for: fileURL), "Teardown must discard active waiting Find request")

        // Case 4: JS error settles and discards matching request ID.
        let req4 = DocumentPositionStore.searchRequests.set(.search, for: fileURL)
        coord.currentWebView = webView
        coord.attemptPendingSearch(
            in: webView,
            for: fileURL,
            requestID: req4,
            evaluator: { _, cb in cb(nil, NSError(domain: "WKErrorDomain", code: 4)) }
        )
        XCTAssertNil(DocumentPositionStore.searchRequests.peek(for: fileURL))
    }

    // MARK: - H8-03: Rapid Light -> Dark -> Light theme reversal reconciles to Light

    func testH8_03_RapidThemeReversalLightDarkLightReconcilesToLight() {
        // Inject isolated preferences with a distinct non-default language so neither
        // seedCommittedRenderForThemeTesting nor render() touches AppearancePreference.shared (B9-06).
        iso.preference.uiLanguage = "de"
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = iso.preference
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let fileURL = iso.rootDirectory.appendingPathComponent("theme.md")
        coord.currentWebView = webView
        webView.appearance = NSAppearance(named: .aqua)
        coord.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Hello",
            fileURL: fileURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        XCTAssertEqual(coord.appearancePreferences.uiLanguage, "de")

        var scripts: [String] = []
        var callbacks: [(Any?, Error?) -> Void] = []
        coord.themeJavaScriptEvaluatorForTesting = { js, cb in
            scripts.append(js)
            callbacks.append(cb)
        }

        // Switch to Dark (held in flight).
        webView.appearance = NSAppearance(named: .darkAqua)
        coord.render(
            webView: webView, content: "# Hello", fileURL: fileURL, viewMode: .preview,
            appearanceMode: .dark, baseFontSize: 16, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: false, showCopyButtons: true
        )
        XCTAssertEqual(scripts, ["window.updateTheme('dark');"])

        // Switch back to Light BEFORE Dark callback returns!
        webView.appearance = NSAppearance(named: .aqua)
        coord.render(
            webView: webView, content: "# Hello", fileURL: fileURL, viewMode: .preview,
            appearanceMode: .light, baseFontSize: 16, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: false, showCopyButtons: true
        )
        XCTAssertEqual(scripts.count, 1, "Must coalesce until in-flight update finishes")

        // Complete the Dark callback -> must immediately reconcile back to Light!
        callbacks[0](nil, nil)
        XCTAssertEqual(scripts, ["window.updateTheme('dark');", "window.updateTheme('light');"])

        // Complete the Light callback -> final applied theme is Light.
        callbacks[1](nil, nil)
        XCTAssertEqual(coord.appliedThemeForTesting?.mode, .light)
        XCTAssertEqual(coord.appliedThemeForTesting?.resolvedTheme, "light")
    }

    // MARK: - H8-04: Disk reload updates MarkdownDocument serialized bytes (UTF-8, BOM, truncated TSV)

    func testH8_04_MarkdownDocumentDiskReloadSyncsUTF8BOMAndTruncatedTSV() throws {
        // 1. UTF-8 file A reloaded to UTF-8 B.
        let doc = MarkdownDocument(text: "Version A")
        XCTAssertEqual(try doc.serializedData(), Data("Version A".utf8))
        doc.recordDiskReload(text: "Version B", isTruncated: false, originalData: nil)
        XCTAssertEqual(doc.effectiveText, "Version B")
        XCTAssertEqual(try doc.serializedData(), Data("Version B".utf8))

        // 2. Reloaded to UTF-16 LE BOM-bearing bytes -> serializedData preserves exact BOM bytes!
        let bomText = "# 标题 B\n"
        let utf16Bytes = Data([0xFF, 0xFE]) + bomText.data(using: .utf16LittleEndian)!
        doc.recordDiskReload(text: bomText, isTruncated: false, originalData: utf16Bytes)
        XCTAssertEqual(try doc.serializedData(), utf16Bytes)

        // 3. TSV that grew beyond the 500 KiB preview limit -> truncated with nil originalData -> refuses write!
        doc.recordDiskReload(text: "col1\tcol2\n...", isTruncated: true, originalData: nil)
        XCTAssertTrue(doc.effectiveIsTruncated)
        XCTAssertThrowsError(try doc.serializedData()) { error in
            let cocoa = error as? CocoaError
            XCTAssertEqual(cocoa?.code, .fileWriteNoPermission)
        }
    }

    // MARK: - H8-05: Temporarily hiding the source window defers HTML save instead of dropping it

    func testH8_05_HiddenWindowDefersHTMLSavePanelUntilWindowReturns() throws {
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = iso.preference
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        window.contentView = webView
        coord.currentWebView = webView
        let fileURL = iso.rootDirectory.appendingPathComponent("hidden-export.md")
        coord.currentFileURL = fileURL
        _ = coord.errorRegistry.beginDocument()

        // 1. Trigger real HTML export while the window is hidden -> MUST wait (0 panels), then
        // present ONCE when the window becomes visible and write the frozen HTML snapshot (B9-66).
        let dest = iso.rootDirectory.appendingPathComponent("deferred-out.html")
        var panelPresentations = 0
        var writtenHTML: String?
        var writtenURL: URL?
        coord.htmlExportProviderForTesting = { done in
            done(.success("<html><body>deferred-ok</body></html>"))
        }
        coord.htmlSavePanelProviderForTesting = { _, choose in
            panelPresentations += 1
            choose(dest)
        }
        coord.htmlFileWriterForTesting = { html, url, done in
            writtenHTML = html
            writtenURL = url
            done(.success(()))
        }

        window.orderOut(nil)
        XCTAssertFalse(window.isVisible)
        coord.triggerExportHTMLForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { coord.hasPendingHTMLSavePresentationForTesting },
                      "Hidden window must defer HTML save panel instead of dropping or presenting immediately")
        XCTAssertEqual(panelPresentations, 0, "Save panel must not open while window is hidden")
        XCTAssertNil(writtenHTML)

        // Show window off-screen without stealing focus & notify visibility -> deferred save panel presents ONCE and writes HTML!
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.alphaValue = 0
        window.orderBack(nil)
        NotificationCenter.default.post(name: NSWindow.didExposeNotification, object: window)
        XCTAssertTrue(waitUntil(timeout: 2.0) { writtenHTML != nil },
                      "Deferred HTML save must present and write once the window becomes visible")
        XCTAssertEqual(panelPresentations, 1, "Deferred save panel must present exactly once")
        XCTAssertEqual(writtenURL, dest)
        XCTAssertEqual(writtenHTML, "<html><body>deferred-ok</body></html>")
        XCTAssertFalse(coord.hasPendingHTMLSavePresentationForTesting)

        // Posting another visibility notification must NOT re-present the save panel!
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(panelPresentations, 1)

        // 2. Trigger a second HTML export while hidden, then CLOSE the window -> deferred save MUST cancel!
        window.orderOut(nil)
        XCTAssertFalse(window.isVisible)
        coord.triggerExportHTMLForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { coord.hasPendingHTMLSavePresentationForTesting })
        window.close()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !coord.hasPendingHTMLSavePresentationForTesting },
                      "Closing the hidden window must cancel the deferred HTML save presentation")
        XCTAssertEqual(panelPresentations, 1, "Cancelled deferred save must never open a panel after close")
    }

    // MARK: - H8-06: PDF preflight/commit and DiagramExportBridge file writes run off main thread

    func testH8_06_DiagramAndPDFFileOperationsRunOffMainThread() throws {
        let dest = iso.rootDirectory.appendingPathComponent("diagram.svg")
        let enteredWrite = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        var writerRanOnMain = true

        let bridge = DiagramExportBridge()
        bridge.saveDestinationProviderForTesting = { _ in dest }
        bridge.fileWriter = { data, url in
            writerRanOnMain = Thread.isMainThread
            enteredWrite.signal()
            _ = releaseWrite.wait(timeout: .now() + 5)
            try DiagramExportService.write(data, to: url)
        }

        let replied = expectation(description: "diagram saved")
        var replyStatus: String?
        bridge.replyObserver = { _, _, status in
            guard status != "acknowledged" else { return }
            replyStatus = status
            replied.fulfill()
        }

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        let gen = UUID().uuidString
        let req = DiagramExportRequest(
            id: "1", generation: gen, action: "svg",
            svg: "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'><rect width='10' height='10'/></svg>"
        )
        bridge.handleRequest(req, webView: webView, generation: gen, fileURL: nil, quickLook: false, isCurrent: { true }, reload: {})

        // Wait until background file writer is paused; pump main runloop so off-main SVG validation delivers to main!
        XCTAssertTrue(waitUntil(timeout: 5.0) { enteredWrite.wait(timeout: .now()) == .success })
        XCTAssertFalse(writerRanOnMain, "Diagram file write must execute off the main thread")

        var mainThreadEventHandled = false
        DispatchQueue.main.async { mainThreadEventHandled = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainThreadEventHandled },
                      "Main thread must keep handling events while diagram file write is paused")

        releaseWrite.signal()
        wait(for: [replied], timeout: 5)
        XCTAssertEqual(replyStatus, "saved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))

        // Verify WebRendererHost.exportPDF preflight also runs off the main thread while main stays responsive.
        let enteredPDFPreflight = DispatchSemaphore(value: 0)
        let releasePDFPreflight = DispatchSemaphore(value: 0)
        var preflightRanOnMain = true
        WebRendererHost.beforePDFExportPreflightHook = {
            preflightRanOnMain = Thread.isMainThread
            enteredPDFPreflight.signal()
            _ = releasePDFPreflight.wait(timeout: .now() + 5)
        }
        let pdfWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        let pdfWebView = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        pdfWindow.contentView = pdfWebView
        let badPDF = iso.rootDirectory.appendingPathComponent("missing-dir/out.pdf")
        let pdfDone = expectation(description: "pdf preflight failed cleanly")
        WebRendererHost.exportPDF(from: pdfWebView, in: pdfWindow, to: badPDF) { ok in
            XCTAssertFalse(ok)
            XCTAssertTrue(Thread.isMainThread)
            pdfDone.fulfill()
        }
        XCTAssertEqual(enteredPDFPreflight.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(preflightRanOnMain, "PDF preflight filesystem checks must run off main thread")
        var mainEventDuringPDF = false
        DispatchQueue.main.async { mainEventDuringPDF = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainEventDuringPDF })
        releasePDFPreflight.signal()
        wait(for: [pdfDone], timeout: 5)
    }

    // MARK: - H8-07 & H8-32: Export success retires superseded notice; late HTML write failure freezes scope A

    func testH8_07_And_H8_32_ExportSuccessRetiresSupersededNoticeAndLateFailureFreezesScopeA() throws {
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = iso.preference
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: WKWebViewConfiguration())
        let fileURL = iso.rootDirectory.appendingPathComponent("doc.md")
        coord.currentWebView = webView
        coord.currentFileURL = fileURL
        let scopeA = UUID(uuidString: coord.errorRegistry.beginDocument())!

        // Hold write #1 (attempt 1, scope A) while write #2 (attempt 2, scope A) succeeds and retires an older notice.
        let dest1 = iso.rootDirectory.appendingPathComponent("a.html")
        let dest2 = iso.rootDirectory.appendingPathComponent("b.html")
        let retryDest = iso.rootDirectory.appendingPathComponent("a-retry.html")
        let writerLock = NSLock()
        var write1Completion: ((Result<Void, Error>) -> Void)?
        var retryWrittenHTML: String?

        coord.htmlFileWriterForTesting = { html, url, done in
            if url == dest1 {
                writerLock.lock()
                write1Completion = done
                writerLock.unlock()
            } else if url == retryDest {
                writerLock.lock()
                retryWrittenHTML = html
                writerLock.unlock()
                done(.success(()))
            } else {
                done(.success(()))
            }
        }
        coord.htmlSavePanelProviderForTesting = { _, cb in cb(retryDest) }

        // Attach a prior exportHTML notice at attempt 1, then succeed attempt 2 -> notice at attempt 1 is retired!
        coord.showFailure(.exportHTML, recoveryTitle: "Choose Another Folder", attemptSequence: 1)
        XCTAssertEqual(webView.subviews.compactMap({ $0 as? IncidentNotice }).count, 1)
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>snapshot-B</html>",
            to: dest2,
            defaultFilename: "doc.html",
            frozenScope: scopeA,
            frozenFileURL: fileURL,
            frozenSettings: ["theme": "light"],
            attemptSequence: 2,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil { webView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty },
                      "Verified HTML export success must retire superseded HTML export failure notice (H8-07)")

        // Now start export A (attempt 3, scope A), rotate document to scope B, and fail export A!
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>snapshot-A</html>",
            to: dest1,
            defaultFilename: "doc.html",
            frozenScope: scopeA,
            frozenFileURL: fileURL,
            frozenSettings: ["theme": "dark"],
            attemptSequence: 3,
            originWebView: webView
        )
        let scopeB = UUID(uuidString: coord.errorRegistry.beginDocument())!
        XCTAssertNotEqual(scopeA, scopeB)

        var presentedIncident: ErrorIncident?
        var presentedRecovery: (() -> Void)?
        ErrorFeedback.alertPresenterForTesting = { incident, _, _, recovery in
            presentedIncident = incident
            presentedRecovery = recovery
        }

        XCTAssertTrue(waitUntil {
            writerLock.lock()
            defer { writerLock.unlock() }
            return write1Completion != nil
        }, "Export A writer must be invoked on the destination queue before simulating late failure")
        writerLock.lock()
        let failWrite1 = write1Completion
        writerLock.unlock()
        failWrite1?(.failure(CocoaError(.fileWriteNoPermission)))
        XCTAssertTrue(waitUntil { presentedIncident != nil })
        XCTAssertEqual(presentedIncident?.scope, scopeA, "Late write failure must remain attributed to frozen scope A, not newer scope B")
        XCTAssertTrue(webView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty,
                      "Late failure from scope A must not attach inline notice onto reloaded scope B")

        // Invoking recovery must write snapshot A (not re-export B)!
        presentedRecovery?()
        XCTAssertTrue(waitUntil {
            writerLock.lock()
            defer { writerLock.unlock() }
            return retryWrittenHTML != nil
        })
        writerLock.lock()
        let finalRetryHTML = retryWrittenHTML
        writerLock.unlock()
        XCTAssertEqual(finalRetryHTML, "<html>snapshot-A</html>")
    }

    // MARK: - H8-08 & H8-09: CLI uses read-only prefs and bounds blocked preference reads with in-memory timeout report

    func testH8_08_And_H8_09_CLITimeoutBoundsBlockedPrefReadAndUsesPureInMemoryReport() throws {
        // Verify CLIExporter & main.swift register-only never construct AppearancePreference.shared.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let cliSrc = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/CLIExporter.swift"), encoding: .utf8)
        let mainSrc = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/main.swift"), encoding: .utf8)
        XCTAssertFalse(cliSrc.contains("AppearancePreference.shared"), "CLIExporter must use readOnly RenderingPreferences, never AppearancePreference.shared")
        XCTAssertTrue(mainSrc.contains("RegisterOnlyAppDelegate"), "register-only mode must use minimal delegate instead of MarkdownApp.main()")

        // Pause the preference reader inside CLIExporter.run() and ensure the wall-clock timeout exits ONCE
        // without blocking on DiagnosticEnvironment.defaultLanguageProvider!
        let inputURL = iso.rootDirectory.appendingPathComponent("in.md")
        let outputURL = iso.rootDirectory.appendingPathComponent("out.pdf")
        try "# Test".write(to: inputURL, atomically: true, encoding: .utf8)

        let releaseBlockedPref = DispatchSemaphore(value: 0)
        let prefWorkerDone = DispatchSemaphore(value: 0)
        let isolatedPrefsSnapshot = WebRendererHost.RenderingPreferences(from: iso.preference)
        let savedDefaultLang = DiagnosticEnvironment.defaultLanguageProvider
        var defaultLangCalledOnTimeout = false
        DiagnosticEnvironment.defaultLanguageProvider = {
            defaultLangCalledOnTimeout = true
            return "en"
        }
        defer {
            DiagnosticEnvironment.defaultLanguageProvider = savedDefaultLang
            releaseBlockedPref.signal()
            _ = prefWorkerDone.wait(timeout: .now() + 2)
        }

        let exited = expectation(description: "timeout exited once")
        var exitCodes: [Int32] = []
        let exitLock = NSLock()
        let exporter = CLIExporter(
            rawInputPath: inputURL.path,
            rawOutputPath: outputURL.path,
            currentDirectory: iso.rootDirectory.path,
            timeoutSeconds: 0.2,
            exitHandler: { code in
                exitLock.lock()
                exitCodes.append(code)
                let count = exitCodes.count
                exitLock.unlock()
                if count == 1 { exited.fulfill() }
            }
        )
        // Return a preconstructed isolated snapshot after unblock (NEVER readOnly() against real user plist, B9-43).
        exporter.renderingPreferencesProvider = {
            defer { prefWorkerDone.signal() }
            _ = releaseBlockedPref.wait(timeout: .now() + 5)
            return isolatedPrefsSnapshot
        }
        exporter.run()

        wait(for: [exited], timeout: 3.0)
        XCTAssertEqual(exitCodes, [1], "Blocked preference reader must exit cleanly once on timeout")
        XCTAssertFalse(defaultLangCalledOnTimeout, "Timeout reporting must use pure in-memory snapshot without reading disk preferences")
    }

    // MARK: - H8-10: Empty and partial explicit editor snapshots still protect unlisted Markdown UTIs

    func testH8_10_EmptyAndPartialExplicitEditorSnapshotsStillProtectUnlistedUTIs() throws {
        let appURL = try makeFakeAppBundle(in: iso.rootDirectory)
        let ok = RegistrationCommandResult(status: 0, output: "")
        let enabledPK = RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex").path)\n")

        // Empty explicit snapshot `{}`: pre-registration baseline has EditorA on net.daringfireball.markdown,
        // and lsregister hijacks it to com.xykong.Markdown -> must restore EditorA!
        var liveHandlers: [String: String] = ["net.daringfireball.markdown": "com.example.editorA"]
        var restoredCalls: [(String, String)] = []
        var orderSnap = QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent)

        let resEmpty = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: [:],
            captureEditors: { liveHandlers },
            currentEditorProvider: { liveHandlers[$0] },
            setEditorProvider: { uti, bundleID in
                restoredCalls.append((uti, bundleID))
                liveHandlers[uti] = bundleID
                return noErr
            },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec.hasSuffix("lsregister") {
                    liveHandlers["net.daringfireball.markdown"] = "com.xykong.Markdown"
                } else if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderSnap.displayOrder = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { orderSnap.userHasOrdered = .valid(args[4] == "true") }
                }
                return ok
            },
            preserveConcurrentExplicitEditors: true
        )
        XCTAssertTrue(resEmpty.succeeded, "Errors: \(resEmpty.errors)")
        XCTAssertEqual(liveHandlers["net.daringfireball.markdown"], "com.example.editorA")
        XCTAssertEqual(restoredCalls.count, 1)

        // Partial explicit snapshot (only public.markdown) + concurrent third editor on net.ia.markdown.
        liveHandlers = [
            "net.daringfireball.markdown": "com.example.editorA",
            "public.markdown": "com.example.editorPub",
            "net.ia.markdown": "com.example.editorIA",
        ]
        restoredCalls.removeAll()
        orderSnap = .init(displayOrder: .absent, userHasOrdered: .absent)

        let resPartial = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: ["public.markdown": "com.example.editorPub"],
            captureEditors: { liveHandlers },
            currentEditorProvider: { liveHandlers[$0] },
            setEditorProvider: { uti, bundleID in
                restoredCalls.append((uti, bundleID))
                liveHandlers[uti] = bundleID
                return noErr
            },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec.hasSuffix("lsregister") {
                    liveHandlers["net.daringfireball.markdown"] = "com.xykong.Markdown"
                    liveHandlers["public.markdown"] = "com.xykong.Markdown"
                    liveHandlers["net.ia.markdown"] = "com.example.thirdEditor" // concurrent user switch!
                } else if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderSnap.displayOrder = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { orderSnap.userHasOrdered = .valid(args[4] == "true") }
                }
                return ok
            },
            preserveConcurrentExplicitEditors: true
        )
        XCTAssertTrue(resPartial.succeeded)
        XCTAssertEqual(liveHandlers["net.daringfireball.markdown"], "com.example.editorA", "Unlisted UTI must be restored")
        XCTAssertEqual(liveHandlers["public.markdown"], "com.example.editorPub")
        XCTAssertEqual(liveHandlers["net.ia.markdown"], "com.example.thirdEditor", "Concurrent user switch must never be overwritten")
    }

    // MARK: - H8-11: One unreadable Quick Look preference still rolls back the other confirmed write

    func testH8_11_MixedUnreadableQuickLookPreferencesStillRollBackConfirmedKey() throws {
        let appURL = try makeFakeAppBundle(in: iso.rootDirectory)
        let ok = RegistrationCommandResult(status: 0, output: "")
        let enabledPK = RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex").path)\n")
        let targetOrder = [QuickLookRegistration.identifier, "com.other.ql"]

        // Case 1: displayOrder confirmed as targetOrder, userHasOrdered becomes .unreadable -> roll back displayOrder!
        var snap = QuickLookRegistration.OrderPreferencesSnapshot(
            displayOrder: .valid(["com.other.ql"]),
            userHasOrdered: .valid(false)
        )
        var defaultsCalls: [[String]] = []
        let res1 = QuickLookRegistration.repair(
            appURL: appURL,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: { snap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec == "/usr/bin/defaults" {
                    defaultsCalls.append(args)
                    if args[0] == "write" && args[2] == "displayOrder" {
                        snap.displayOrder = .valid(Array(args.dropFirst(4)))
                    } else if args[0] == "write" && args[2] == "userHasOrdered" {
                        // Simulate post-write unreadable flag while displayOrder remains confirmed targetOrder.
                        snap.userHasOrdered = .unreadable
                    }
                }
                return ok
            }
        )
        XCTAssertFalse(res1.succeeded)
        XCTAssertTrue(res1.errors.contains("preview-order-readback-failed"))
        XCTAssertEqual(snap.displayOrder, .valid(["com.other.ql"]), "Confirmed displayOrder write must be rolled back despite unreadable userHasOrdered")
        XCTAssertEqual(snap.userHasOrdered, .unreadable, "Unreadable userHasOrdered must not be overwritten")
        XCTAssertFalse(defaultsCalls.contains(where: { $0.count >= 3 && $0[2] == "userHasOrdered" && $0[0] == "delete" }))
        _ = targetOrder

        // Case 2: Reverse — displayOrder becomes .unreadable, userHasOrdered confirmed true -> roll back userHasOrdered to false!
        var snap2 = QuickLookRegistration.OrderPreferencesSnapshot(
            displayOrder: .valid(["com.other.ql"]),
            userHasOrdered: .valid(false)
        )
        let res2 = QuickLookRegistration.repair(
            appURL: appURL,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: { snap2 },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec == "/usr/bin/defaults" {
                    if args[0] == "write" && args[2] == "displayOrder" {
                        snap2.displayOrder = .unreadable
                    } else if args[0] == "write" && args[2] == "userHasOrdered" {
                        snap2.userHasOrdered = .valid(args[4] == "true")
                    }
                }
                return ok
            }
        )
        XCTAssertFalse(res2.succeeded)
        XCTAssertTrue(res2.errors.contains("preview-order-readback-failed"))
        XCTAssertEqual(snap2.userHasOrdered, .valid(false), "Confirmed userHasOrdered write must be rolled back despite unreadable displayOrder")
    }

    // MARK: - H8-12 & H8-14: Honest editor verification, split roles, self-test text, and cache-reset warning

    func testH8_12_And_H8_14_UnconfirmedEditorsSplitRolesAndCacheResetWarning() throws {
        let appURL = try makeFakeAppBundle(in: iso.rootDirectory)
        let ok = RegistrationCommandResult(status: 0, output: "")
        let enabledPK = RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex").path)\n")

        // 1. Post-registration nil lookup -> editor-preservation-unconfirmed warning!
        // Use a dedicated ledger URL so H28-12's retained unconfirmed-editor baseline
        // does not bleed into the independent split-role and cache-reset scenarios below.
        var currentMap: [String: String] = ["net.daringfireball.markdown": "com.example.editorA"]
        var orderSnap = QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent)
        let nilLedger = iso.rootDirectory.appendingPathComponent("h8-12-nil-ledger.json")
        let nilResult = QuickLookRegistration.repair(
            appURL: appURL,
            captureEditors: { currentMap },
            currentEditorProvider: { currentMap[$0] },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec.hasSuffix("lsregister") { currentMap.removeAll() }
                if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderSnap.displayOrder = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { orderSnap.userHasOrdered = .valid(args[4] == "true") }
                }
                return ok
            },
            ledgerURL: nilLedger
        )
        XCTAssertTrue(nilResult.succeeded)
        XCTAssertEqual(nilResult.editorVerificationStatus, .unconfirmed)
        XCTAssertTrue(nilResult.warnings.contains("editor-preservation-unconfirmed"))
        let nilPres = QuickLookRepairController.successPresentation(for: nilResult)
        XCTAssertNotNil(nilPres.warningIncident)
        XCTAssertEqual(nilPres.warningIncident?.stage, "editor-preservation-unconfirmed")
        XCTAssertFalse(nilPres.message.contains("Your default editor was preserved"))

        // 2. Split viewer vs editor roles: .all stays EditorA, but .viewer gets positively hijacked to FluxMarkdown -> H22-05 fails closed with editor-restore-unconfirmed and keeps active ledger!
        var postSplit = false
        orderSnap = .init(displayOrder: .absent, userHasOrdered: .absent)
        let splitLedger = iso.rootDirectory.appendingPathComponent("h8-12-split-ledger.json")
        let splitResult = QuickLookRegistration.repair(
            appURL: appURL,
            captureEditors: { ["public.markdown": "com.example.editorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? "com.example.editorA" : nil },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec.hasSuffix("lsregister") { postSplit = true }
                if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderSnap.displayOrder = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { orderSnap.userHasOrdered = .valid(args[4] == "true") }
                }
                return ok
            },
            roleHandlersProvider: { type in
                guard type == "public.markdown" else { return .init(all: nil, viewer: nil, editor: nil) }
                return .init(
                    all: "com.example.editorA",
                    viewer: postSplit ? "com.xykong.Markdown" : "com.example.viewerB",
                    editor: "com.example.editorA"
                )
            },
            ledgerURL: splitLedger
        )
        XCTAssertEqual(splitResult.editorVerificationStatus, .unconfirmed)
        XCTAssertTrue(splitResult.errors.contains("editor-restore-unconfirmed"))
        XCTAssertFalse(splitResult.succeeded)

        // 3. H8-14: Real qlmanage -r failure surfaces non-fatal warning + contextual incident!
        orderSnap = .init(displayOrder: .absent, userHasOrdered: .absent)
        let cacheLedger = iso.rootDirectory.appendingPathComponent("h8-14-cache-ledger.json")
        let cacheWarnResult = QuickLookRegistration.repair(
            appURL: appURL,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderSnap.displayOrder = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { orderSnap.userHasOrdered = .valid(args[4] == "true") }
                }
                if exec == "/usr/bin/qlmanage" { return RegistrationCommandResult(status: 2, output: "failed") }
                return ok
            },
            ledgerURL: cacheLedger
        )
        XCTAssertTrue(cacheWarnResult.succeeded)
        XCTAssertTrue(cacheWarnResult.warnings.contains("cache-reset:2"))
        let cachePres = QuickLookRepairController.successPresentation(for: cacheWarnResult)
        XCTAssertEqual(cachePres.warningIncident?.stage, "qlmanage-reset")
        XCTAssertTrue(cachePres.message.contains("Quick Look cache"))

        // 4. Self-test alert does not claim editor preservation.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let selfTestSrc = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/QuickLookSelfTest.swift"), encoding: .utf8)
        XCTAssertFalse(selfTestSrc.contains("Your default editor was preserved"),
                       "QuickLookSelfTest must not assert editor preservation without verifying editors")
    }

    // MARK: - H8-13: Self-test CLI reports distinct outcomes for every QuickLookSelfTest.Outcome

    func testH8_13_SelfTestCLIDistinguishesAllOutcomes() {
        let passed = CLIErrorGuidance.formatQuickLookSelfTestResult(outcome: .passed)
        XCTAssertEqual(passed.stdout, "quicklook_preview=rendered\n")
        XCTAssertEqual(passed.stderr, "")
        XCTAssertEqual(passed.exitCode, 0)

        let unconfirmed = CLIErrorGuidance.formatQuickLookSelfTestResult(outcome: .unconfirmed)
        XCTAssertEqual(unconfirmed.stdout, "quicklook_preview=unconfirmed\n")
        XCTAssertTrue(unconfirmed.stderr.contains("Stage: self-test-unconfirmed"))
        XCTAssertEqual(unconfirmed.exitCode, 1)

        let setupFailed = CLIErrorGuidance.formatQuickLookSelfTestResult(outcome: .setupFailed)
        XCTAssertEqual(setupFailed.stdout, "quicklook_preview=setup_failed\n")
        XCTAssertTrue(setupFailed.stderr.contains("Stage: self-test-setup"))
        XCTAssertFalse(setupFailed.stderr.contains("self-test-unconfirmed"))
        XCTAssertEqual(setupFailed.exitCode, 1)

        let cancelled = CLIErrorGuidance.formatQuickLookSelfTestResult(outcome: .cancelled)
        XCTAssertEqual(cancelled.stdout, "quicklook_preview=cancelled\n")
        XCTAssertFalse(cancelled.stderr.contains("self-test-unconfirmed"))
        XCTAssertEqual(cancelled.exitCode, 1)

        let running = CLIErrorGuidance.formatQuickLookSelfTestResult(outcome: .alreadyRunning)
        XCTAssertEqual(running.stdout, "quicklook_preview=already_running\n")
        XCTAssertEqual(running.exitCode, 1)
    }

    // MARK: - H8-15: Earlier held save completion cannot overwrite replies fetched during refresh


    // MARK: - H8-17: Forced refresh coalesces when conflicting Issue switches mid-refresh


    // MARK: - H8-18: Resumable pagination handles 1,999, 2,000, and 2,001 comments without getting stuck


    // MARK: - H8-19: Start New Report rotates UUID without untracking previous pending report


    // MARK: - H8-20: Deferred init and async review hydration stay off main thread and drop deleted job


    // MARK: - H8-21: Telemetry and Promotion lock contention stay off main thread with bounded busy failure

    func testH8_21_TelemetryAndPromotionLockContentionNeverBlocksMainThread() throws {
        let dir = iso.rootDirectory.appendingPathComponent("telemetry-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let telemetry = UsageTelemetry(directory: dir)
        XCTAssertTrue(telemetry.setEnabled(true))
        let installID = try XCTUnwrap(telemetry.readSnapshot()?.installationID)

        // Hold state.lock exclusively from an independent file descriptor.
        let lockPath = dir.appendingPathComponent("state.lock").path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        defer {
            flock(fd, LOCK_UN)
            Darwin.close(fd)
        }

        // 1. UsageTelemetry.setEnabledAsync returns bounded false off-main while main stays responsive!
        let setDone = expectation(description: "bounded busy failure")
        var setResult = true
        telemetry.setEnabledAsync(false, timeout: 0.15) { ok in
            XCTAssertTrue(Thread.isMainThread)
            setResult = ok
            setDone.fulfill()
        }
        var mainResponsive = false
        DispatchQueue.main.async { mainResponsive = true }
        XCTAssertTrue(waitUntil(timeout: 0.1) { mainResponsive }, "Main thread must stay responsive while state.lock is held")
        wait(for: [setDone], timeout: 3.0)
        XCTAssertFalse(setResult)

        // 2. PromotionClaimClient.redeem runs lock check off-main and returns cleanly without blocking main!
        let client = PromotionClaimClient(
            installation: { telemetry.transaction(wait: true, lockTimeout: 0.15) { $0.enabled ? $0.installationID : nil } ?? nil },
            authorizeResume: { id, resume in telemetry.authorizeAndResume(installationID: id, timeout: 0.15, resume: resume) },
            clientVersion: "1.0.0"
        )
        let req = try XCTUnwrap(PromotionClaimRequest(url: URL(string: "markdownpreview://attribution?code=\(String(repeating: "a", count: 64))")!))
        let claimDone = expectation(description: "claim bounded failure")
        var claimError: PromotionClaimError?
        client.redeem(req, installationID: installID) { result in
            if case .failure(let err) = result { claimError = err }
            claimDone.fulfill()
        }
        var mainResponsiveDuringClaim = false
        DispatchQueue.main.async { mainResponsiveDuringClaim = true }
        XCTAssertTrue(waitUntil(timeout: 0.1) { mainResponsiveDuringClaim }, "Main thread must not stall during promotion lock check")
        wait(for: [claimDone], timeout: 3.0)
        XCTAssertEqual(claimError, .disabled)
    }

    // MARK: - H8-24: Scoped follow-up failures preserve contextual incident across unrelated successes


    // MARK: - H8-25: RendererErrorRegistry correlates renderer incident to prevent duplicate native notice

    func testH8_25_RendererErrorRegistryTracksInlineRendererIncident() {
        let registry = RendererErrorRegistry()
        let gen = registry.beginDocument()
        XCTAssertFalse(registry.hasRendererIncident(kind: .renderer))
        _ = registry.receive(["action": "record", "kind": "renderer", "generation": gen, "id": "1"])
        XCTAssertTrue(registry.hasRendererIncident(kind: .renderer))
        XCTAssertFalse(registry.hasRendererIncident(kind: .source))
    }

    // MARK: - H8-26: Explicit empty diagnostic text is preserved across Clear Settings History and late async summary


    // MARK: - H8-27: Editing, mode switch, or removing resources during delayed chooseDocument clears busy status


    // MARK: - H8-28: Canonical picker language selects Chinese row for both `zh-Hans` and `zh`

    func testH8_28_CanonicalPickerLanguageMatchesZhHansAndSuppressesFalseRestartHint() {
        let rows = ["system", "en", "de", "fr", "es", "zh", "ar"]
        let selectedForZhHans = rows.filter { AppearanceSettingsView.isLanguageSelected(rowValue: $0, currentPreference: "zh-Hans") }
        let selectedForZh = rows.filter { AppearanceSettingsView.isLanguageSelected(rowValue: $0, currentPreference: "zh") }
        XCTAssertEqual(selectedForZhHans, ["zh"])
        XCTAssertEqual(selectedForZh, ["zh"])
        XCTAssertFalse(AppearanceSettingsView.needsRestartForLanguage(currentPreference: "zh", launchPreference: "zh-Hans"))
        XCTAssertFalse(AppearanceSettingsView.needsRestartForLanguage(currentPreference: "zh-Hans", launchPreference: "zh"))
        XCTAssertTrue(AppearanceSettingsView.needsRestartForLanguage(currentPreference: "fr", launchPreference: "zh-Hans"))
    }

    // MARK: - H8-29: FeedbackMaterialWindow fits a 720pt-tall display with outer scroll container


    // MARK: - H8-30: ErrorFeedback.hasReviewableIncident tracks clear, start-only, and failure events

    func testH8_30_HasReviewableIncidentTracksClearAndFailedIncidents() {
        ErrorFeedback.clearHistory()
        XCTAssertFalse(ErrorFeedback.hasReviewableIncident)

        // Started-only event is not reviewable.
        ErrorFeedback.capture(.renderer, phase: .started)
        XCTAssertFalse(ErrorFeedback.hasReviewableIncident)

        // Failed event enables Review Last Error and posts historyDidChangeNotification.
        var notificationCount = 0
        let obs = NotificationCenter.default.addObserver(forName: ErrorFeedback.historyDidChangeNotification, object: nil, queue: .main) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(obs) }

        ErrorFeedback.capture(.renderer, phase: .failed)
        XCTAssertTrue(waitUntil(timeout: 2.0) { notificationCount >= 1 })
        XCTAssertTrue(ErrorFeedback.hasReviewableIncident)

        ErrorFeedback.clearHistory()
        XCTAssertFalse(ErrorFeedback.hasReviewableIncident)
    }

    // MARK: - H8-33: Mounted document URL change updates restoration target without background hijack

    func testH8_33_MountedDocumentURLChangeUpdatesRestorationWithoutBackgroundHijack() throws {
        let defaults = try makeIsolatedDefaults()
        let manager = UpdateRestorationManager(store: defaults)
        let fileA = iso.rootDirectory.appendingPathComponent("a.md")
        let fileB = iso.rootDirectory.appendingPathComponent("b.md")
        let fileC = iso.rootDirectory.appendingPathComponent("c.md")
        let fileD = iso.rootDirectory.appendingPathComponent("d.md")
        for f in [fileA, fileB, fileC, fileD] {
            try "# doc".write(to: f, atomically: true, encoding: .utf8)
        }

        // 1. Active window opens A, then renames A -> B on the same mounted scene -> saved updates to B!
        manager.saveLastOpenedFile(url: fileA)
        manager.handleMountedDocumentURLChange(from: fileA, to: fileB, isActiveWindow: true)
        XCTAssertEqual(manager.getLastOpenedFile()?.path, fileB.path)

        // 2. Unrelated background window renames C -> D while B owns restoration -> MUST NOT steal ownership!
        manager.handleMountedDocumentURLChange(from: fileC, to: fileD, isActiveWindow: false)
        XCTAssertEqual(manager.getLastOpenedFile()?.path, fileB.path)

        // 3. Background window that ALREADY owned B renames B -> A -> keeps pointer synced to A!
        manager.handleMountedDocumentURLChange(from: fileB, to: fileA, isActiveWindow: false)
        XCTAssertEqual(manager.getLastOpenedFile()?.path, fileA.path)

        // 4. Untitled document's first save (nil -> C) in active window -> updates restoration to C!
        manager.handleMountedDocumentURLChange(from: nil, to: fileC, isActiveWindow: true)
        XCTAssertEqual(manager.getLastOpenedFile()?.path, fileC.path)
    }
}
