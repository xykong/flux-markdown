import XCTest
import AppKit
import PDFKit
import WebKit

private final class TelemetryRedirectTestProtocol: URLProtocol {
    static var redirectTriggered = false
    static var targetRequested = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url?.host == "t.xykong.cc" {
            Self.redirectTriggered = true
            let redirect = HTTPURLResponse(
                url: request.url!,
                statusCode: 307,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://evil.example/collect"]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: "https://evil.example/collect")!), redirectResponse: redirect)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            Self.targetRequested = true
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

final class AuditEpic4Tests: XCTestCase {

    func testMarkdownImageCollectorUnescapesSpacesAndParentheses() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("img-unescape-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("my image (1).png")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try png.write(to: imgURL)
        let docURL = dir.appendingPathComponent("doc.md")
        let expected: Set<URL> = [imgURL.resolvingSymlinksInPath().standardizedFileURL]

        // CommonMark / markdown-it 14.3.3 accepts angle-bracketed spaces and %20 + escaped parens,
        // and does NOT parse backslash-escaped spaces in bare destinations as images (S2-09).
        XCTAssertEqual(
            MarkdownImageDataCollector.referencedLocalImageURLs(from: docURL, content: #"![pic](<my image \(1\).png>)"#),
            expected
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.referencedLocalImageURLs(from: docURL, content: #"![pic](my%20image%20\(1\).png)"#),
            expected
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.referencedLocalImageURLs(from: docURL, content: #"![pic](my\ image\ \(1\).png)"#),
            []
        )
    }

    func testIncrementalTailScanMatchesFullScanAndReducesBytesScanned() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tail-inc-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }

        var initial = "# Header\n\n"
        for i in 0..<200 {
            initial += "Section \(i)\n\n```swift\nlet value\(i) = \(i)\n```\n\nParagraph \(i) with content.\n\n"
        }
        try Data(initial.utf8).write(to: url)

        let window = 1024
        let first = try PreviewFileReader.readTail(url, window: window)
        XCTAssertNotNil(first.tailCheckpoint)
        XCTAssertGreaterThan(first.bytesScanned, 4096)

        // Unchanged revision reuses checkpoint cleanly, scanning only the tail window instead of the whole prefix.
        let unchanged = try PreviewFileReader.readTail(url, window: window, previous: first)
        XCTAssertEqual(unchanged.content, first.content)
        XCTAssertEqual(unchanged.startByte, first.startByte)
        XCTAssertEqual(unchanged.startLine, first.startLine)
        XCTAssertLessThan(unchanged.bytesScanned, first.bytesScanned / 2)

        // Append new prose to the same file
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("Appended block 1\n\nAppended block 2\n\n".utf8))
        try handle.close()

        let incremental = try PreviewFileReader.readTail(url, window: window, previous: first)
        let full = try PreviewFileReader.readTail(url, window: window)

        XCTAssertEqual(incremental.content, full.content)
        XCTAssertEqual(incremental.startByte, full.startByte)
        XCTAssertEqual(incremental.startLine, full.startLine)

        // Same-size middle edit that adds a newline between byte 64 and boundary must invalidate checkpoint.
        let midOffset = UInt64(first.startByte / 2)
        let midEditor = try FileHandle(forWritingTo: url)
        try midEditor.seek(toOffset: midOffset)
        try midEditor.write(contentsOf: Data("\n\n\n".utf8))
        try midEditor.close()

        let afterSameSizeMidEdit = try PreviewFileReader.readTail(url, window: window, previous: incremental)
        let fullAfterSameSizeMidEdit = try PreviewFileReader.readTail(url, window: window)
        XCTAssertEqual(afterSameSizeMidEdit.content, fullAfterSameSizeMidEdit.content)
        XCTAssertEqual(afterSameSizeMidEdit.startLine, fullAfterSameSizeMidEdit.startLine)

        // Growing file with middle-of-prefix edit (opening a fence in the skipped gap) must match full scan.
        let fenceEditor = try FileHandle(forWritingTo: url)
        try fenceEditor.seek(toOffset: midOffset)
        try fenceEditor.write(contentsOf: Data("\n```\n".utf8))
        try fenceEditor.seekToEnd()
        try fenceEditor.write(contentsOf: Data("Final append\n\n".utf8))
        try fenceEditor.close()

        let afterRewrite = try PreviewFileReader.readTail(url, window: window, previous: afterSameSizeMidEdit)
        let fullAfterRewrite = try PreviewFileReader.readTail(url, window: window)
        XCTAssertEqual(afterRewrite.content, fullAfterRewrite.content)
        XCTAssertEqual(afterRewrite.startByte, fullAfterRewrite.startByte)
        XCTAssertEqual(afterRewrite.startLine, fullAfterRewrite.startLine)
    }

    func testTelemetryReadSnapshotCachesReadsAndBlocksRedirects() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        TelemetryRedirectTestProtocol.redirectTriggered = false
        TelemetryRedirectTestProtocol.targetRequested = false
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TelemetryRedirectTestProtocol.self]
        let telemetry = UsageTelemetry(directory: dir, configuration: config)

        let first = try XCTUnwrap(telemetry.readSnapshot())
        let readsAfterInit = telemetry.diskReadCount
        for _ in 0..<10 {
            XCTAssertEqual(telemetry.readSnapshot(), first)
        }
        // Repeated 1 Hz reads hit stat-fingerprint cache without extra JSON disk decodes.
        XCTAssertEqual(telemetry.diskReadCount, readsAfterInit)

        // Cross-process opt-out invalidates cache immediately via atomic replacement inode/mtime.
        let otherProcess = UsageTelemetry(directory: dir, configuration: config)
        XCTAssertTrue(otherProcess.setEnabled(false))
        XCTAssertEqual(telemetry.readSnapshot()?.enabled, false)

        // Redirect must be refused by TelemetryRedirectBlocker.
        XCTAssertTrue(telemetry.setEnabled(true))
        telemetry.transaction { $0.record(source: "app", version: "1.64.942", os: "15.0", at: Date(), seconds: 10, views: 1) }
        let exp = expectation(description: "flush completes without following redirect")
        telemetry.flush { success in
            XCTAssertFalse(success)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 3)
        XCTAssertTrue(TelemetryRedirectTestProtocol.redirectTriggered)
        XCTAssertFalse(TelemetryRedirectTestProtocol.targetRequested)
    }

    func testSearchLaunchPolicyTeamIDEnforcementAndAdHocCompatibility() {
        // Ad-hoc build (expectedTeamIdentifier == nil) accepts valid QuickLook peer
        XCTAssertTrue(SearchLaunchPolicy.acceptsPeer(
            sameUser: true, validSignature: true,
            identifier: "com.xykong.Markdown.QuickLook", expectedExecutable: true,
            expectedTeamIdentifier: nil, peerTeamIdentifier: nil
        ))
        // Signed build requires matching Team ID
        XCTAssertTrue(SearchLaunchPolicy.acceptsPeer(
            sameUser: true, validSignature: true,
            identifier: "com.xykong.Markdown.QuickLook", expectedExecutable: true,
            expectedTeamIdentifier: "TEAM123456", peerTeamIdentifier: "TEAM123456"
        ))
        XCTAssertFalse(SearchLaunchPolicy.acceptsPeer(
            sameUser: true, validSignature: true,
            identifier: "com.xykong.Markdown.QuickLook", expectedExecutable: true,
            expectedTeamIdentifier: "TEAM123456", peerTeamIdentifier: "OTHER99999"
        ))
        XCTAssertFalse(SearchLaunchPolicy.acceptsPeer(
            sameUser: true, validSignature: true,
            identifier: "com.xykong.Markdown.QuickLook", expectedExecutable: true,
            expectedTeamIdentifier: "TEAM123456", peerTeamIdentifier: nil
        ))
    }

    func testWebRendererHostParityHelpers() {
        let mmdURL = URL(fileURLWithPath: "/tmp/diagram.mmd")
        let mdURL = URL(fileURLWithPath: "/tmp/doc.md")
        XCTAssertEqual(WebRendererHost.prepareRenderContent("graph LR; A-->B", for: mmdURL, isSourceView: false), "```mermaid\ngraph LR; A-->B\n```")
        XCTAssertEqual(WebRendererHost.prepareRenderContent("graph LR; A-->B", for: mmdURL, isSourceView: true), "graph LR; A-->B")
        XCTAssertEqual(WebRendererHost.prepareRenderContent("# Hi", for: mdURL, isSourceView: false), "# Hi")

        XCTAssertTrue(WebRendererHost.allowsNonLinkNavigation(url: URL(string: "flux-renderer://bundle/index.html"), isMainFrame: true))
        XCTAssertFalse(WebRendererHost.allowsNonLinkNavigation(url: URL(string: "https://example.com"), isMainFrame: true))
        XCTAssertFalse(WebRendererHost.allowsNonLinkNavigation(url: URL(string: "file:///etc/passwd"), isMainFrame: true))
        XCTAssertTrue(WebRendererHost.allowsNonLinkNavigation(url: URL(string: "https://example.com"), isMainFrame: false))

        let lightView = NSView(); lightView.appearance = NSAppearance(named: .aqua)
        let darkView = NSView(); darkView.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(WebRendererHost.resolvedTheme(for: lightView), "light")
        XCTAssertEqual(WebRendererHost.resolvedTheme(for: darkView), "dark")
    }

    func testErrorFeedbackReportDispatchesSafelyOffMainThread() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit4-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "AuditEpic4Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: dir.appendingPathComponent("shared.plist")),
            localStore: defaults,
            migrateFromAppGroup: false,
            history: nil
        )
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        let prev = ErrorFeedback.preferenceProvider
        let prevLang = DiagnosticEnvironment.defaultLanguageProvider
        var sharedFallbackCalls = 0
        ErrorFeedback.preferenceProvider = { pref }
        DiagnosticEnvironment.defaultLanguageProvider = {
            sharedFallbackCalls += 1
            XCTFail("ErrorFeedback.capture must use isolated preference language, not AppearancePreference.shared")
            return "system"
        }
        defer {
            DiagnosticEnvironment.defaultLanguageProvider = prevLang
            ErrorFeedback.preferenceProvider = prev
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let exp = expectation(description: "off-main report dispatches to main")
        let incident = ErrorFeedback.capture(.reload)
        XCTAssertEqual(sharedFallbackCalls, 0)
        let draft = IncidentDraft(incident)
        DispatchQueue.global(qos: .userInitiated).async {
            ErrorFeedback.report(draft, review: false, openURL: { _ in
                XCTAssertTrue(Thread.isMainThread)
                exp.fulfill()
                return true
            }, collectSupplement: false)
        }
        wait(for: [exp], timeout: 3)
    }

    func testPrivateFileWriterWritesAtomicOwnerOnlyFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("priv-write-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("secret.json")
        try PrivateFileWriter.writeAtomic(Data("{\"ok\":true}".utf8), to: file)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let dirPerms = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirPerms, 0o700)
    }

    func testWebRendererHostExportPDFProducesMultiPagePDFAndDetectsUnwritablePath() throws {
        final class NavWaiter: NSObject, WKNavigationDelegate {
            let onFinish: () -> Void
            init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish() }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdf-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let a4 = NSSize(width: 595.0, height: 842.0)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: a4.width, height: a4.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let webView = WKWebView(frame: NSRect(origin: .zero, size: a4))
        window.contentView = webView
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let loaded = expectation(description: "html loaded")
        let waiter = NavWaiter { loaded.fulfill() }
        webView.navigationDelegate = waiter

        var html = "<!doctype html><html><head><style>@page{size:A4 portrait;margin:15mm;}</style></head><body><h1>PDF Regression Title</h1>"
        for i in 1...55 {
            html += "<h2>Heading \(i)</h2><p>Paragraph \(i) verifies non-blocking multi-page A4 print export via runModal.</p>"
        }
        html += "</body></html>"
        webView.loadHTMLString(html, baseURL: nil)
        wait(for: [loaded], timeout: 10)

        let outURL = dir.appendingPathComponent("multi-page.pdf")
        let exported = expectation(description: "multi-page pdf exported")
        var exportOK = false
        WebRendererHost.exportPDF(from: webView, in: window, to: outURL) { ok in
            XCTAssertTrue(Thread.isMainThread)
            exportOK = ok
            exported.fulfill()
        }
        wait(for: [exported], timeout: 15)
        XCTAssertTrue(exportOK)

        let doc = try XCTUnwrap(PDFDocument(url: outURL))
        XCTAssertGreaterThanOrEqual(doc.pageCount, 2)
        let text = doc.string ?? ""
        XCTAssertTrue(text.contains("PDF Regression Title"))
        XCTAssertTrue(text.contains("Heading 55"))

        let badURL = dir.appendingPathComponent("missing-subdir/out.pdf")
        let failed = expectation(description: "unwritable destination reports failure")
        var badOK = true
        WebRendererHost.exportPDF(from: webView, in: window, to: badURL) { ok in
            XCTAssertTrue(Thread.isMainThread)
            badOK = ok
            failed.fulfill()
        }
        wait(for: [failed], timeout: 15)
        XCTAssertFalse(badOK)
    }

    func testIncrementalTailScanMatchesColdScanWhenBlankLineEndsAtExactCut() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tail-exact-cut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("log.md")
        // Build a prefix ending with a blank line at exact byte offset 200.
        let line1 = String(repeating: "a", count: 98) + "\n"      // 99 bytes
        let line2 = String(repeating: "b", count: 99) + "\n"      // 100 bytes
        let blank = "\n"                                           // 1 byte -> offset 200
        let tail = "First tail line\nSecond tail line\n\nLater paragraph\n"
        let prefix = line1 + line2 + blank
        XCTAssertEqual(prefix.utf8.count, 200)
        try Data((prefix + tail).utf8).write(to: fileURL)

        let window = tail.utf8.count // cut = (200 + tail) - tail = 200 (exact blank line end!)
        let cold1 = try PreviewFileReader.readTail(fileURL, window: window)
        XCTAssertEqual(cold1.startByte, 200)
        XCTAssertEqual(cold1.content, tail)
        XCTAssertEqual(cold1.tailCheckpoint?.lastLineWasBlank, true)

        // Incremental re-read at exact same cut must match cold scan (not skip to "Later paragraph").
        let incSame = try PreviewFileReader.readTail(fileURL, window: window, previous: cold1)
        XCTAssertEqual(incSame.startByte, cold1.startByte)
        XCTAssertEqual(incSame.startLine, cold1.startLine)
        XCTAssertEqual(incSame.content, cold1.content)
    }
}
