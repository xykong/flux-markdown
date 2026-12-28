import XCTest
import AppKit

private final class FeedbackGitHubFixture: URLProtocol {
    static var calls: [String] = []
    static var incident = UUID()
    static var handler: ((URLRequest) -> (Int, [String: String], Any))?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "api.github.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let handler = Self.handler {
            Self.calls.append(request.url!.absoluteString)
            let (code, headers, object) = handler(request)
            let data = try! JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            if code != 304 { client?.urlProtocol(self, didLoad: data) }
            client?.urlProtocolDidFinishLoading(self); return
        }
        let path = request.url!.path
        Self.calls.append(request.url!.absoluteString)
        let body: Any
        if path.hasSuffix("/comments") {
            body = [["id": 1001, "body": "Please attach a sample", "user": ["login": "maintainer"], "created_at": "2026-11-17T07:00:00Z"],
                    ["id": 1002, "body": "My own response", "user": ["login": "reporter"], "created_at": "2026-11-17T07:01:00Z"]]
        } else {
            let issue: [String: Any] = ["number": 73, "title": "Formula failure", "body": "Incident: \(Self.incident.uuidString)", "user": ["login": "reporter"], "created_at": "2026-11-17T06:00:00Z"]
            body = path.hasSuffix("/73") ? issue : [issue]
        }
        let data = try! JSONSerialization.data(withJSONObject: body)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "fixture-v1"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
final class FeedbackFollowUpTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // B8-01: Isolate ErrorFeedback and attachment providers before any registry/window test runs.
        isolation = try TestEnvironmentIsolationGuard(label: "feedback-followup")
    }

    override func tearDownWithError() throws {
        ErrorFeedback.clearHistory()
        isolation?.tearDown()
        isolation = nil
        try super.tearDownWithError()
    }

    @MainActor func testRealControllerDiscoversIssueAndKeepsUnreadAfterSynchronizing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let incident = ErrorIncident(kind: .math, source: .quicklook)
        FeedbackGitHubFixture.incident = incident.id; FeedbackGitHubFixture.calls = []; FeedbackGitHubFixture.handler = nil
        let suite = "FeedbackFollowUpTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "feedback.followReplies")
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [FeedbackGitHubFixture.self]
        let controller = FeedbackFollowUpController(
            file: root.appendingPathComponent("state.json"),
            session: URLSession(configuration: configuration),
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )
        controller.register(incident)
        for _ in 0..<100 {
            if controller.unreadCount == 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        // Await background persistence completion BEFORE reading disk or cleaning up root (B9-44).
        await controller.waitForPersistenceForTesting()
        XCTAssertEqual(controller.state.reports.first?.issue?.number, 73)
        XCTAssertEqual(controller.unreadCount, 1)
        XCTAssertTrue(FeedbackGitHubFixture.calls.contains { $0.contains("/issues?") && $0.contains("per_page=100") })
        XCTAssertTrue(FeedbackGitHubFixture.calls.contains { $0.contains("/issues/73/comments?") })
        let restored = try FeedbackFollowUpState.load(from: root.appendingPathComponent("state.json"))
        XCTAssertEqual(restored.unread.first?.url.fragment, "issuecomment-1001")
        XCTAssertEqual(restored.unread.count, 1)
    }
    func testMaterialContextNeverSubstitutesOtherLinesAndBoundsFragment() {
        let context = FeedbackMaterialContext.captured(document: "prose\n$$\nx^2\n$$\nend", url: nil, first: 2, last: 4)
        XCTAssertEqual(context.sample, "$$\nx^2\n$$")
        XCTAssertEqual(context.provenance, "captured-render-input")
        let refs = FeedbackMaterialContext.captured(document: "Reference $\\eqref{x}$\n\n$$x=1\\tag{A}\\label{x}$$", url: nil, first: 1, last: 1)
        XCTAssertTrue(refs.sample?.contains("label{x}") == true)
        XCTAssertNil(FeedbackMaterialContext.captured(document: "short", url: nil, first: 1, last: 99).sample)
        XCTAssertNil(FeedbackMaterialContext.captured(document: String(repeating: "x", count: 6001), url: nil, first: 1, last: 1).sample)
    }
    func testMaterialRequestRequiresExplicitMaterialReviewAndPreservesTrackingIdentityWithoutDiagnostics() throws {
        let incident = ErrorIncident(kind: .math, source: .quicklook)
        var request = IncidentFeedbackRequest(incident: incident, includeDiagnostics: false, notes: "")
        request.sample = "$$x$$"
        XCTAssertNil(IncidentFeedbackRequest.decode(try JSONEncoder().encode(request)))
        request.materialReview = true
        XCTAssertEqual(IncidentFeedbackRequest.decode(try JSONEncoder().encode(request))?.sample, "$$x$$")
        let query = URLComponents(url: incident.feedbackURL(includeDiagnostics: false), resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertTrue(query?.first(where: { $0.name == "body" })?.value?.contains("Incident: \(incident.id.uuidString)") == true)
    }
}

extension FeedbackFollowUpTests {
    enum NativeCaptureOutcome: Equatable {
        case succeeded(Data)
        case timedOut
        case unavailable
        case failed(Int32)
    }

    static func validateNonBlankPNG(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let rep = NSBitmapImageRep(data: data),
              rep.pixelsWide > 0,
              rep.pixelsHigh > 0 else {
            return false
        }
        // Sample a bounded grid across the image to verify at least one visible (non-zero alpha) pixel.
        let stepX = max(1, rep.pixelsWide / 32)
        let stepY = max(1, rep.pixelsHigh / 32)
        for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
            for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
                if let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.01 {
                    return true
                }
            }
        }
        return false
    }

    static func runBoundedNativeWindowCapture(
        windowNumber: Int,
        destinationURL: URL,
        timeoutSeconds: TimeInterval
    ) -> NativeCaptureOutcome {
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(windowNumber), destinationURL.path]
        let exitSem = DispatchSemaphore(value: 0)
        capture.terminationHandler = { _ in exitSem.signal() }
        do {
            try capture.run()
        } catch {
            return .unavailable
        }
        let waitResult = exitSem.wait(timeout: .now() + max(0.1, timeoutSeconds))
        if waitResult == .timedOut {
            capture.terminate()
            if exitSem.wait(timeout: .now() + 0.5) == .timedOut {
                kill(capture.processIdentifier, SIGKILL)
                _ = exitSem.wait(timeout: .now() + 1.0)
            }
            return .timedOut
        }
        guard capture.terminationStatus == 0 else {
            return .failed(capture.terminationStatus)
        }
        guard let data = try? Data(contentsOf: destinationURL) else {
            return .unavailable
        }
        return .succeeded(data)
    }

    static func evaluateNativeWindowCapture(
        environment: [String: String],
        screenCount: Int,
        destinationURL: URL,
        timeoutSeconds: TimeInterval = 5.0,
        runner: (URL, TimeInterval) -> NativeCaptureOutcome
    ) -> (status: String, pngData: Data?) {
        // B18-21: Never invoke `/usr/sbin/screencapture` automatically during routine XCTest runs;
        // require explicit `FLUX_ENABLE_NATIVE_SCREENCAPTURE=1` opt-in plus multi-screen suitability.
        guard environment["FLUX_ENABLE_NATIVE_SCREENCAPTURE"] == "1" else {
            return ("disabled-without-opt-in", nil)
        }
        guard screenCount > 1 else {
            return ("not-captured-single-screen", nil)
        }
        switch runner(destinationURL, timeoutSeconds) {
        case .timedOut:
            return ("capture-timeout", nil)
        case .unavailable:
            return ("capture-unavailable", nil)
        case .failed(let code):
            return ("capture-failed-\(code)", nil)
        case .succeeded(let data):
            guard validateNonBlankPNG(data) else {
                return ("capture-blank-or-invalid", nil)
            }
            return ("captured", data)
        }
    }

    @MainActor func testNativeMaterialWindowLayoutAndIncidentScopedFragment() throws {
        let registry = RendererErrorRegistry()
        let generation = registry.beginDocument()
        registry.sourceContext = { ("Private heading\n$$\nx^2\n$$\nOther text", nil) }
        let record: [String: Any] = ["action":"record", "kind":"math", "generation":generation, "id":"1", "reason":"mathSyntax", "lineStart":2, "lineEnd":4]
        XCTAssertNotNil(registry.receive(record))
        let previous = ErrorFeedback.materialPresenter
        defer { ErrorFeedback.materialPresenter = previous }
        var captured: IncidentDraft?
        ErrorFeedback.materialPresenter = { captured = $0 }
        var action = record; action["action"] = "materials"; registry.handle(action)
        let draft = try XCTUnwrap(captured)
        XCTAssertEqual(draft.materialContext?.sample, "$$\nx^2\n$$")
        XCTAssertFalse(draft.report.contains("Private heading"))
        let controller = FeedbackMaterialWindow(draft)
        let window = try XCTUnwrap(controller.window)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.alphaValue = 0
        window.orderBack(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        window.display()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let widthOK = window.contentView!.fittingSize.width > 0
        let hasAmbiguous = window.contentView!.hasAmbiguousLayout
        let layoutVerified = widthOK && !hasAmbiguous
        XCTAssertTrue(widthOK)
        XCTAssertFalse(hasAmbiguous)
        let runID = UUID().uuidString
        let evidenceRoot: URL
        let keepEvidence: Bool
        if let configured = ProcessInfo.processInfo.environment["FLUX_TEST_EVIDENCE_DIR"], !configured.isEmpty {
            evidenceRoot = URL(fileURLWithPath: configured, isDirectory: true).appendingPathComponent("run-\(runID)", isDirectory: true)
            keepEvidence = true
        } else {
            evidenceRoot = FileManager.default.temporaryDirectory.appendingPathComponent("flux-feedback-evidence-\(runID)", isDirectory: true)
            keepEvidence = false
        }
        defer {
            if !keepEvidence { try? FileManager.default.removeItem(at: evidenceRoot) }
        }
        do {
            try FileManager.default.createDirectory(at: evidenceRoot, withIntermediateDirectories: true)
            let view = window.contentView!
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let viewCachePNG = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let viewCacheURL = evidenceRoot.appendingPathComponent("materials-view-cache.png")
            try viewCachePNG.write(to: viewCacheURL)
            let cacheAttachment = XCTAttachment(data: viewCachePNG, uniformTypeIdentifier: "public.png")
            cacheAttachment.name = "materials-view-cache-\(runID).png"
            cacheAttachment.lifetime = .keepAlways
            add(cacheAttachment)

            let nativeURL = evidenceRoot.appendingPathComponent("materials.png")
            let nativeOutcome = Self.evaluateNativeWindowCapture(
                environment: ProcessInfo.processInfo.environment,
                screenCount: NSScreen.screens.count,
                destinationURL: nativeURL
            ) { url, timeout in
                Self.runBoundedNativeWindowCapture(windowNumber: window.windowNumber, destinationURL: url, timeoutSeconds: timeout)
            }
            let nativeStatus = nativeOutcome.status
            if let nativeData = nativeOutcome.pngData {
                let nativeAttachment = XCTAttachment(data: nativeData, uniformTypeIdentifier: "public.png")
                nativeAttachment.name = "materials-native-\(runID).png"
                nativeAttachment.lifetime = .keepAlways
                add(nativeAttachment)
            }
            // Derive layoutVerified from the exact computed checks above so evidence never contradicts assertions (B9-60).
            let manifest: [String: Any] = [
                "runId": runID,
                "viewCacheStatus": "captured",
                "nativePixelCaptureStatus": nativeStatus,
                "layoutVerified": layoutVerified,
            ]
            let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            try manifestData.write(to: evidenceRoot.appendingPathComponent("capture-status.json"))
        }
        window.close()
        _ = registry.beginDocument()
        XCTAssertNil(registry.sourceContext)
        XCTAssertNil(registry.receive(action))
    }

    func testB18_21_NativeScreencaptureRequiresExplicitOptInAndValidatesOutput() throws {
        let dummyURL = FileManager.default.temporaryDirectory.appendingPathComponent("b18-21-unused.png")

        // 1. Default multi-display run (no FLUX_ENABLE_NATIVE_SCREENCAPTURE=1) invokes capture ZERO times!
        var invocations = 0
        let defaultResult = Self.evaluateNativeWindowCapture(
            environment: [:],
            screenCount: 2,
            destinationURL: dummyURL
        ) { _, _ in
            invocations += 1
            return .unavailable
        }
        XCTAssertEqual(invocations, 0, "Routine two-screen XCTest must never invoke native screencapture without opt-in")
        XCTAssertEqual(defaultResult.status, "disabled-without-opt-in")
        XCTAssertNil(defaultResult.pngData)

        // 2. Opted-in single-screen records not-captured-single-screen with zero invocations.
        let singleScreen = Self.evaluateNativeWindowCapture(
            environment: ["FLUX_ENABLE_NATIVE_SCREENCAPTURE": "1"],
            screenCount: 1,
            destinationURL: dummyURL
        ) { _, _ in
            invocations += 1
            return .unavailable
        }
        XCTAssertEqual(invocations, 0)
        XCTAssertEqual(singleScreen.status, "not-captured-single-screen")

        // 3. Opted-in two-screen timeout and unavailable outcomes are distinguished.
        let timedOut = Self.evaluateNativeWindowCapture(
            environment: ["FLUX_ENABLE_NATIVE_SCREENCAPTURE": "1"],
            screenCount: 2,
            destinationURL: dummyURL
        ) { _, _ in .timedOut }
        XCTAssertEqual(timedOut.status, "capture-timeout")
        XCTAssertNil(timedOut.pngData)

        let unavail = Self.evaluateNativeWindowCapture(
            environment: ["FLUX_ENABLE_NATIVE_SCREENCAPTURE": "1"],
            screenCount: 2,
            destinationURL: dummyURL
        ) { _, _ in .unavailable }
        XCTAssertEqual(unavail.status, "capture-unavailable")

        // 4. Empty or fully transparent PNG is rejected as capture-blank-or-invalid (never "captured").
        let emptyResult = Self.evaluateNativeWindowCapture(
            environment: ["FLUX_ENABLE_NATIVE_SCREENCAPTURE": "1"],
            screenCount: 2,
            destinationURL: dummyURL
        ) { _, _ in .succeeded(Data()) }
        XCTAssertEqual(emptyResult.status, "capture-blank-or-invalid")
        XCTAssertNil(emptyResult.pngData)

        let clearRep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: clearRep)
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: 4, height: 4).fill()
        NSGraphicsContext.restoreGraphicsState()
        let clearPNG = try XCTUnwrap(clearRep.representation(using: .png, properties: [:]))
        let blankResult = Self.evaluateNativeWindowCapture(
            environment: ["FLUX_ENABLE_NATIVE_SCREENCAPTURE": "1"],
            screenCount: 2,
            destinationURL: dummyURL
        ) { _, _ in .succeeded(clearPNG) }
        XCTAssertEqual(blankResult.status, "capture-blank-or-invalid")
        XCTAssertNil(blankResult.pngData)

        // 5. Non-blank opaque PNG succeeds as "captured".
        let opaqueRep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: opaqueRep)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 4, height: 4).fill()
        NSGraphicsContext.restoreGraphicsState()
        let opaquePNG = try XCTUnwrap(opaqueRep.representation(using: .png, properties: [:]))
        let okResult = Self.evaluateNativeWindowCapture(
            environment: ["FLUX_ENABLE_NATIVE_SCREENCAPTURE": "1"],
            screenCount: 2,
            destinationURL: dummyURL
        ) { _, _ in .succeeded(opaquePNG) }
        XCTAssertEqual(okResult.status, "captured")
        XCTAssertEqual(okResult.pngData, opaquePNG)
    }
    @MainActor func testControllerClickAcknowledgesOnlyThatCommentAndFailedOpenPreservesBadge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state.json"), id = UUID(), date = Date()
        var state = FeedbackFollowUpState(); state.register(incident: id, date: date)
        try state.associate(incident: id, candidates: [FeedbackIssue(number: 73, title: "Test", body: "Incident: \(id.uuidString)", author: "reporter", createdAt: date)])
        state.merge(number: 73, replies: [FeedbackReply(id: 1, author: "maintainer", body: "First", createdAt: date), FeedbackReply(id: 2, author: "other", body: "Second", createdAt: date)])
        try state.save(to: file)
        let suite = "FeedbackFollowUpTests.click.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        var accepted = false, opened: URL?
        let controller = FeedbackFollowUpController(
            file: file,
            openURL: { opened = $0; return accepted },
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )
        let clicked = try XCTUnwrap(controller.state.unread.first)
        controller.open(clicked); XCTAssertEqual(controller.unreadCount, 2)
        accepted = true; controller.open(clicked)
        await controller.waitForPersistenceForTesting()
        XCTAssertEqual(opened?.fragment, "issuecomment-1")
        XCTAssertEqual(controller.state.unread.map(\.reply.id), [2])
        XCTAssertEqual(try FeedbackFollowUpState.load(from: file).unread.map(\.reply.id), [2])
    }
}

extension FeedbackFollowUpTests {
    @MainActor func testPaginationETagRateLimitAndOfflinePreserveUnread() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); FeedbackGitHubFixture.handler = nil }
        let file = root.appendingPathComponent("state.json"), id = UUID(), date = Date(timeIntervalSince1970: 1_000)
        var state = FeedbackFollowUpState(); state.register(incident: id, date: date)
        try state.associate(incident: id, candidates: [FeedbackIssue(number: 73, title: "Test", body: "Incident: \(id.uuidString)", author: "reporter", createdAt: date)])
        try state.save(to: file)
        let suite = "FeedbackFollowUpTests.etag.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "feedback.followReplies")
        let counterLock = NSLock()
        var now = Date(), mode = 0, requests = 0, conditionalRequests = 0
        var received429 = 0, received503 = 0
        FeedbackGitHubFixture.handler = { request in
            counterLock.lock()
            requests += 1
            let currentMode = mode
            counterLock.unlock()
            if currentMode == 2 {
                counterLock.lock(); received429 += 1; counterLock.unlock()
                return (429, ["Retry-After":"1200"], ["message":"rate limited"])
            }
            if currentMode == 3 {
                counterLock.lock(); received503 += 1; counterLock.unlock()
                return (503, [:], ["message":"offline"])
            }
            if request.value(forHTTPHeaderField: "If-None-Match") == "fixture-page" {
                counterLock.lock(); conditionalRequests += 1; counterLock.unlock()
                return (304, [:], [])
            }
            let page = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "page" }!.value!
            let rows: [[String: Any]] = page == "1" ? (1...100).map { ["id":$0, "body":"Reply", "user":["login":"other"], "created_at":"2026-11-17T07:00:00Z"] } : [["id":101, "body":"Last page", "user":["login":"maintainer"], "created_at":"2026-11-17T07:00:00Z"]]
            return (200, ["ETag":"fixture-page"], rows)
        }
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FeedbackGitHubFixture.self]
        let controller = FeedbackFollowUpController(
            file: file,
            session: URLSession(configuration: config),
            now: { now },
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )
        func waitFor(_ predicate: @escaping () -> Bool, timeout: TimeInterval = 5.0) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !predicate() && Date() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return predicate()
        }
        func currentCounts() -> (req: Int, cond: Int, r429: Int, r503: Int) {
            counterLock.lock(); defer { counterLock.unlock() }
            return (requests, conditionalRequests, received429, received503)
        }

        // 1. Initial paginated fetch (2 pages -> 101 unread replies)
        controller.refresh(force: true)
        let gotAll = await waitFor { controller.unreadCount == 101 && !controller.isRefreshingForTesting }
        XCTAssertTrue(gotAll, "all pages merged")
        await controller.waitForPersistenceForTesting()

        // 2. First incremental path establishes ETag; next recheck sends conditional If-None-Match -> 304
        now.addTimeInterval(301)
        counterLock.lock(); mode = 1; counterLock.unlock()
        let beforeInc = currentCounts().req
        controller.refresh(force: true)
        let incDone = await waitFor { currentCounts().req > beforeInc && !controller.isRefreshingForTesting }
        XCTAssertTrue(incDone)
        now.addTimeInterval(301)
        controller.refresh(force: true)
        let condDone = await waitFor { currentCounts().cond > 0 && !controller.isRefreshingForTesting }
        XCTAssertTrue(condDone, "Expected conditional If-None-Match request")
        XCTAssertEqual(controller.unreadCount, 101, "304 and duplicate pages never acknowledge")

        // 3. Rate limit (HTTP 429 + Retry-After: 1200) -> explicitly verify 429 was received,
        // then verify Check Now inside Retry-After window sends ZERO requests (B9-70)!
        now.addTimeInterval(301)
        counterLock.lock(); mode = 2; counterLock.unlock()
        controller.refresh(force: true)
        let hit429 = await waitFor { currentCounts().r429 == 1 && !controller.isRefreshingForTesting }
        XCTAssertTrue(hit429, "Rate-limit refresh must actually receive HTTP 429")
        let afterLimit = currentCounts().req
        now.addTimeInterval(301)
        controller.refresh(force: true)
        let settledCooldown = await waitFor { !controller.isRefreshingForTesting }
        XCTAssertTrue(settledCooldown)
        XCTAssertEqual(currentCounts().req, afterLimit, "Retry-After not bypassed by Check Now")
        XCTAssertEqual(controller.unreadCount, 101)

        // 4. After Retry-After expires -> offline HTTP 503 MUST actually be received while preserving 101 unread!
        now.addTimeInterval(1201)
        counterLock.lock(); mode = 3; counterLock.unlock()
        controller.refresh(force: true)
        let hit503 = await waitFor { currentCounts().r503 == 1 && !controller.isRefreshingForTesting }
        XCTAssertTrue(hit503, "Post-cooldown refresh must actually receive HTTP 503")
        await controller.waitForPersistenceForTesting()
        XCTAssertEqual(controller.unreadCount, 101)
        XCTAssertEqual(try FeedbackFollowUpState.load(from: file).unread.count, 101)
    }
    func testInvalidLineBoundsAreRejectedBeforeNativeSourceExtraction() {
        let registry = RendererErrorRegistry(); let generation = registry.beginDocument()
        registry.sourceContext = { ("secret", nil) }
        XCTAssertNil(registry.receive(["action":"record", "kind":"math", "generation":generation, "id":"1", "lineStart":-1, "lineEnd":Int.max]))
    }
}


extension FeedbackFollowUpTests {
    @MainActor func testPublicGitHubIssueReadbackWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["FLUX_FEEDBACK_LIVE_READ"] == "1" else { throw XCTSkip("Explicit read-only live verification") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state.json"), id = UUID()
        var state = FeedbackFollowUpState(); state.register(incident: id, date: Date()); try state.save(to: file)
        let suite = "FeedbackFollowUpTests.live.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let controller = FeedbackFollowUpController(file: file, defaults: defaults, attachmentJobsProvider: { [] })
        controller.link("https://github.com/xykong/flux-markdown/issues/73", incident: id)
        for _ in 0..<200 {
            if controller.state.reports.first?.issue != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        // Await persistence before reading disk or cleaning up root (B9-44).
        await controller.waitForPersistenceForTesting()
        XCTAssertEqual(controller.state.reports.first?.issue?.number, 73)
        XCTAssertEqual(controller.state.reports.first?.issue?.author, "syutheoria")
        XCTAssertEqual(try FeedbackFollowUpState.load(from: file).reports.first?.issue?.number, 73)
    }
}

extension FeedbackFollowUpTests {
    @MainActor func testFeedbackDialogHasNoMenuAndOnlyShowsFailureRecoveryAfterFailure() async throws {
        // Without a captured document, default submission does not falsely require an unavailable attachment (S5-26/H5-16).
        let noDocDraft = IncidentDraft(ErrorIncident(kind: .update, source: .app))
        let noDocController = IncidentReportWindow(draft: noDocDraft)
        defer { noDocController.window?.close() }
        func visibleButtons(_ view: NSView) -> [NSButton] {
            if view.isHidden { return [] }
            return (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(visibleButtons)
        }
        let noDocTitles = visibleButtons(try XCTUnwrap(noDocController.window?.contentView)).map(\.title)
        XCTAssertTrue(noDocTitles.contains(ErrorFeedback.text("Continue Without Attachment…")))

        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.materialContext = .captured(document: "# Sample\n$x$", url: nil, first: 2, last: 2)
        let controller = IncidentReportWindow(draft: draft)
        controller.updateStatus(failed: false)
        let window = try XCTUnwrap(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let titles = visibleButtons(window.contentView!).map(\.title)
        XCTAssertTrue(titles.contains(ErrorFeedback.text("Upload Attachment and Continue…")))
        XCTAssertTrue(titles.contains(ErrorFeedback.text("Cancel")))
        XCTAssertFalse(titles.contains(ErrorFeedback.text("Copy Report")))
        XCTAssertFalse(titles.contains(ErrorFeedback.text("My Feedback")))
        XCTAssertFalse(titles.contains(ErrorFeedback.text("Include diagnostics")))
        if ProcessInfo.processInfo.environment["FLUX_DIALOG_VISUAL_HOLD"] == "1", let screen = NSScreen.screens.dropFirst().first {
            window.setFrameOrigin(NSPoint(x:screen.visibleFrame.midX-window.frame.width/2,y:screen.visibleFrame.midY-window.frame.height/2))
            window.orderFront(nil)
            print("Feedback native visual fixture PID \(ProcessInfo.processInfo.processIdentifier)")
            try await Task.sleep(nanoseconds: 30_000_000_000)
        }
        controller.updateStatus(failed: true)
        XCTAssertTrue(visibleButtons(window.contentView!).map(\.title).contains(ErrorFeedback.text("Copy Report")))
        window.close()
    }
}

extension FeedbackFollowUpTests {
    @MainActor func testFeedbackDraftPrefillsSummaryAndIncludesCurrentDocumentByDefault() throws {
        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app, environment: ["appVersion":"1.51.834"]))
        draft.materialContext = .captured(document: "# Public sample\n$x$", url: nil, first: 2, last: 2)
        draft.prepareDefaultContent()
        XCTAssertFalse(draft.notes.isEmpty)
        XCTAssertTrue(draft.notes.contains("math"))
        XCTAssertTrue(draft.notes.contains("1.51.834"))
        XCTAssertTrue(draft.includeDocument)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = try draft.prepareDocumentAttachment(in: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: zip.path))
        let unzipRes = try runBoundedSubprocess(executable: "/usr/bin/unzip", arguments: ["-p", zip.path, "document.md"], timeout: 15.0)
        XCTAssertFalse(unzipRes.unresolvedOwnership, "unzip -p left unresolved process group")
        XCTAssertFalse(unzipRes.timedOut, "unzip -p timed out")
        XCTAssertFalse(unzipRes.killedSurvivingDescendants, "unzip -p left surviving descendants")
        XCTAssertEqual(unzipRes.terminationStatus, 0, "unzip -p failed: \(unzipRes.stderrString)")
        XCTAssertEqual(unzipRes.stdoutString, "# Public sample\n$x$")
        draft.notes="My edited report"; draft.prepareDefaultContent()
        XCTAssertEqual(draft.notes,"My edited report")
        draft.includeDocument=false
        XCTAssertFalse(draft.includeDocument)
        XCTAssertFalse(draft.report.contains("# Public sample"))
    }
    func testDefaultDocumentTransferHasBoundedOneTimeLocalHandoff() throws {
        let incident=ErrorIncident(kind:.math,source:.quicklook)
        var request=IncidentFeedbackRequest(incident:incident,includeDiagnostics:true,notes:"");request.review=true
        let transfer=IncidentDocumentTransfer(request:request,document:"# Safe sample",sample:"$x$",displayName:"sample.md")
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let token=try transfer.persist(in:root)
        let received=try IncidentDocumentTransfer.consume(token:token,in:root)
        XCTAssertEqual(received.document,"# Safe sample")
        XCTAssertEqual(received.request.incident.id,incident.id)
        XCTAssertThrowsError(try IncidentDocumentTransfer.consume(token:token,in:root))
        XCTAssertNil(IncidentDocumentTransfer.decode(Data(repeating:65,count:32*1024*1024+1)))
    }
}

extension FeedbackFollowUpTests {
    @MainActor func testDialogActuallyShowsAutofilledTextAndCheckedReadyDocument() async throws {
        let isolatedRoot = FileManager.default.temporaryDirectory.appendingPathComponent("fu-dialog-\(UUID().uuidString)", isDirectory: true)
        let savedJobs = FeedbackAttachmentJob.directoryOverride
        let savedStaging = IncidentDraft.attachmentDirectoryOverride
        FeedbackAttachmentJob.directoryOverride = isolatedRoot.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = isolatedRoot.appendingPathComponent("staging", isDirectory: true)
        defer {
            FeedbackAttachmentJob.directoryOverride = savedJobs
            IncidentDraft.attachmentDirectoryOverride = savedStaging
            try? FileManager.default.removeItem(at: isolatedRoot)
        }
        let draft=IncidentDraft(ErrorIncident(kind:.math,source:.app,environment:["appVersion":"1.51.834"]))
        draft.materialContext = .captured(document:"# Public fixture\n$x$",url:nil,first:2,last:2)
        let controller=IncidentReportWindow(draft:draft)
        XCTAssertFalse((controller.window as? NSPanel)?.hidesOnDeactivate ?? true)
        controller.updateStatus(failed:false)
        let window=try XCTUnwrap(controller.window)
        func descendants(_ view:NSView)->[NSView] { [view]+view.subviews.flatMap(descendants) }
        let views=descendants(window.contentView!)
        XCTAssertTrue(views.compactMap{$0 as? NSTextView}.contains{$0.isEditable && $0.string.contains("math") && $0.string.contains("1.51.834")})
        let checkbox=try XCTUnwrap(views.compactMap{$0 as? NSButton}.first{$0.title==ErrorFeedback.text("Include current document")})
        XCTAssertEqual(checkbox.state,.on)
        for _ in 0..<100 { if draft.attachmentURL != nil { break }; try await Task.sleep(nanoseconds:20_000_000) }
        let zip=try XCTUnwrap(draft.attachmentURL)
        XCTAssertTrue(zip.path.hasPrefix(isolatedRoot.path), "Prepared ZIP must stay inside isolated test staging directory (P2-16)")
        XCTAssertTrue(FileManager.default.fileExists(atPath:zip.path))
        XCTAssertTrue(views.compactMap{$0 as? NSTextField}.contains{$0.stringValue.contains(ErrorFeedback.text("ZIP ready locally; not uploaded."))})
        checkbox.state = .off
        _ = checkbox.target?.perform(checkbox.action,with:checkbox)
        XCTAssertFalse(draft.includeDocument)
        XCTAssertTrue(views.compactMap{$0 as? NSTextField}.contains{$0.stringValue==ErrorFeedback.text("Document excluded.")})
        draft.notes=""; draft.prepareDefaultContent(); XCTAssertEqual(draft.notes,"")
        window.close()
    }
    func testDocumentTransferRejectsNonReviewAndSymlinks() throws {
        let incident=ErrorIncident(kind:.math,source:.quicklook)
        var request=IncidentFeedbackRequest(incident:incident,includeDiagnostics:true,notes:"")
        let unsafe=IncidentDocumentTransfer(request:request,document:"safe",sample:nil,displayName:"document.md")
        XCTAssertNil(IncidentDocumentTransfer.decode(try JSONEncoder().encode(unsafe)))
        request.review=true
        let transfer=IncidentDocumentTransfer(request:request,document:"safe",sample:nil,displayName:"document.md")
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let token=try transfer.persist(in:root)
        let file=root.appendingPathComponent(token.uuidString+".json"),target=root.appendingPathComponent("target.json")
        try FileManager.default.moveItem(at:file,to:target)
        try FileManager.default.createSymbolicLink(at:file,withDestinationURL:target)
        XCTAssertThrowsError(try IncidentDocumentTransfer.consume(token:token,in:root))
        XCTAssertTrue(FileManager.default.fileExists(atPath:target.path))
    }
}

extension FeedbackFollowUpTests {
    func testPrepareInstalledFeedbackSmokeFixtureWhenExplicitlyEnabled() throws {
        guard ProcessInfo.processInfo.environment["FLUX_INSTALLED_FEEDBACK_FIXTURE"] == "1" else { throw XCTSkip("Explicit local installed-app smoke fixture") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flux-smoke-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var incident = ErrorIncident(kind: .math, source: .app, environment: ["appVersion": "1.51.834"])
        incident.reason = .mathSyntax
        var request = IncidentFeedbackRequest(incident: incident, includeDiagnostics: true, notes: "")
        request.review = true
        let transfer = IncidentDocumentTransfer(request: request, document: "# 自动反馈验收\n\n这是公开的本地测试材料。\n\n$\\unknownCommand{x}$", sample: nil, displayName: "自动反馈验收.md")
        request.transferToken = try transfer.persist(in: dir)

        // Negative control: legacy payload= URL must NOT redeem transferToken.
        let legacyURL = try XCTUnwrap(request.hostURL)
        XCTAssertFalse(legacyURL.absoluteString.contains("unknownCommand"))
        var legacyDraft: IncidentDraft?
        XCTAssertTrue(ErrorFeedback.receive(legacyURL, handoffDirectory: dir) { draft, _ in legacyDraft = draft })
        XCTAssertNil(legacyDraft?.materialContext)

        // Positive control: single-use handoff= URL delivers document to explicit review once (async off-main; Q9-16).
        let handoffToken = try IncidentFeedbackHandoff(request: request, createdAt: Date()).persist(in: dir)
        let handoffURL = IncidentFeedbackHandoff.hostURL(for: handoffToken)
        var receivedDraft: IncidentDraft?
        var receivedReview = false
        let handoffDelivered = expectation(description: "handoff delivered on main")
        XCTAssertTrue(ErrorFeedback.receive(handoffURL, handoffDirectory: dir) { draft, review in
            receivedDraft = draft
            receivedReview = review
            handoffDelivered.fulfill()
        })
        wait(for: [handoffDelivered], timeout: 5.0)
        XCTAssertTrue(receivedReview)
        XCTAssertTrue(receivedDraft?.materialContext?.document?.contains("自动反馈验收") == true)
    }
}
