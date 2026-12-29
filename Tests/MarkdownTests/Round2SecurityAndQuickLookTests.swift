import AppKit
import Darwin
import WebKit
import XCTest

private final class PromotionStubProtocol: URLProtocol {
    static var requestCount = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requestCount += 1
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class Round2SecurityAndQuickLookTests: XCTestCase {

    // MARK: - S2-17: Root & ancestor directory symlink swap rejected via O_NOFOLLOW from /

    func testRootDirectorySymlinkSwapIsRejected() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("r2-root-swap-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let img = project.appendingPathComponent("pic.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)
        let secret = outside.appendingPathComponent("pic.png")
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: secret)

        let analysis = MarkdownImageDataCollector.analyze(
            from: project.appendingPathComponent("doc.md"),
            content: "![p](pic.png)",
            includeInlinePayload: false
        )
        let resource = try XCTUnwrap(analysis.authorizedResources.first)

        // Swap the trusted root directory itself to a symlink pointing outside.
        try FileManager.default.removeItem(at: project)
        try FileManager.default.createSymbolicLink(at: project, withDestinationURL: outside)

        XCTAssertThrowsError(try resource.readBounded(maxBytes: 1024))
    }

    // MARK: - S2-22: Same-size in-place modification rejected via mtime/ctime change

    func testSameSizeInPlaceModificationRejectedByAuthorizedResource() throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("r2-samesize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = dir.appendingPathComponent("pic.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02, 0x03, 0x04]).write(to: img)

        let analysis = MarkdownImageDataCollector.analyze(
            from: dir.appendingPathComponent("doc.md"),
            content: "![p](pic.png)",
            includeInlinePayload: false
        )
        let resource = try XCTUnwrap(analysis.authorizedResources.first)

        // Overwrite exact same inode with exact same length and bump mtime/ctime.
        let handle = try FileHandle(forWritingTo: img)
        handle.seek(toFileOffset: 0)
        handle.write(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x05, 0x06, 0x07, 0x08]))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: img.path)

        XCTAssertThrowsError(try resource.readBounded(maxBytes: 1024, verifyRevision: true))

        // Mid-read same-size modification (> 64 KiB chunk boundary) must ALSO be caught by post-read fstat!
        let largeImg = dir.appendingPathComponent("large.png")
        let initialBytes = Data([0x89, 0x50, 0x4E, 0x47]) + Data(repeating: 0x11, count: 150 * 1024)
        try initialBytes.write(to: largeImg)
        let largeAnalysis = MarkdownImageDataCollector.analyze(
            from: dir.appendingPathComponent("doc.md"),
            content: "![l](large.png)",
            includeInlinePayload: false
        )
        let largeResource = try XCTUnwrap(largeAnalysis.authorizedResources.first)
        var calls = 0
        XCTAssertThrowsError(try largeResource.readBounded(maxBytes: 256 * 1024, verifyRevision: true, shouldCancel: {
            calls += 1
            if calls == 2 {
                // Mutate the file in place (same size, same inode) between read chunks.
                if let fh = try? FileHandle(forWritingTo: largeImg) {
                    fh.seek(toFileOffset: 100 * 1024)
                    fh.write(Data(repeating: 0x22, count: 1024))
                    try? fh.close()
                }
                try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: largeImg.path)
            }
            return false
        }))
        XCTAssertGreaterThanOrEqual(calls, 2)
    }

    // MARK: - S2-18: Unterminated HTML tags scan in strictly linear time

    func testUnterminatedHTMLImgTagsAreStrictlyLinear() {
        let adversarial = String(repeating: "<img alt=\"x\" ", count: 4000)
        let start = CFAbsoluteTimeGetCurrent()
        let analysis = MarkdownImageDataCollector.analyze(
            from: URL(fileURLWithPath: "/tmp/nonexistent-r2/doc.md"),
            content: adversarial,
            includeInlinePayload: false
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertTrue(analysis.authorizedResources.isEmpty)
        XCTAssertLessThan(elapsed, 0.5, "Unterminated <img tags must not trigger quadratic rescanning")
    }

    // MARK: - S2-19 & W09: Exact JSON IPC byte budget & SVG <image href> collection

    func testInlineIPCBudgetHonorsEscapedJSONSizeAndCollectsSVGImageHref() throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("r2-ipc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = dir.appendingPathComponent("icon.png")
        try Data(repeating: 0x41, count: 64).write(to: img)
        let doc = dir.appendingPathComponent("doc.md")

        // W09: inline SVG <image href="icon.png"> is collected.
        let svgAnalysis = MarkdownImageDataCollector.analyze(
            from: doc,
            content: "<svg><image href=\"icon.png\"/></svg>",
            includeInlinePayload: false
        )
        XCTAssertEqual(svgAnalysis.authorizedResources.map(\.canonicalURL), [img.standardizedFileURL])

        // S2-19: Quote-heavy query suffixes must not exceed maxSerializedIPCBytes after real JSON serialization.
        var md = ""
        for i in 0..<80 {
            md += "<img src='icon.png?q=\(String(repeating: "\"\\", count: 15))\(i)'>\n"
        }
        let tightCap: UInt64 = 1024
        let limits = MarkdownImageDataCollector.Limits(
            maxImageCount: 32,
            maxImageBytes: 4096,
            maxTotalBytes: 4096,
            maxInlineTotalBytes: 4096,
            maxSerializedIPCBytes: tightCap
        )
        let analysis = MarkdownImageDataCollector.analyze(from: doc, content: md, limits: limits, includeInlinePayload: true)
        let encoded = try JSONSerialization.data(withJSONObject: [
            "imageAssets": analysis.inlinePayload.assets,
            "imageAliases": analysis.inlinePayload.aliases,
        ])
        XCTAssertLessThanOrEqual(UInt64(encoded.count), tightCap)
    }

    // MARK: - S2-23 & S2-32: Quick Look refresh rejects replacement symlink and unprotected->append-only transition

    func testPreviewFileReaderRejectsReplacementSymlinkWhenRequested() throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("r2-ql-sym-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let doc = dir.appendingPathComponent("note.md")
        let target = dir.appendingPathComponent("other.md")
        try "Initial".write(to: doc, atomically: true, encoding: .utf8)
        try "Secret".write(to: target, atomically: true, encoding: .utf8)

        XCTAssertFalse(PreviewFileReader.isSymbolicLink(at: doc))
        let first = try PreviewFileReader.read(doc, limit: 1024, rejectSymlink: true)
        XCTAssertEqual(first.content, "Initial")

        // Replace regular file with symlink.
        try FileManager.default.removeItem(at: doc)
        try FileManager.default.createSymbolicLink(at: doc, withDestinationURL: target)
        XCTAssertTrue(PreviewFileReader.isSymbolicLink(at: doc))

        XCTAssertThrowsError(try PreviewFileReader.revision(at: doc, rejectSymlink: true))
        XCTAssertThrowsError(try PreviewFileReader.read(doc, limit: 1024, rejectSymlink: true))
        XCTAssertThrowsError(try PreviewFileReader.readTail(doc, window: 1024, rejectSymlink: true))
    }

    // MARK: - S2-25, S2-31, S2-36: Telemetry strict 90-day cutoff, corrupt counter safety, and identity-bound disclosure

    func testTelemetryStrict90DayRetentionActivityPruningAndCounterSafety() throws {
        var state = UsageTelemetryState()
        // 2026-06-01 23:00:00 UTC -> 90 days earlier is 2026-03-03 23:00:00 UTC.
        // Bucket "2026-03-03" started at 2026-03-03 00:00:00 UTC (~90 days 23 hours old) -> MUST be pruned!
        // Bucket "2026-03-04" started at 2026-03-04 00:00:00 UTC (~89 days 23 hours old) -> MUST stay!
        let now = Date(timeIntervalSince1970: 1_780_354_800) // 2026-06-01T23:00:00Z
        XCTAssertEqual(UsageTelemetryState.day(now), "2026-06-01")
        state.buckets = [
            UsageSnapshot(bucket_id: "old", day: "2026-03-03", app_version: "1.0", os_version: "15.0", source: "app", sequence: 1, active_seconds: 10, documents_viewed: 1, acknowledged: 0),
            UsageSnapshot(bucket_id: "keep", day: "2026-03-04", app_version: "1.0", os_version: "15.0", source: "app", sequence: 1, active_seconds: 10, documents_viewed: 1, acknowledged: 0),
        ]
        state.activityEnd = [
            "quicklook": now.addingTimeInterval(-95 * 86400),
            "app": now.addingTimeInterval(-3600),
        ]
        state.pruneExpired(at: now)
        XCTAssertEqual(state.buckets.map(\.bucket_id), ["keep"])
        XCTAssertNil(state.activityEnd["quicklook"])
        XCTAssertNotNil(state.activityEnd["app"])

        // S2-31: Corrupt negative counters rejected on decode; Int.max sequence saturates without trapping.
        var bad = state
        bad.buckets[0].acknowledged = 999 // > sequence
        let badData = try JSONEncoder().encode(bad)
        XCTAssertThrowsError(try JSONDecoder().decode(UsageTelemetryState.self, from: badData))

        var maxState = UsageTelemetryState()
        maxState.buckets = [
            UsageSnapshot(bucket_id: "m", day: UsageTelemetryState.day(now), app_version: "1.0", os_version: "15.0", source: "app", sequence: Int.max, active_seconds: Int.max, documents_viewed: Int.max, acknowledged: 0)
        ]
        maxState.record(source: "app", version: "1.0", os: "15.0", at: now, seconds: 5, views: 1)
        XCTAssertEqual(maxState.buckets[0].sequence, Int.max)
        XCTAssertEqual(maxState.buckets[0].active_seconds, Int.max)
    }

    func testTelemetryMarkDisclosedBoundToInstallationID() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-disc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let t1 = UsageTelemetry(directory: dir)
        let initial = t1.readSnapshot()!
        let oldID = initial.installationID

        // Simulate disable + re-enable rotating identity.
        XCTAssertTrue(t1.setEnabled(false))
        XCTAssertTrue(t1.setEnabled(true))
        let newSnap = t1.readSnapshot()!
        XCTAssertNotEqual(newSnap.installationID, oldID)
        XCTAssertFalse(newSnap.disclosed)

        // Stale disclosure for oldID must NOT mark the new identity disclosed.
        t1.markDisclosed(for: oldID)
        let drained = expectation(description: "wait queue")
        t1.flush { _ in drained.fulfill() }
        wait(for: [drained], timeout: 2)
        let after = t1.transaction { $0.disclosed }
        XCTAssertEqual(after, false)
    }

    // MARK: - S2-26: Promotion claim respects locked opt-out right before task.resume()

    func testPromotionClaimAbortsWhenOptedOutBeforeResume() throws {
        PromotionStubProtocol.requestCount = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-promo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let t1 = UsageTelemetry(directory: dir)
        let t2 = UsageTelemetry(directory: dir)
        let id = try XCTUnwrap(t1.readSnapshot()?.installationID)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [PromotionStubProtocol.self]
        let client = PromotionClaimClient(
            configuration: cfg,
            installation: { t1.readSnapshot().flatMap { $0.enabled ? $0.installationID : nil } },
            authorizeResume: { installID, resume in
                t1.authorizeAndResume(installationID: installID, resume: resume)
            },
            clientVersion: "1.0.0"
        )
        client.beforeResumeHook = {
            // Another process opts out right before resume.
            XCTAssertTrue(t2.setEnabled(false))
        }

        let code = String(repeating: "a", count: 64)
        let req = try XCTUnwrap(PromotionClaimRequest(url: URL(string: "markdownpreview://attribution?code=\(code)")!))
        let done = expectation(description: "claim aborted")
        var receivedError: PromotionClaimError?
        client.redeem(req, installationID: id) { result in
            if case .failure(let err) = result { receivedError = err }
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(receivedError, .identityChanged)
        XCTAssertEqual(PromotionStubProtocol.requestCount, 0)
    }

    // MARK: - S2-10: Aged valid handoff survives concurrent sweep via open-unlink-under-lock

    func testAgedValidHandoffSurvivesSweepOnConsume() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-handoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        var req = IncidentFeedbackRequest(incident: incident, includeDiagnostics: true, notes: "aged")
        req.review = true
        let token = try IncidentFeedbackHandoff(request: req, createdAt: Date().addingTimeInterval(-90)).persist(in: dir)
        let file = dir.appendingPathComponent(IncidentFeedbackHandoff.prefix + token.uuidString + ".json")
        // Age file to 90s old (older than old 60s claimed sweep cutoff, well within 300s handoff TTL).
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-90)], ofItemAtPath: file.path)

        let consumed = try IncidentFeedbackHandoff.consume(token: token, in: dir)
        XCTAssertEqual(consumed.notes, "aged")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: - S2-28: IncidentNotice fallback stays mounted and offers selectable text + Save when copy fails

    func testIncidentNoticeFallbackRemainsMountedOnPasteboardFailure() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        let draft = IncidentDraft(ErrorIncident(kind: .browser, source: .app))
        IncidentNotice.copyReportWriter = { _ in false }
        defer { IncidentNotice.copyReportWriter = nil }

        IncidentNotice.fallback(in: host, draft: draft)
        let notice = host.subviews.compactMap { $0 as? IncidentNotice }.first
        XCTAssertNotNil(notice)

        func findButton(in view: NSView, title: String) -> NSButton? {
            if let btn = view as? NSButton, btn.title == title { return btn }
            for sub in view.subviews {
                if let hit = findButton(in: sub, title: title) { return hit }
            }
            return nil
        }
        func findTextView(in view: NSView) -> NSTextView? {
            if let tv = view as? NSTextView { return tv }
            for sub in view.subviews {
                if let hit = findTextView(in: sub) { return hit }
            }
            return nil
        }

        let copyBtn = findButton(in: notice!, title: ErrorFeedback.text("Copy Report"))
        XCTAssertNotNil(copyBtn)
        copyBtn?.performClick(nil)

        XCTAssertNotNil(notice?.superview, "Fallback notice must stay mounted when pasteboard write fails")
        XCTAssertNotNil(findTextView(in: notice!), "Selectable report text view must appear on copy failure")
        XCTAssertNotNil(findButton(in: notice!, title: ErrorFeedback.text("Save Report…")))
    }

    // MARK: - S2-29: Stale diagram copy failure does not present dead retry after newer copy wins

    func testDiagramExportBridgeDropsStaleCopyFailure() {
        var callbacks: [((Result<Data, Error>) -> Void)] = []
        let service = DiagramExportService()
        service.rasterizeOverride = { _, completion in
            callbacks.append(completion)
            return {}
        }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let bridge = DiagramExportBridge(service: service, pasteboard: pasteboard)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let gen = UUID().uuidString

        func waitForCallbacks(_ expected: Int) {
            let dl = Date().addingTimeInterval(3.0)
            while callbacks.count < expected && Date() < dl {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            XCTAssertEqual(callbacks.count, expected)
        }

        let reqA = DiagramExportRequest(id: "1", generation: gen, action: "copy", svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"/>")
        let reqB = DiagramExportRequest(id: "2", generation: gen, action: "copy", svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\"/>")
        bridge.handleRequest(reqA, webView: webView, generation: gen, fileURL: nil, quickLook: false, isCurrent: { true }, reload: {})
        waitForCallbacks(1)
        bridge.handleRequest(reqB, webView: webView, generation: gen, fileURL: nil, quickLook: false, isCurrent: { true }, reload: {})
        waitForCallbacks(2)

        // Newer B succeeds first, then stale A fails later.
        callbacks[1](.success(Data([0x89, 0x50, 0x4E, 0x47])))
        callbacks[0](.failure(NSError(domain: "DiagramExport", code: 2)))

        XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty, "Stale copy A failure must not attach a dead retry notice after B won")
    }
}
