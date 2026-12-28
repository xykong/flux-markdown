import Foundation
import WebKit
import XCTest

private final class R48SchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var receivedData = Data()
    var error: Error?
    var finished: (() -> Void)?

    init(_ url: URL) {
        self.request = URLRequest(url: url)
    }

    func didReceive(_ response: URLResponse) {}
    func didReceive(_ data: Data) { receivedData.append(data) }
    func didFinish() { finished?() }
    func didFailWithError(_ error: Error) {
        self.error = error
        finished?()
    }
}

private final class R48AttachmentURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
        let (code, body) = fn?(request) ?? (200, Data())
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.invalid")!,
            statusCode: code,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round48SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r48-shared")
        R48AttachmentURLProtocol.lock.lock()
        R48AttachmentURLProtocol.handler = nil
        R48AttachmentURLProtocol.lock.unlock()
    }

    override func tearDownWithError() throws {
        R48AttachmentURLProtocol.lock.lock()
        R48AttachmentURLProtocol.handler = nil
        R48AttachmentURLProtocol.lock.unlock()
        isolation?.tearDown()
        isolation = nil
        try super.tearDownWithError()
    }

    private func makeClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R48AttachmentURLProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    // MARK: - F-01 (P1): Cancelled DestinationPublicationQueue ticket during slow key lookup never executes

    func testF01_CancelledTicketDuringSlowCanonicalKeyLookupNeverExecutesOrLeaksDrain() throws {
        let queue = DestinationPublicationQueue()
        let dest = isolation.rootDirectory.appendingPathComponent("r48-f01-target.pdf")

        let resolverEntered = DispatchSemaphore(value: 0)
        let releaseResolver = DispatchSemaphore(value: 0)
        let resolverLock = NSLock()
        var blockNextLookup = true
        queue.canonicalPathResolverForTesting = { url in
            resolverLock.lock()
            let shouldBlock = blockNextLookup
            blockNextLookup = false
            resolverLock.unlock()
            if shouldBlock {
                resolverEntered.signal()
                _ = releaseResolver.wait(timeout: .now() + 5.0)
            }
            return url.standardizedFileURL.path
        }

        queue.expectationCaptureTimeoutForTesting = 5.0
        let ticket = queue.reserveTicket(expectation: .mustNotExist)
        let execLock = NSLock()
        var cancelledTicketExecuted = false

        queue.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: dest) { _, _, _, done in
            execLock.lock()
            cancelledTicketExecuted = true
            execLock.unlock()
            try? Data("stale-write".utf8).write(to: dest)
            done(.succeeded, PrivateFileWriter.lstatRevision(at: dest))
        }

        // Wait until `ticketExpectation` has already been read and resolveQueue is blocked inside `keyBox.awaitResult`.
        XCTAssertEqual(resolverEntered.wait(timeout: .now() + 2.0), .success)

        // Cancel the ticket while canonical key lookup is still in flight.
        queue.cancelTicket(ticket, outcome: .cancelled)

        let drainedAfterCancel = expectation(description: "queue drained immediately on cancel")
        var summaryAfterCancel: DestinationPublicationQueue.FlushSummary?
        queue.flushPendingWritesWithSummaryAsync(timeout: 2.0) { summary in
            summaryAfterCancel = summary
            drainedAfterCancel.fulfill()
        }
        wait(for: [drainedAfterCancel], timeout: 3.0)
        XCTAssertEqual(summaryAfterCancel?.drained, true)
        XCTAssertEqual(summaryAfterCancel?.failedCount, 0)

        // Now release the slow key lookup and verify the cancelled ticket does NOT enter destQueue or write!
        releaseResolver.signal()
        Thread.sleep(forTimeInterval: 0.15)

        execLock.lock()
        let didExecute = cancelledTicketExecuted
        execLock.unlock()
        XCTAssertFalse(didExecute, "Cancelled ticket must never dispatch execute after key lookup resumes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path), "Cancelled ticket must never create destination file")

        // A subsequent valid ticket targeting the exact same path must still succeed cleanly.
        let validTicket = queue.reserveTicket(expectation: .mustNotExist)
        let validDone = expectation(description: "valid follow-up write completed")
        var validWasSuperseded = true
        queue.enqueueConfirmedWriteWithExpectation(ticket: validTicket, to: dest) { isSuperseded, _, _, done in
            validWasSuperseded = isSuperseded()
            try? Data("valid-write".utf8).write(to: dest)
            done(.succeeded, PrivateFileWriter.lstatRevision(at: dest))
            validDone.fulfill()
        }
        wait(for: [validDone], timeout: 3.0)
        XCTAssertFalse(validWasSuperseded)
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "valid-write")
    }

    // MARK: - F-02 (P1): Queued attachment revocation and corrupt-discard respect Task cancellation immediately

    func testF02_QueuedAttachmentRevocationCancelsImmediatelyWithoutDeletingRemoteOrLocalRecord() async throws {
        let zipURL = isolation.rootDirectory.appendingPathComponent("r48-f02.zip")
        let zipBytes = Data("PK\u{03}\u{04}r48-f02-payload".utf8)
        try zipBytes.write(to: zipURL)
        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed, scope: UUID(), environment: [:], settings: [:])
        let incidentID = incident.id
        let draft = IncidentDraft(incident)

        let staged = try FeedbackAttachmentJob.prepare(draft, zip: zipURL)
        let receipt = FeedbackAttachmentReceipt(
            id: String(repeating: "a", count: 64),
            url: nil,
            size: zipBytes.count,
            sha256: FeedbackAttachmentClient.digest(zipBytes),
            delete_token: String(repeating: "b", count: 64),
            expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
            visibility: "private"
        )
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: incidentID, expectedKey: staged.key) { current in
            current.receipt = receipt
            current.uploadState = .uploaded
            return true
        }

        let deleteCallLock = NSLock()
        var deleteCallCount = 0
        let associateStartedSem = DispatchSemaphore(value: 0)
        let releaseBlockerSem = DispatchSemaphore(value: 0)

        R48AttachmentURLProtocol.lock.lock()
        R48AttachmentURLProtocol.handler = { req in
            let method = req.httpMethod ?? "GET"
            if method == "DELETE" {
                deleteCallLock.lock()
                deleteCallCount += 1
                deleteCallLock.unlock()
                return (204, Data())
            }
            if method == "POST" {
                associateStartedSem.signal()
                _ = releaseBlockerSem.wait(timeout: .now() + 5.0)
                return (204, Data())
            }
            return (200, Data("{}".utf8))
        }
        R48AttachmentURLProtocol.lock.unlock()

        let client = makeClient()
        let coordinator = FeedbackAttachmentCoordinator.shared

        // Hold the per-incident actor slot busy with an in-flight `associate` call.
        let blockerTask = Task {
            await coordinator.associate(incident: incidentID, issue: 48, client: client)
        }
        XCTAssertEqual(associateStartedSem.wait(timeout: .now() + 3.0), .success)

        // Register waiter-queued probe so we know deterministically when `revoke` is queued.
        let queuedSem = DispatchSemaphore(value: 0)
        await coordinator.setOnAcquireWaiterQueuedForTesting { queuedID in
            if queuedID == incidentID {
                queuedSem.signal()
            }
        }
        defer {
            Task { await coordinator.setOnAcquireWaiterQueuedForTesting(nil) }
        }

        let revokeTask = Task<FeedbackAttachmentRevokeOutcome, Error> {
            try await coordinator.revoke(incident: incidentID, expectedKey: staged.key, client: client)
        }
        XCTAssertEqual(queuedSem.wait(timeout: .now() + 3.0), .success, "revoke must enter per-incident queue while blocker holds slot")

        // Cancel the queued revoke task BEFORE releasing the blocker — it must exit immediately with CancellationError!
        revokeTask.cancel()
        do {
            let outcome = try await revokeTask.value
            XCTFail("Expected CancellationError for cancelled queued revoke, got \(outcome)")
        } catch is CancellationError {
            // Expected!
        }

        // Now release the blocker and confirm the server DELETE never fired and local record remains `.uploaded`.
        releaseBlockerSem.signal()
        await blockerTask.value

        deleteCallLock.lock()
        let observedDeletes = deleteCallCount
        deleteCallLock.unlock()
        XCTAssertEqual(observedDeletes, 0, "Cancelled queued revocation must never call client.deleteDetailed")
        let stillPresent = try FeedbackAttachmentJob.loadMetadataIfPresent(incidentID)
        XCTAssertEqual(stillPresent?.effectiveUploadState, .uploaded)
        XCTAssertEqual(stillPresent?.receipt?.id, receipt.id)

        // Also verify pre-cancelled `discardCorruptLocalJob` never removes a corrupt local folder.
        let corruptID = UUID()
        let corruptFolder = FeedbackAttachmentJob.root.appendingPathComponent(corruptID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: corruptFolder, withIntermediateDirectories: true)
        try Data("not-valid-json".utf8).write(to: corruptFolder.appendingPathComponent("job.json"))

        let gateSem = DispatchSemaphore(value: 0)
        let cancelledDiscardTask = Task<FeedbackAttachmentRevokeOutcome, Error> {
            _ = gateSem.wait(timeout: .now() + 2.0)
            return try await coordinator.discardCorruptLocalJob(incident: corruptID)
        }
        cancelledDiscardTask.cancel()
        gateSem.signal()
        do {
            let outcome = try await cancelledDiscardTask.value
            XCTFail("Expected CancellationError for cancelled discardCorruptLocalJob, got \(outcome)")
        } catch is CancellationError {
            // Expected!
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptFolder.path), "Cancelled discardCorruptLocalJob must not remove local folder")
    }

    // MARK: - F-03 (P2): Concurrent growing local images cannot bypass aggregate LocalSchemeHandler budget

    func testF03_ConcurrentGrowingImagesCannotExceedReservedAggregateMemoryBudget() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("r48-f03-images", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let initialSize = 100
        let grownSize = 1500
        let totalBudget = 1024
        var imageURLs: [URL] = []
        var mdLines: [String] = []
        for idx in 0..<5 {
            let img = dir.appendingPathComponent("img\(idx).png")
            try Data(repeating: UInt8(idx + 1), count: initialSize).write(to: img)
            imageURLs.append(img)
            mdLines.append("![i\(idx)](img\(idx).png)")
        }
        let healthyImg = dir.appendingPathComponent("healthy.png")
        let healthyPayload = Data(repeating: 0x42, count: initialSize)
        try healthyPayload.write(to: healthyImg)
        mdLines.append("![healthy](healthy.png)")

        let docURL = dir.appendingPathComponent("doc.md")
        let analysis = MarkdownImageDataCollector.analyze(
            from: docURL,
            content: mdLines.joined(separator: "\n"),
            limits: .init(maxImageCount: 8, maxImageBytes: 2048, maxTotalBytes: UInt64(totalBudget)),
            includeInlinePayload: false
        )
        XCTAssertEqual(analysis.authorizedResources.count, 6)

        // Grow all 5 images IN PLACE (same inode!) to `grownSize` (5 * 1500 = 7500 >> 1024 totalBudget).
        for (idx, img) in imageURLs.enumerated() {
            let fh = try FileHandle(forWritingTo: img)
            defer { try? fh.close() }
            try fh.truncate(atOffset: 0)
            fh.write(Data(repeating: UInt8(0xA0 + idx), count: grownSize))
        }

        let handler = LocalSchemeHandler()
        handler.limits = .init(maxImageCount: 8, maxImageBytes: 2048, maxTotalBytes: UInt64(totalBudget))
        handler.setAuthorizedResources(analysis.authorizedResources, baseDirectory: analysis.canonicalBaseDirectory)

        let capLock = NSLock()
        var observedMaxBytesByName: [String: Int] = [:]
        handler.readResourceOverride = { resource, maxBytes, isCancelled in
            capLock.lock()
            observedMaxBytesByName[resource.canonicalURL.lastPathComponent] = maxBytes
            capLock.unlock()
            return try resource.readBounded(maxBytes: maxBytes, verifyRevision: true, shouldCancel: isCancelled)
        }

        let webView = WKWebView()
        var tasks: [R48SchemeTask] = []
        var doneExps: [XCTestExpectation] = []
        for (idx, img) in imageURLs.enumerated() {
            let t = R48SchemeTask(URL(string: "local-md://\(img.path)")!)
            let exp = expectation(description: "grown img\(idx) rejected")
            t.finished = { exp.fulfill() }
            tasks.append(t)
            doneExps.append(exp)
        }
        let healthyTask = R48SchemeTask(URL(string: "local-md://\(healthyImg.path)")!)
        let healthyExp = expectation(description: "healthy img delivered")
        healthyTask.finished = { healthyExp.fulfill() }
        doneExps.append(healthyExp)

        for t in tasks {
            handler.webView(webView, start: t)
        }
        handler.webView(webView, start: healthyTask)
        wait(for: doneExps, timeout: 5.0)

        capLock.lock()
        let caps = observedMaxBytesByName
        capLock.unlock()

        XCTAssertEqual(caps.count, 6)
        let sumOfAllReadCaps = caps.values.reduce(0, +)
        XCTAssertLessThanOrEqual(
            sumOfAllReadCaps,
            totalBudget,
            "Aggregate maxBytes across all concurrent reads (\(sumOfAllReadCaps)) must never exceed totalBudget (\(totalBudget))"
        )
        for idx in 0..<5 {
            let cap = try XCTUnwrap(caps["img\(idx).png"])
            XCTAssertLessThanOrEqual(cap, initialSize, "Per-worker read cap for img\(idx) must stay within its locked reservation")
            let nsErr = tasks[idx].error as NSError?
            XCTAssertEqual(nsErr?.domain, NSCocoaErrorDomain)
            XCTAssertEqual(nsErr?.code, CocoaError.fileReadCorruptFile.rawValue, "Post-authorization growth must still report fileReadCorruptFile")
        }
        XCTAssertNil(healthyTask.error)
        XCTAssertEqual(healthyTask.receivedData, healthyPayload)
    }
}
