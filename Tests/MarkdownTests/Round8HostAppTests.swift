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

    @MainActor
    func testH8_15_EarlierHeldSaveDoesNotOverwriteNewlyFetchedReplies() async throws {
        let file = iso.rootDirectory.appendingPathComponent("h8-15-followup.json")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var initial = FeedbackFollowUpState()
        let inc1 = UUID()
        let inc2 = UUID()
        let issue1 = FeedbackIssue(number: 101, title: "First", body: "Incident: \(inc1.uuidString)", author: "u", createdAt: t0)
        let issue2 = FeedbackIssue(number: 102, title: "Second", body: "Incident: \(inc2.uuidString)", author: "u", createdAt: t0)
        initial.register(incident: inc1, date: t0)
        initial.register(incident: inc2, date: t0)
        try initial.associate(incident: inc1, candidates: [issue1], manual: true)
        try initial.associate(incident: inc2, candidates: [issue2], manual: true)
        initial.merge(number: 101, replies: [FeedbackReply(id: 1, author: "dev", body: "old unread", createdAt: t0.addingTimeInterval(10))])
        try initial.save(to: file)

        let releaseFirstSave = DispatchSemaphore(value: 0)
        let releaseIssue1Fetch = DispatchSemaphore(value: 0)
        let releaseIssue2Fetch = DispatchSemaphore(value: 0)
        var saveCount = 0
        var enteredFirstSaveFlag = false
        var enteredIssue1Flag = false
        var enteredIssue2Flag = false
        let saveLock = NSLock()
        defer {
            releaseFirstSave.signal()
            releaseIssue1Fetch.signal()
            releaseIssue2Fetch.signal()
        }

        Round8MockGitHubProtocol.lock.lock()
        Round8MockGitHubProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/issues/101/comments") {
                saveLock.lock(); enteredIssue1Flag = true; saveLock.unlock()
                _ = releaseIssue1Fetch.wait(timeout: .now() + 5)
                let rows: [[String: Any]] = [[
                    "id": 2,
                    "body": "brand new reply",
                    "created_at": ISO8601DateFormatter().string(from: t0.addingTimeInterval(60)),
                    "user": ["login": "maintainer"],
                ]]
                let data = try! JSONSerialization.data(withJSONObject: rows)
                return (200, [:], data)
            }
            if path.contains("/issues/102/comments") {
                saveLock.lock(); enteredIssue2Flag = true; saveLock.unlock()
                _ = releaseIssue2Fetch.wait(timeout: .now() + 5)
                return (200, [:], Data("[]".utf8))
            }
            return (200, [:], Data("[]".utf8))
        }
        Round8MockGitHubProtocol.lock.unlock()

        let controller = FeedbackFollowUpController(
            file: file,
            session: makeMockSession(),
            openURL: { _ in true },
            defaults: try makeIsolatedDefaults(),
            attachmentJobsProvider: { [] }
        )
        controller.beforePersistWriteHook = {
            saveLock.lock()
            saveCount += 1
            let n = saveCount
            if n == 1 { enteredFirstSaveFlag = true }
            saveLock.unlock()
            if n == 1 {
                _ = releaseFirstSave.wait(timeout: .now() + 5)
            }
        }

        // Step 1: Start refresh and pause it on Issue 101's HTTP fetch (after initial disk load,
        // BEFORE reply #2 has been received or merged anywhere in memory, B9-45!).
        controller.refresh(force: true)
        let reachedIssue1 = await waitUntilAsync(timeout: 5.0) {
            saveLock.lock(); defer { saveLock.unlock() }; return enteredIssue1Flag
        }
        XCTAssertTrue(reachedIssue1)
        XCTAssertFalse(controller.state.unread.contains(where: { $0.reply.id == 2 }))

        // Step 2: Open existing unread reply #1 -> save #1 captures a snapshot WITHOUT reply #2
        // and blocks on persistenceQueue via beforePersistWriteHook.
        let oldUnread = try XCTUnwrap(controller.state.unread.first(where: { $0.reply.id == 1 }))
        controller.open(oldUnread)
        let reachedFirstSave = await waitUntilAsync(timeout: 5.0) {
            saveLock.lock(); defer { saveLock.unlock() }; return enteredFirstSaveFlag
        }
        XCTAssertTrue(reachedFirstSave)

        // Step 3: Release Issue 101 fetch WHILE stale save #1 (lacking reply #2) is still held ->
        // refresh merges reply #2 into live memory and suspends on Issue 102!
        releaseIssue1Fetch.signal()
        let reachedIssue2 = await waitUntilAsync(timeout: 5.0) {
            saveLock.lock(); defer { saveLock.unlock() }; return enteredIssue2Flag
        }
        XCTAssertTrue(reachedIssue2)
        XCTAssertTrue(controller.state.unread.contains(where: { $0.reply.id == 2 }),
                      "Reply #2 must be merged into memory before held stale save #1 completes")

        var save1CompletedOnMain = false
        controller.onPersistWriteCompletedForTesting = { _ in
            save1CompletedOnMain = true
        }

        // Step 4: Release stale save #1 while refresh is paused on 102 -> observe save #1's actual
        // MainActor completion deterministically (B11-36) while issue 102 is STILL gated!
        releaseFirstSave.signal()
        let observedSave1Callback = await waitUntilAsync(timeout: 5.0) {
            save1CompletedOnMain
        }
        XCTAssertTrue(observedSave1Callback, "Save #1 main-actor completion must be observed while issue 102 is still paused")
        XCTAssertTrue(controller.state.unread.contains(where: { $0.reply.id == 2 }),
                      "Stale save #1 completion must NOT erase newly merged reply #2 from memory")

        // Step 5: Release issue 102 and verify reply #2 survives in memory AND on disk.
        releaseIssue2Fetch.signal()
        let replySurvived = await waitUntilAsync(timeout: 5.0) {
            controller.state.unread.contains(where: { $0.reply.id == 2 })
                && !controller.isRefreshingForTesting
                && !controller.hasUnsavedSessionChanges
        }
        XCTAssertTrue(replySurvived)
        await controller.waitForPersistenceForTesting()

        let reloaded = try FeedbackFollowUpState.load(from: file)
        XCTAssertTrue(reloaded.unread.contains(where: { $0.reply.id == 2 }),
                      "Newly fetched reply #2 must survive in memory AND on disk after held save completes")
    }

    // MARK: - H8-17: Forced refresh coalesces when conflicting Issue switches mid-refresh

    @MainActor
    func testH8_17_ForcedRefreshCoalescesAcrossIssueSwitch() async throws {
        let file = iso.rootDirectory.appendingPathComponent("h8-17-followup.json")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let inc = UUID()
        let issue10 = FeedbackIssue(number: 10, title: "Ten", body: "Incident: \(inc.uuidString)", author: "u", createdAt: t0)
        let issue20 = FeedbackIssue(number: 20, title: "Twenty", body: "Incident: \(inc.uuidString)", author: "u", createdAt: t0)

        var state = FeedbackFollowUpState()
        state.register(incident: inc, date: t0)
        try state.associate(incident: inc, candidates: [issue10], manual: true)
        // Create conflict on disk by recording issue20 as conflictingIssue.
        var disk = FeedbackFollowUpState()
        disk.register(incident: inc, date: t0)
        try disk.associate(incident: inc, candidates: [issue20], manual: true)
        disk.mergeRecoveredDiskHistory(state)
        // Ensure report has primary 10 and conflicting 20.
        try state.save(to: file)
        let altState = disk
        state.mergeRecoveredDiskHistory(altState)
        try state.save(to: file)

        let release10 = DispatchSemaphore(value: 0)
        var entered10Flag = false
        var fetched20 = false
        let fetchLock = NSLock()
        defer { release10.signal() }

        Round8MockGitHubProtocol.lock.lock()
        Round8MockGitHubProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/issues/10/comments") {
                fetchLock.lock(); entered10Flag = true; fetchLock.unlock()
                _ = release10.wait(timeout: .now() + 5)
                let rows: [[String: Any]] = [[
                    "id": 1001, "body": "old issue reply",
                    "created_at": ISO8601DateFormatter().string(from: t0.addingTimeInterval(30)),
                    "user": ["login": "dev"],
                ]]
                return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
            }
            if path.contains("/issues/20/comments") {
                fetchLock.lock(); fetched20 = true; fetchLock.unlock()
                let rows: [[String: Any]] = [[
                    "id": 2001, "body": "reply on switched issue 20",
                    "created_at": ISO8601DateFormatter().string(from: t0.addingTimeInterval(40)),
                    "user": ["login": "dev"],
                ]]
                return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
            }
            return (200, [:], Data("[]".utf8))
        }
        Round8MockGitHubProtocol.lock.unlock()

        let controller = FeedbackFollowUpController(
            file: file,
            session: makeMockSession(),
            defaults: try makeIsolatedDefaults(),
            attachmentJobsProvider: { [] }
        )
        XCTAssertEqual(controller.state.reports.first?.issue?.number, 10)
        XCTAssertEqual(controller.state.reports.first?.conflictingIssue?.number, 20)

        controller.refresh(force: true)
        let reached10 = await waitUntilAsync(timeout: 5.0) {
            fetchLock.lock(); defer { fetchLock.unlock() }; return entered10Flag
        }
        XCTAssertTrue(reached10)

        // Switch to conflicting Issue 20 while Issue 10's request is suspended!
        controller.resolveIssueConflict(incident: inc, adoptConflicting: true)
        await controller.waitForPersistenceForTesting()
        release10.signal()

        let switchedFetched = await waitUntilAsync(timeout: 5.0) {
            fetchLock.lock(); defer { fetchLock.unlock() }
            return fetched20 && controller.state.unread.contains(where: { $0.reply.id == 2001 })
        }
        XCTAssertTrue(switchedFetched, "Coalesced forced refresh must immediately check switched Issue 20")
        XCTAssertFalse(controller.state.unread.contains(where: { $0.reply.id == 1001 }),
                       "Abandoned Issue 10 response must not be merged after switching to Issue 20")
    }

    // MARK: - H8-18: Resumable pagination handles 1,999, 2,000, and 2,001 comments without getting stuck

    @MainActor
    func testH8_18_PaginationHandles1999_2000_And2001CommentsResumable() async throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let formatter = ISO8601DateFormatter()

        func configureComments(total: Int, includeLinkHeader: Bool) {
            Round8MockGitHubProtocol.lock.lock()
            Round8MockGitHubProtocol.handler = { req in
                guard let url = req.url, let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                    return (400, [:], Data())
                }
                let page = Int(comps.queryItems?.first(where: { $0.name == "page" })?.value ?? "1") ?? 1
                let sinceStr = comps.queryItems?.first(where: { $0.name == "since" })?.value
                let sinceDate = sinceStr.flatMap { formatter.date(from: $0) } ?? .distantPast
                // Build synthetic comments with 1s spacing from t0 + 1..total.
                let matchingIndices = (1...total).filter { i in
                    t0.addingTimeInterval(Double(i)) >= sinceDate
                }
                let start = (page - 1) * 100
                let slice: ArraySlice<Int> = start < matchingIndices.count
                    ? matchingIndices[start..<min(start + 100, matchingIndices.count)]
                    : []
                let rows: [[String: Any]] = slice.map { i in
                    [
                        "id": Int64(i),
                        "body": "c\(i)",
                        "created_at": formatter.string(from: t0.addingTimeInterval(Double(i))),
                        "user": ["login": "dev"],
                    ]
                }
                var headers: [String: String] = [:]
                if includeLinkHeader {
                    let hasNext = (start + 100) < matchingIndices.count
                    headers["Link"] = hasNext
                        ? "<https://api.github.com/next?page=\(page + 1)>; rel=\"next\""
                        : "<https://api.github.com/last?page=\(page)>; rel=\"last\""
                }
                return (200, headers, try! JSONSerialization.data(withJSONObject: rows))
            }
            Round8MockGitHubProtocol.lock.unlock()
        }

        // 1. Exact 1,999 comments
        do {
            let f = iso.rootDirectory.appendingPathComponent("p1999.json")
            var st = FeedbackFollowUpState()
            let inc = UUID()
            st.register(incident: inc, date: t0)
            try st.associate(incident: inc, candidates: [FeedbackIssue(number: 50, title: "T", body: "Incident: \(inc.uuidString)", author: "u", createdAt: t0)], manual: true)
            try st.save(to: f)
            configureComments(total: 1999, includeLinkHeader: false)
            let c = FeedbackFollowUpController(file: f, session: makeMockSession(), defaults: try makeIsolatedDefaults(), attachmentJobsProvider: { [] })
            c.refresh(force: true)
            let ok1999 = await waitUntilAsync(timeout: 15.0) { c.state.reports.first?.lastReplyDate == t0.addingTimeInterval(1999) }
            XCTAssertTrue(ok1999)
            XCTAssertNil(c.scopedFailures[.replySync])
        }

        // 2. Exact 2,000 comments (without Link header -> bounded lookahead page 21 confirms exact end!)
        do {
            let f = iso.rootDirectory.appendingPathComponent("p2000.json")
            var st = FeedbackFollowUpState()
            let inc = UUID()
            st.register(incident: inc, date: t0)
            try st.associate(incident: inc, candidates: [FeedbackIssue(number: 51, title: "T", body: "Incident: \(inc.uuidString)", author: "u", createdAt: t0)], manual: true)
            try st.save(to: f)
            configureComments(total: 2000, includeLinkHeader: false)
            let c = FeedbackFollowUpController(file: f, session: makeMockSession(), defaults: try makeIsolatedDefaults(), attachmentJobsProvider: { [] })
            c.refresh(force: true)
            let ok2000 = await waitUntilAsync(timeout: 15.0) {
                c.state.reports.first?.lastReplyDate == t0.addingTimeInterval(2000)
                    && c.status == ErrorFeedback.text("Replies checked. Unread reminders stay until you click them.")
            }
            XCTAssertTrue(ok2000)
            XCTAssertNil(c.scopedFailures[.replySync])
        }

        // 3. 2,001 comments -> Pass 1 merges 2,000 and advances cursor to t0+2000; Pass 2 resumes and gets #2001 with deduplication!
        do {
            let f = iso.rootDirectory.appendingPathComponent("p2001.json")
            var st = FeedbackFollowUpState()
            let inc = UUID()
            st.register(incident: inc, date: t0)
            try st.associate(incident: inc, candidates: [FeedbackIssue(number: 52, title: "T", body: "Incident: \(inc.uuidString)", author: "u", createdAt: t0)], manual: true)
            try st.save(to: f)
            configureComments(total: 2001, includeLinkHeader: true)
            let c = FeedbackFollowUpController(file: f, session: makeMockSession(), defaults: try makeIsolatedDefaults(), attachmentJobsProvider: { [] })
            c.refresh(force: true)
            let okPass1 = await waitUntilAsync(timeout: 15.0) {
                c.state.reports.first?.lastReplyDate == t0.addingTimeInterval(2000)
                    && c.status == ErrorFeedback.text("More replies remain; checking will continue shortly.")
            }
            XCTAssertTrue(okPass1)

            // Pass 2 resumes from t0 + 2000 - 1 and catches #2001 cleanly!
            c.refresh(force: true)
            let okPass2 = await waitUntilAsync(timeout: 15.0) {
                c.state.reports.first?.lastReplyDate == t0.addingTimeInterval(2001)
                    && c.state.unread.contains(where: { $0.reply.id == 2001 })
                    && c.status == ErrorFeedback.text("Replies checked. Unread reminders stay until you click them.")
            }
            XCTAssertTrue(okPass2)
            let id2000Count = c.state.unread.filter { $0.reply.id == 2000 }.count
            XCTAssertEqual(id2000Count, 1, "Boundary overlap reply #2000 must appear exactly once (neither duplicated nor dropped, B9-71)")
            let expectedIDs = Set<Int64>(1...2001)
            XCTAssertEqual(Set(c.state.unread.map(\.reply.id)), expectedIDs, "All 2,001 replies must be preserved in memory")
            await c.waitForPersistenceForTesting()
            let reloaded2001 = try FeedbackFollowUpState.load(from: f)
            XCTAssertEqual(reloaded2001.unread.filter { $0.reply.id == 2000 }.count, 1)
            XCTAssertEqual(Set(reloaded2001.unread.map(\.reply.id)), expectedIDs, "All 2,001 replies must persist cleanly on disk")
        }
    }

    // MARK: - H8-19: Start New Report rotates UUID without untracking previous pending report

    @MainActor
    func testH8_19_StartNewReportRotatesUUIDWithoutUntrackingPreviousPendingReport() async throws {
        Round8MockGitHubProtocol.lock.lock()
        Round8MockGitHubProtocol.handler = { _ in (200, [:], Data("[]".utf8)) }
        Round8MockGitHubProtocol.lock.unlock()
        let file = iso.rootDirectory.appendingPathComponent("h8-19.json")
        let mockSession = makeMockSession()
        defer { mockSession.invalidateAndCancel() }
        let followUp = FeedbackFollowUpController(file: file, session: mockSession, defaults: try makeIsolatedDefaults(), attachmentJobsProvider: { [] })
        let draft = GeneralFeedbackDraftStore()
        let firstIncident = draft.trackingIncident

        followUp.register(firstIncident)
        await followUp.waitForPersistenceForTesting()
        XCTAssertTrue(followUp.state.reports.contains(where: { $0.incident == firstIncident.id }))

        draft.startNewReport()
        let secondIncident = draft.trackingIncident
        XCTAssertNotEqual(firstIncident.id, secondIncident.id, "New Report must rotate to a fresh incident UUID")
        followUp.register(secondIncident)
        await followUp.waitForPersistenceForTesting()

        XCTAssertTrue(followUp.state.reports.contains(where: { $0.incident == firstIncident.id }),
                      "Previous pending report must stay tracked after starting a new report")
        XCTAssertTrue(followUp.state.reports.contains(where: { $0.incident == secondIncident.id }))
        followUp.enable(false)
        await followUp.waitForPersistenceForTesting()
    }

    // MARK: - H8-20: Deferred init and async review hydration stay off main thread and drop deleted job

    @MainActor
    func testH8_20_DeferredInitAndAsyncAttachmentReviewDropDeletedJobWithoutBlockingMain() throws {
        Round8MockGitHubProtocol.lock.lock()
        Round8MockGitHubProtocol.handler = { _ in (200, [:], Data("[]".utf8)) }
        Round8MockGitHubProtocol.lock.unlock()
        let file = iso.rootDirectory.appendingPathComponent("h8-20.json")
        let mockSession = makeMockSession()
        defer { mockSession.invalidateAndCancel() }
        let enteredJobsScan = DispatchSemaphore(value: 0)
        let releaseJobsScan = DispatchSemaphore(value: 0)
        var scanRanOnMain = true

        let controller = FeedbackFollowUpController(
            file: file,
            session: mockSession,
            defaults: try makeIsolatedDefaults(),
            attachmentJobsProvider: {
                scanRanOnMain = Thread.isMainThread
                enteredJobsScan.signal()
                _ = releaseJobsScan.wait(timeout: .now() + 5)
                return []
            },
            deferInitialLoad: true
        )
        XCTAssertEqual(enteredJobsScan.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(scanRanOnMain, "Deferred initial load must scan attachment jobs off @MainActor")
        var heartbeat = false
        DispatchQueue.main.async { heartbeat = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { heartbeat })
        releaseJobsScan.signal()

        // Test async attachment draft hydration discarding a deleted job.
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: "# doc", sample: "# doc", originalURL: nil, provenance: "test", displayName: "doc.md", mode: "document")
        draft.includeDocument = true
        let zip = try draft.prepareDocumentAttachment()
        let job = try FeedbackAttachmentJob.prepare(draft, zip: zip, expectedZipSHA256: draft.attachmentZipSHA256)

        let enteredHydrate = DispatchSemaphore(value: 0)
        let releaseHydrate = DispatchSemaphore(value: 0)
        var hydratorRanOnMain = true
        var showedReviewed = false
        controller.attachmentDraftHydrator = { j in
            hydratorRanOnMain = Thread.isMainThread
            enteredHydrate.signal()
            _ = releaseHydrate.wait(timeout: .now() + 5)
            return j.draft()
        }
        controller.showReviewedDraftHandler = { _ in showedReviewed = true }

        let reviewFinished = expectation(description: "stale review dropped")
        var reviewOpened = true
        controller.reviewAttachmentJob(job) { opened in
            reviewOpened = opened
            reviewFinished.fulfill()
        }
        XCTAssertEqual(enteredHydrate.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(hydratorRanOnMain, "reviewAttachmentJob must hydrate sidecar draft off @MainActor")

        // Delete the job while hydration is in flight!
        controller.deleteAttachmentJob(job)
        releaseHydrate.signal()
        wait(for: [reviewFinished], timeout: 5)
        XCTAssertFalse(reviewOpened, "Stale review must be discarded after job deletion")
        XCTAssertFalse(showedReviewed)
    }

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

    @MainActor
    func testH8_24_ScopedFollowUpFailurePreservedAcrossUnrelatedReplyRefreshSuccess() async throws {
        let file = iso.rootDirectory.appendingPathComponent("h8-24.json")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var st = FeedbackFollowUpState()
        let inc = UUID()
        st.register(incident: inc, date: t0)
        try st.associate(incident: inc, candidates: [FeedbackIssue(number: 77, title: "T", body: "Incident: \(inc.uuidString)", author: "u", createdAt: t0)], manual: true)
        try st.save(to: file)

        Round8MockGitHubProtocol.lock.lock()
        Round8MockGitHubProtocol.handler = { _ in (200, [:], Data("[]".utf8)) }
        Round8MockGitHubProtocol.lock.unlock()

        // Create a staged uploaded job whose revoke call fails with a network error.
        let attInc = ErrorIncident(kind: .renderer, source: .app)
        let attDraft = IncidentDraft(attInc)
        attDraft.materialContext = FeedbackMaterialContext(document: "# a", sample: "# a", originalURL: nil, provenance: "test", displayName: "a.md", mode: "document")
        attDraft.includeDocument = true
        let zip = try attDraft.prepareDocumentAttachment()
        var job = try FeedbackAttachmentJob.prepare(attDraft, zip: zip, expectedZipSHA256: attDraft.attachmentZipSHA256)
        let hex64 = String(repeating: "a", count: 64)
        job.receipt = FeedbackAttachmentReceipt(
            id: hex64,
            url: nil,
            size: job.zipSize ?? 1,
            sha256: job.zipSHA256 ?? hex64,
            delete_token: hex64,
            expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
            visibility: "private"
        )
        job.uploadState = .uploaded
        try job.save()

        let failConfig = URLSessionConfiguration.ephemeral
        failConfig.protocolClasses = [Round8MockGitHubProtocol.self]
        let failSession = URLSession(configuration: failConfig)
        Round8MockGitHubProtocol.lock.lock()
        Round8MockGitHubProtocol.handler = { req in
            if req.url?.host == "t.xykong.cc" {
                return (500, [:], Data())
            }
            return (200, [:], Data("[]".utf8))
        }
        Round8MockGitHubProtocol.lock.unlock()

        let controller = FeedbackFollowUpController(file: file, session: failSession, defaults: try makeIsolatedDefaults())
        controller.attachmentClientProvider = { FeedbackAttachmentClient(configuration: failConfig) }

        controller.deleteAttachmentJob(job)
        let sawDeleteFailure = await waitUntilAsync(timeout: 5.0) { controller.scopedFailures[.attachmentDelete(attInc.id, job.key)] != nil }
        XCTAssertTrue(sawDeleteFailure)
        let failure = try XCTUnwrap(controller.scopedFailures[.attachmentDelete(attInc.id, job.key)])
        XCTAssertEqual(failure.incident.stage, "attachment-delete")

        // Now run an unrelated successful reply refresh -> attachment deletion failure MUST remain intact!
        controller.refresh(force: true)
        let sawRefreshSuccess = await waitUntilAsync(timeout: 5.0) {
            controller.status == ErrorFeedback.text("Replies checked. Unread reminders stay until you click them.")
        }
        XCTAssertTrue(sawRefreshSuccess)
        XCTAssertNotNil(controller.scopedFailures[.attachmentDelete(attInc.id, job.key)],
                        "Unrelated successful reply refresh must not wipe an active attachment deletion failure")

        var reportedDraft: IncidentDraft?
        var wasReview = false
        controller.reportFailureHandler = { draft, review in
            reportedDraft = draft
            wasReview = review
        }
        controller.reviewFailure(failure)
        XCTAssertEqual(reportedDraft?.incident.id, failure.incident.id)
        XCTAssertTrue(wasReview)
    }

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

    @MainActor
    func testH8_26_EmptyDiagnosticsEditPreservedAcrossClearAndAsyncSummary() {
        let store = GeneralFeedbackDraftStore()
        XCTAssertFalse(store.hasInitializedDiagnostics)
        store.applyGeneratedDiagnostics("BASE DIAGNOSTICS")
        XCTAssertTrue(store.hasInitializedDiagnostics)
        XCTAssertFalse(store.hasUserEditedDiagnostics)

        // User explicitly deletes ALL diagnostic text to `""`.
        store.diagnostics = ""
        XCTAssertTrue(store.hasUserEditedDiagnostics, "Clearing all text must still count as an intentional user edit")

        // Clear Settings History must NOT regenerate diagnostics!
        var regenerated = false
        store.applyClearSettingsHistoryResult(cleared: true) { regenerated = true }
        XCTAssertFalse(regenerated)
        XCTAssertEqual(store.diagnostics, "")

        // Late async QuickLook summary completion must NOT overwrite the empty edit!
        store.appendAsyncDiagnosticsIfUnedited("\n## Quick Look diagnostics\n- signature: valid", expectingBase: "BASE DIAGNOSTICS")
        XCTAssertEqual(store.diagnostics, "")

        // Explicit Reset Diagnostics (`applyGeneratedDiagnostics`) restores generated text and clears edit flag.
        store.applyGeneratedDiagnostics("FRESH DIAGNOSTICS")
        XCTAssertEqual(store.diagnostics, "FRESH DIAGNOSTICS")
        XCTAssertFalse(store.hasUserEditedDiagnostics)
    }

    // MARK: - H8-27: Editing, mode switch, or removing resources during delayed chooseDocument clears busy status

    @MainActor
    func testH8_27_AbandoningDelayedDocumentChooseClearsBusyStatus() throws {
        let doc1 = iso.rootDirectory.appendingPathComponent("first.md")
        let doc2 = iso.rootDirectory.appendingPathComponent("second.md")
        try "# First".write(to: doc1, atomically: true, encoding: .utf8)
        try "# Second".write(to: doc2, atomically: true, encoding: .utf8)

        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: "# Initial", sample: "sample", originalURL: doc1, provenance: "test", displayName: "first.md", mode: "sample")
        let window = FeedbackMaterialWindow(draft)
        let probeDeadline = Date().addingTimeInterval(2.0)
        while !window.hasCompletedInitialSpillProbeForTesting && Date() < probeDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        let enteredRead = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        window.documentReaderForTesting = { url in
            enteredRead.signal()
            _ = releaseRead.wait(timeout: .now() + 5)
            return try FeedbackReproduction.document(url)
        }

        window.beginChooseDocumentForTesting(doc2)
        XCTAssertEqual(enteredRead.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(window.statusTextForTesting, ErrorFeedback.text("Preparing current document…"))

        // User edits sample before delayed read completes -> busy status must clear immediately!
        window.setEditorTextForTesting("edited sample")
        XCTAssertNotEqual(window.statusTextForTesting, ErrorFeedback.text("Preparing current document…"))
        XCTAssertFalse(window.isChoosingDocumentForTesting)
        XCTAssertTrue(window.isSaveEnabledForTesting)

        releaseRead.signal()
        // Allow stale callback to drain and verify it does NOT clobber the user's edited sample or re-stick status.
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        XCTAssertEqual(window.sampleTextForTesting, "edited sample")
        XCTAssertNotEqual(window.statusTextForTesting, ErrorFeedback.text("Preparing current document…"))
    }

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

    @MainActor
    func testH8_29_MaterialWindowFitsShort720ptDisplayWithOuterScrollView() {
        let geometry = FeedbackMaterialWindow.fittedWindowGeometry(forVisibleFrame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        XCTAssertLessThanOrEqual(geometry.initialSize.height, 720, "Initial height must fit inside a 720pt visible screen")
        XCTAssertLessThanOrEqual(geometry.minSize.height, 680, "Minimum height must allow shrinking on a 720pt display")

        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        let controller = FeedbackMaterialWindow(draft)
        XCTAssertTrue(controller.window?.contentView?.subviews.first is NSScrollView,
                      "Outer form must live inside an NSScrollView so all actions stay reachable on short displays")
    }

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
