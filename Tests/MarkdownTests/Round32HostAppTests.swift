import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round32HostMockProtocol: URLProtocol {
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

private final class Round32WebNavigationDelegate: NSObject, WKNavigationDelegate {
    var onFinish: (() -> Void)?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onFinish?()
    }
}

/// Isolated regression tests for Round 32 Wave R32-3 (Host App & CLI: H-01..H-10).
final class Round32HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r32-host")
        Round32HostMockProtocol.setHandler(nil)
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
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
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
        Round32HostMockProtocol.setHandler(nil)
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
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
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    private func makeIsolatedAttachmentClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round32HostMockProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func makeIsolatedTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r32-host-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func writeUTF8(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func readAllFromPipe(_ readFD: Int32) -> Data {
        var result = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(readFD, &buf, buf.count)
            if n > 0 {
                result.append(buf, count: n)
            } else {
                break
            }
        }
        return result
    }

    // MARK: - H-01 (P0): Failed document change must preserve prior review record & resource digests


    // MARK: - H-02 (P1): First manual diagnostic edit after Restore Saved Materials survives history clear, in-flight save, and sync


    // MARK: - H-03 (P1): Text-only failed report save must not hide separately saved reproduction materials


    // MARK: - H-04 (P2): Late Source View binding supplies NSNull() for absent saved snapshot and verifies JS return

    @MainActor
    func testH32_04_lateSourceViewBindingSuppliesNullSavedArgumentAndChecksReturnValue() throws {
        let tmp = try makeIsolatedTempDir("h04")
        let docA = tmp.appendingPathComponent("fresh-\(UUID().uuidString).md")
        try writeUTF8("# Fresh File\n", to: docA)
        let canonA = DocumentOpenSupport.canonicalPhysicalPath(for: docA)
        let expectedDocIDA = ReadingJourneyStore.documentID(canonicalPath: canonA)
        XCTAssertNil(ReadingJourneyStore.shared.state(canonicalPath: canonA))

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let navDelegate = Round32WebNavigationDelegate()
        var pageLoaded = false
        navDelegate.onFinish = { pageLoaded = true }
        webView.navigationDelegate = navDelegate
        let html = """
        <!doctype html><html><body><script>
        window.__bindCalls = [];
        window.__bindShouldSucceed = true;
        window.bindReadingDocumentIdentity = function(docId, generation, saved) {
            window.__bindCalls.push({
                docId: docId,
                generation: generation,
                savedIsNull: saved === null,
                argCount: arguments.length
            });
            return window.__bindShouldSucceed;
        };
        </script></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
        XCTAssertTrue(waitUntil(timeout: 5.0) { pageLoaded }, "Headless WKWebView must load stub page")

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.setCanonicalFilePathForTesting(nil)
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        coord.canonicalPathResolverForTesting = { url in
            if url == docA {
                _ = gate.wait(timeout: .now() + 5.0)
                return canonA
            }
            return DocumentOpenSupport.canonicalPhysicalPath(for: url)
        }
        var renderDone = false
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderDone = true
        }

        coord.render(
            webView: webView,
            content: "# Fresh File\n",
            fileURL: docA,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { renderDone && coord.isDOMMountedForTesting })
        XCTAssertNil(coord.committedDOMCanonicalPathForTesting)

        // Release delayed canonical lookup with no reading record -> JS MUST be called with saved === null (no ReferenceError!).
        gate.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { coord.lastLateReadingIdentityBindResultForTesting != nil })
        XCTAssertEqual(coord.lastLateReadingIdentityBindResultForTesting?.bound, true)
        XCTAssertEqual(coord.committedDOMCanonicalPathForTesting, canonA)

        var jsCalls: [[String: Any]]?
        webView.evaluateJavaScript("window.__bindCalls") { value, err in
            XCTAssertNil(err)
            jsCalls = value as? [[String: Any]]
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { jsCalls != nil })
        XCTAssertEqual(jsCalls?.count, 1)
        XCTAssertEqual(jsCalls?.first?["docId"] as? String, expectedDocIDA)
        XCTAssertEqual(jsCalls?.first?["savedIsNull"] as? Bool, true)
        XCTAssertEqual(jsCalls?.first?["argCount"] as? Int, 3)

        // Negative control: when window.bindReadingDocumentIdentity returns false, native must NOT mark bound!
        var flipped = false
        webView.evaluateJavaScript("window.__bindShouldSucceed = false; true;") { _, _ in flipped = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { flipped })

        let coordReject = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coordReject.setCanonicalFilePathForTesting(nil)
        coordReject.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)
        var renderDone2 = false
        coordReject.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderDone2 = true
        }
        let gate2 = DispatchSemaphore(value: 0)
        defer { gate2.signal() }
        coordReject.canonicalPathResolverForTesting = { _ in
            _ = gate2.wait(timeout: .now() + 5.0)
            return canonA
        }
        coordReject.render(
            webView: webView,
            content: "# Fresh File\n",
            fileURL: docA,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { renderDone2 && coordReject.isDOMMountedForTesting })
        gate2.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { coordReject.lastLateReadingIdentityBindResultForTesting != nil })
        XCTAssertEqual(coordReject.lastLateReadingIdentityBindResultForTesting?.bound, false)
        XCTAssertNil(coordReject.committedDOMCanonicalPathForTesting, "Rejected JS bind must not mark native canonical path bound")
    }

    // MARK: - H-05 (P2): PDF failure notice becomes Export Again after same-file reload and never exports another file

    @MainActor
    func testH32_05_pdfChooseAnotherFolderBecomesExportAgainAfterReloadAndGuardsOtherFile() throws {
        let tmp = try makeIsolatedTempDir("h05")
        let docA = tmp.appendingPathComponent("a.md")
        let docB = tmp.appendingPathComponent("b.md")
        try writeUTF8("# Doc A\n", to: docA)
        try writeUTF8("# Doc B\n", to: docB)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = webView
        defer { hostWindow.close() }
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)
        let originalScope = coord.errorRegistry.scope

        var savePanelRequests = 0
        var reopenedURLs: [URL] = []
        coord.pdfSavePanelProviderForTesting = { _, _, completion in
            savePanelRequests += 1
            completion(nil, 1.0) // User cancelled panel after verifying one-click open
        }
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
        }

        // 1. Deliver terminal PDF failure on docA (scope S1).
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "a.pdf",
            expectedFileURL: docA,
            exportScope: originalScope,
            frozenSettings: ["testMarker": "frozen-s1"],
            attemptSequence: 1,
            coordinator: coord,
            stage: "print-pdf",
            reopenOriginalDocument: { url in reopenedURLs.append(url) }
        )
        let initialNotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.first)
        XCTAssertEqual(initialNotice.recoveryTitleKeyForTesting, "Choose Another Folder")
        XCTAssertEqual(initialNotice.incidentScope, originalScope)

        // 2. Reload the SAME file (promotes a new incident scope S2).
        _ = coord.errorRegistry.rotateScopeForSameDocument()
        let reloadedScope = coord.errorRegistry.scope
        XCTAssertNotEqual(reloadedScope, originalScope)
        coord.render(
            webView: webView,
            content: "# Doc A Reloaded\n",
            fileURL: docA,
            viewMode: .preview,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { initialNotice.recoveryTitleKeyForTesting == "Export Again" })
        XCTAssertEqual(initialNotice.incidentScope, originalScope, "Failed incident diagnostics/scope must stay frozen")

        // 3. One click on Export Again must open the PDF save panel directly instead of reopening docA!
        initialNotice.performRecoveryForTesting()
        XCTAssertEqual(savePanelRequests, 1, "H32-05: One click after same-file reload must open PDF save panel")
        XCTAssertTrue(reopenedURLs.isEmpty, "Must not take reopen-document fallback when same file is still open")

        // 4. Switching to docB and clicking a notice from docA must NEVER export docB!
        let scopeForDocA = coord.errorRegistry.scope
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "a.pdf",
            expectedFileURL: docA,
            exportScope: scopeForDocA,
            frozenSettings: [:],
            attemptSequence: 2,
            coordinator: coord,
            stage: "print-pdf",
            reopenOriginalDocument: { url in reopenedURLs.append(url) }
        )
        let docANotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.first)
        coord.bindForTesting(webView: webView, fileURL: docB, rendererReady: true)
        docANotice.performRecoveryForTesting()
        XCTAssertEqual(savePanelRequests, 1, "Must NEVER export docB when clicking docA's notice")
        XCTAssertEqual(reopenedURLs, [docA], "Must reopen docA instead of exporting docB")
    }

    // MARK: - H-06 (P2): Timed-out position jump Try Again works after reload & later position always wins

    @MainActor
    func testH32_06_timedOutPositionJumpTryAgainWorksAfterReloadAndLaterPositionWins() throws {
        let tmp = try makeIsolatedTempDir("h06")
        let docA = tmp.appendingPathComponent("pos.md")
        try writeUTF8("# Top\n\nline 42\n", to: docA)
        let canonA = DocumentOpenSupport.canonicalPhysicalPath(for: docA)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.setCanonicalFilePathForTesting(canonA)
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)
        coord.positionNavigationTimeoutForTesting = 0.08
        var renderCompletions = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderCompletions += 1
        }

        // First render mounts DOM cleanly.
        coord.render(
            webView: webView,
            content: "# Top\n\nline 42\n",
            fileURL: docA,
            viewMode: .preview,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { renderCompletions == 1 && coord.isDOMMountedForTesting })

        // 1. Trigger a timed-out explicit position jump to line 42.
        var attemptedLines: [Int] = []
        var shouldAnswer = false
        coord.positionNavigatorForTesting = { pos, cb in
            if case .line(let n) = pos { attemptedLines.append(n) }
            if shouldAnswer {
                cb(.success(true))
            }
        }
        coord.navigateToExplicitPosition(.line(42), in: webView, for: docA, canonicalPath: canonA, pendingID: nil)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) {
                webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
            },
            "Timed-out position jump must show Try Again notice"
        )
        let timedOutNotice = try XCTUnwrap(
            webView.subviews.compactMap { $0 as? IncidentNotice }.first { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        )
        let preReloadScope = coord.errorRegistry.scope

        // 2. Reload same file -> promotes new scope S2!
        _ = coord.errorRegistry.rotateScopeForSameDocument()
        XCTAssertNotEqual(coord.errorRegistry.scope, preReloadScope)
        coord.render(
            webView: webView,
            content: "# Top\n\nline 42 updated\n",
            fileURL: docA,
            viewMode: .preview,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { renderCompletions == 2 && coord.isDOMMountedForTesting })

        // 3. Click Try Again on the pre-reload notice -> MUST retry line 42 and retire notice on success!
        shouldAnswer = true
        timedOutNotice.performRecoveryForTesting()
        XCTAssertTrue(
            waitUntil(timeout: 2.0) {
                attemptedLines == [42, 42]
                    && webView.subviews.compactMap { $0 as? IncidentNotice }.allSatisfy { !($0.noticeGroupKey?.hasPrefix("position-jump:") ?? false) }
            },
            "H32-06: Try Again after reload must retry line 42 and clear notice on success; attemptedLines=\(attemptedLines)"
        )

        // 4. Later explicit position always wins: time out line 10, reload, succeed line 99 -> stale line 10 notice is retired AND clicking it never jumps back to line 10!
        attemptedLines.removeAll()
        shouldAnswer = false
        coord.navigateToExplicitPosition(.line(10), in: webView, for: docA, canonicalPath: canonA, pendingID: nil)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) {
                webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
            }
        )
        let staleLine10Notice = try XCTUnwrap(
            webView.subviews.compactMap { $0 as? IncidentNotice }.first { $0.noticeGroupKey?.hasPrefix("position-jump:") == true }
        )
        _ = coord.errorRegistry.rotateScopeForSameDocument()
        shouldAnswer = true
        coord.navigateToExplicitPosition(.line(99), in: webView, for: docA, canonicalPath: canonA, pendingID: nil)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) {
                attemptedLines == [10, 99]
                    && webView.subviews.compactMap { $0 as? IncidentNotice }.allSatisfy { !($0.noticeGroupKey?.hasPrefix("position-jump:") ?? false) }
            },
            "Later successful jump under new scope must retire earlier scope's position-jump notice"
        )
        // Clicking the detached stale notice must NOT navigate back to line 10.
        staleLine10Notice.performRecoveryForTesting()
        XCTAssertEqual(attemptedLines, [10, 99], "Stale superseded position notice must never overwrite later explicit position")
    }

    // MARK: - H-07 (P2): Successful attachment deletion clears earlier pending/failed delete warning


    // MARK: - H-08 (P2): Host disclosure banner reflects Include diagnostics toggle and matches generated GitHub URL


    // MARK: - H-09 (P3): Restore Saved Materials enforces the 10-draft archive cap


    // MARK: - H-10 (P3): --default-md-state and --quicklook-diagnostics emit localized stderr notice on stdout pipe failure

    func testH32_10_readOnlyCLICommandsEmitLocalizedStderrNoticeWhenStdoutPipeFails() throws {
        CLITerminalIO.installPipePolicy()
        let locales = ["en", "zh-Hans", "de", "es", "fr", "ar"]

        for lang in locales {
            // 1. Closed stdout pipe + writable stderr pipe for --default-md-state
            do {
                var outPipe: [Int32] = [0, 0]
                var errPipe: [Int32] = [0, 0]
                XCTAssertEqual(Darwin.pipe(&outPipe), 0)
                XCTAssertEqual(Darwin.pipe(&errPipe), 0)
                Darwin.close(outPipe[0])
                defer {
                    Darwin.close(outPipe[1])
                    Darwin.close(errPipe[0])
                }
                let code = try CLITerminalIO.deliverDefaultMDStateResult(
                    state: ["net.daringfireball.markdown": "com.apple.TextEdit"],
                    languagePreference: lang,
                    stdoutFD: outPipe[1],
                    stderrFD: errPipe[1],
                    budgetSeconds: 1.0
                )
                Darwin.close(errPipe[1])
                let stderrText = String(decoding: readAllFromPipe(errPipe[0]), as: UTF8.self)
                XCTAssertEqual(code, 1, "Failed stdout delivery for --default-md-state must return 1 (lang=\(lang))")
                let expected = CLIErrorGuidance.localized(
                    "Default Markdown editor state could not be written to stdout. Redirect output to a writable destination and try again.",
                    languagePreference: lang
                )
                XCTAssertEqual(stderrText.trimmingCharacters(in: .whitespacesAndNewlines), expected, "Must emit localized notice (lang=\(lang))")
                if lang != "en" {
                    XCTAssertNotEqual(expected, "Default Markdown editor state could not be written to stdout. Redirect output to a writable destination and try again.", "Key must be translated for \(lang)")
                }
            }

            // 2. Closed stdout pipe + writable stderr pipe for --quicklook-diagnostics
            do {
                var outPipe: [Int32] = [0, 0]
                var errPipe: [Int32] = [0, 0]
                XCTAssertEqual(Darwin.pipe(&outPipe), 0)
                XCTAssertEqual(Darwin.pipe(&errPipe), 0)
                Darwin.close(outPipe[0])
                defer {
                    Darwin.close(outPipe[1])
                    Darwin.close(errPipe[0])
                }
                let code = CLITerminalIO.deliverQuickLookDiagnosticsResult(
                    summary: "QuickLook bundle=com.markdownquicklook.app.preview",
                    languagePreference: lang,
                    stdoutFD: outPipe[1],
                    stderrFD: errPipe[1],
                    budgetSeconds: 1.0
                )
                Darwin.close(errPipe[1])
                let stderrText = String(decoding: readAllFromPipe(errPipe[0]), as: UTF8.self)
                XCTAssertEqual(code, 1, "Failed stdout delivery for --quicklook-diagnostics must return 1 (lang=\(lang))")
                let expected = CLIErrorGuidance.localized(
                    "Quick Look diagnostics could not be written to stdout. Redirect output to a writable destination and try again.",
                    languagePreference: lang
                )
                XCTAssertEqual(stderrText.trimmingCharacters(in: .whitespacesAndNewlines), expected, "Must emit localized notice (lang=\(lang))")
                if lang != "en" {
                    XCTAssertNotEqual(expected, "Quick Look diagnostics could not be written to stdout. Redirect output to a writable destination and try again.", "Key must be translated for \(lang)")
                }
            }
        }

        // 3. Positive control: writable stdout keeps JSON clean and stderr empty with exit 0!
        do {
            var outPipe: [Int32] = [0, 0]
            var errPipe: [Int32] = [0, 0]
            XCTAssertEqual(Darwin.pipe(&outPipe), 0)
            XCTAssertEqual(Darwin.pipe(&errPipe), 0)
            defer {
                Darwin.close(outPipe[0])
                Darwin.close(errPipe[0])
            }
            let code = try CLITerminalIO.deliverDefaultMDStateResult(
                state: ["net.daringfireball.markdown": "com.apple.TextEdit"],
                languagePreference: "en",
                stdoutFD: outPipe[1],
                stderrFD: errPipe[1],
                budgetSeconds: 1.0
            )
            Darwin.close(outPipe[1])
            Darwin.close(errPipe[1])
            XCTAssertEqual(code, 0)
            let outData = readAllFromPipe(outPipe[0])
            let errData = readAllFromPipe(errPipe[0])
            XCTAssertTrue(errData.isEmpty)
            let decoded = try JSONSerialization.jsonObject(with: outData) as? [String: String]
            XCTAssertEqual(decoded, ["net.daringfireball.markdown": "com.apple.TextEdit"])
        }
    }
}
