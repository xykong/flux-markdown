import XCTest
import AppKit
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
        let md = #"![pic](my\ image\ \(1\).png)"#

        let refs = MarkdownImageDataCollector.referencedLocalImageURLs(from: docURL, content: md)
        XCTAssertEqual(refs, [imgURL.resolvingSymlinksInPath().standardizedFileURL])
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
        XCTAssertLessThan(incremental.bytesScanned, first.bytesScanned / 2)

        // Rewrite head in-place while also appending -> checkpoint must invalidate and match full scan
        let rewriter = try FileHandle(forWritingTo: url)
        try rewriter.seek(toOffset: 0)
        try rewriter.write(contentsOf: Data("REWRITTEN-HEAD\n\n".utf8))
        try rewriter.seekToEnd()
        try rewriter.write(contentsOf: Data("Final append\n\n".utf8))
        try rewriter.close()

        let afterRewrite = try PreviewFileReader.readTail(url, window: window, previous: incremental)
        let fullAfterRewrite = try PreviewFileReader.readTail(url, window: window)
        XCTAssertEqual(afterRewrite.content, fullAfterRewrite.content)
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

    func testErrorFeedbackReportDispatchesSafelyOffMainThread() {
        let exp = expectation(description: "off-main report dispatches to main")
        let incident = ErrorFeedback.capture(.reload)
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
}
