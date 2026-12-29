import AppKit
import UserNotifications
import XCTest

private final class SerializedAttachmentProtocol: URLProtocol {
    static let lock = NSLock()
    static var events: [String] = []
    static var storedReceipt: FeedbackAttachmentReceipt?
    static var blockPostSemaphore: DispatchSemaphore?
    static var postStartedExpectation: XCTestExpectation?
    static var postCancelledExpectation: XCTestExpectation?
    static var postGateTimedOut = false
    static var postCommitted = false
    static var deleteSawUncommittedPost = false
    static var postBytes = Data()

    private let instanceLock = NSLock()
    private var isBlockedPost = false
    private var stopped = false

    static func reset() {
        lock.lock()
        events = []
        storedReceipt = nil
        blockPostSemaphore = nil
        postStartedExpectation = nil
        postCancelledExpectation = nil
        postGateTimedOut = false
        postCommitted = false
        deleteSawUncommittedPost = false
        postBytes = Data()
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self.events.append("\(method) \(path)")
        let postSem = Self.blockPostSemaphore
        let postStarted = Self.postStartedExpectation
        Self.lock.unlock()

        if method == "POST" && path.hasSuffix("/uploads") {
            instanceLock.lock()
            isBlockedPost = (postSem != nil)
            instanceLock.unlock()
            postStarted?.fulfill()
            if let postSem {
                DispatchQueue.global().async { [weak self] in
                    let waitRes = postSem.wait(timeout: .now() + 5)
                    guard let self else { return }
                    self.instanceLock.lock()
                    let wasStopped = self.stopped
                    self.instanceLock.unlock()
                    guard !wasStopped else { return }
                    if waitRes == .timedOut {
                        Self.lock.lock()
                        Self.postGateTimedOut = true
                        Self.lock.unlock()
                    }
                    self.finishRequest(method: method, path: path)
                }
                return
            }
        }
        finishRequest(method: method, path: path)
    }

    private func finishRequest(method: String, path: String) {
        instanceLock.lock()
        let wasStopped = stopped
        instanceLock.unlock()
        guard !wasStopped else { return }

        Self.lock.lock()
        let bytes = Self.postBytes
        var status = 200
        var body = Data()
        if method == "GET" && path.hasSuffix("/uploads") {
            if let receipt = Self.storedReceipt {
                body = (try? JSONEncoder().encode(receipt)) ?? Data()
            } else {
                status = 404
            }
        } else if method == "POST" && path.hasSuffix("/uploads") {
            let receipt = FeedbackAttachmentReceipt(
                id: String(repeating: "a", count: 64),
                url: nil,
                size: bytes.count,
                sha256: FeedbackAttachmentClient.digest(bytes),
                delete_token: String(repeating: "b", count: 64),
                expires_at: Int(Date().timeIntervalSince1970) + 604800,
                visibility: "private",
                schema_version: 2
            )
            Self.storedReceipt = receipt
            Self.postCommitted = true
            body = (try? JSONEncoder().encode(receipt)) ?? Data()
        } else if method == "DELETE" {
            if !Self.postCommitted {
                Self.deleteSawUncommittedPost = true
            }
            Self.storedReceipt = nil
            status = 204
        }
        Self.lock.unlock()

        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        instanceLock.lock()
        stopped = true
        let wasBlockedPost = isBlockedPost
        instanceLock.unlock()
        guard wasBlockedPost else { return }
        Self.lock.lock()
        let exp = Self.postCancelledExpectation
        Self.postCancelledExpectation = nil
        Self.lock.unlock()
        exp?.fulfill()
    }
}

private final class IsolatedGitHubProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Any))?
    static var paths: [String] = []

    static func reset() {
        lock.lock()
        handler = nil
        paths = []
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.paths.append(request.url?.absoluteString ?? "")
        let fn = Self.handler
        Self.lock.unlock()
        guard let fn else { return }
        let (code, headers, object) = fn(request)
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])) ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if code != 304 { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class TelemetryGateProtocol: URLProtocol {
    static let lock = NSLock()
    static var count = 0
    static var handler: ((URLRequest) -> (Int, Data))?

    static func reset() {
        lock.lock()
        count = 0
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.count += 1
        let fn = Self.handler
        Self.lock.unlock()
        let (code, data) = fn?(request) ?? (200, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class FeedbackAndTelemetryHardeningTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // B8-01: Isolate ErrorFeedback, DiagnosticEnvironment, and attachment roots for every test.
        isolation = try TestEnvironmentIsolationGuard(label: "feedback-hardening")
    }

    override func tearDownWithError() throws {
        ErrorFeedback.clearHistory()
        isolation?.tearDown()
        isolation = nil
        try super.tearDownWithError()
    }

    // MARK: - S2-B2 & S2-F8: Authenticated XPC Handoff & Transfer Lifecycle

    func testAuthenticatedHandoffSingleUseAndUntrustedPayloadGetsFreshIdentityAndReview() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let originalIncident = ErrorIncident(kind: .math, source: .quicklook)
        var reviewRequest = IncidentFeedbackRequest(incident: originalIncident, includeDiagnostics: true, notes: "broker note")
        reviewRequest.review = true
        let transfer = IncidentDocumentTransfer(
            request: reviewRequest,
            document: "# Quick Look content\n",
            sample: "$x$",
            displayName: "doc.md"
        )
        let transferToken = try transfer.persist(in: dir)

        // 1. Untrusted external `payload=` URL trying to hijack the UUID, bypass review, and steal transferToken.
        var forgedRequest = IncidentFeedbackRequest(incident: originalIncident, includeDiagnostics: true, notes: "forged")
        forgedRequest.review = false
        forgedRequest.transferToken = transferToken
        let forgedURL = try XCTUnwrap(forgedRequest.hostURL)

        var receivedDraft: IncidentDraft?
        var receivedReview: Bool?
        XCTAssertTrue(ErrorFeedback.receive(forgedURL, handoffDirectory: dir) { draft, review in
            receivedDraft = draft
            receivedReview = review
        })
        XCTAssertEqual(receivedReview, true, "Untrusted external payload URL must always require explicit review")
        XCTAssertNotEqual(receivedDraft?.incident.id, originalIncident.id, "Untrusted external URL must get a fresh UUID")
        XCTAssertNil(receivedDraft?.materialContext, "Untrusted external URL must never redeem transferToken")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: dir.appendingPathComponent(transferToken.uuidString + ".json").path),
            "Untrusted payload must not consume the broker transfer file"
        )

        // 2. File-backed `handoff=` URL without independent live peer authentication succeeds once,
        // redeems matching transferToken into materialContext for review, assigns a fresh UUID (so a local
        // writer cannot merge into a remembered draft), always forces review = true, and rejects replay.
        var brokerRequest = reviewRequest
        brokerRequest.transferToken = transferToken
        brokerRequest.review = false
        let handoffToken = try IncidentFeedbackHandoff(request: brokerRequest, createdAt: Date()).persist(in: dir)
        let handoffURL = IncidentFeedbackHandoff.hostURL(for: handoffToken)

        receivedDraft = nil
        receivedReview = nil
        let handoffDelivered = expectation(description: "broker handoff delivered")
        XCTAssertTrue(ErrorFeedback.receive(handoffURL, handoffDirectory: dir) { draft, review in
            receivedDraft = draft
            receivedReview = review
            handoffDelivered.fulfill()
        })
        wait(for: [handoffDelivered], timeout: 5.0)
        XCTAssertNotEqual(receivedDraft?.incident.id, originalIncident.id, "File-backed handoff without live peer proof must get fresh identity")
        XCTAssertEqual(receivedReview, true, "File-backed handoff without live peer proof must always require review")
        XCTAssertEqual(receivedDraft?.materialContext?.document, "# Quick Look content\n")

        // Replay must do nothing (consumed token is single-use).
        receivedDraft = nil
        let replayFailure = expectation(description: "replay triggers failure handler, not report handler")
        XCTAssertTrue(ErrorFeedback.receive(handoffURL, handoffDirectory: dir, reportHandler: { draft, _ in
            receivedDraft = draft
        }, handoffFailureHandler: { _ in
            replayFailure.fulfill()
        }))
        wait(for: [replayFailure], timeout: 5.0)
        XCTAssertNil(receivedDraft, "Handoff token must be single-use")
    }

    func testExpiredTransferCleanedUpOnConsumeAndConcurrentConsumeAllowsExactlyOne() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("transfer-exp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        var req = IncidentFeedbackRequest(incident: incident, includeDiagnostics: true, notes: "")
        req.review = true
        let transfer = IncidentDocumentTransfer(request: req, document: "secret", sample: nil, displayName: "doc.md")

        // Expired transfer is removed on consume without waiting for another persist.
        let expiredToken = try transfer.persist(in: dir)
        let expiredFile = dir.appendingPathComponent(expiredToken.uuidString + ".json")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: expiredFile.path)
        XCTAssertThrowsError(try IncidentDocumentTransfer.consume(token: expiredToken, in: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredFile.path))

        // Concurrent consume claims atomically so only one consumer wins.
        let liveToken = try transfer.persist(in: dir)
        let lock = NSLock()
        var successes = 0
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            if (try? IncidentDocumentTransfer.consume(token: liveToken, in: dir)) != nil {
                lock.lock(); successes += 1; lock.unlock()
            }
        }
        XCTAssertEqual(successes, 1)
    }

    // MARK: - S2-F3, S2-F4, S2-F5, S2-F6, S2-F7: Attachment Journal Integrity & Lifecycle

    func testEscapeHeavy17MiBDocumentKeepsJobJSONTinyAndCorruptJournalIsNeverOverwritten() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("job-heavy-\(UUID().uuidString)")
        FeedbackAttachmentJob.directoryOverride = root
        defer { FeedbackAttachmentJob.directoryOverride = nil; try? FileManager.default.removeItem(at: root) }

        // 17 MiB of backslashes would exceed 34 MiB if embedded in JSON; storing in document.txt keeps job.json tiny.
        let heavyDoc = String(repeating: "\\", count: 17 * 1024 * 1024)
        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: heavyDoc, sample: nil, originalURL: nil, provenance: "test", displayName: "heavy.md")
        draft.attachmentFingerprint = "fp-heavy"
        let dummyZip = root.appendingPathComponent("dummy.zip")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("PK\u{03}\u{04}zip-bytes".utf8).write(to: dummyZip)

        let job = try FeedbackAttachmentJob.prepare(draft, zip: dummyZip)
        let metaAttrs = try FileManager.default.attributesOfItem(atPath: job.folder.appendingPathComponent("job.json").path)
        let metaSize = (metaAttrs[.size] as? NSNumber)?.intValue ?? Int.max
        XCTAssertLessThan(metaSize, 16 * 1024, "job.json must stay small regardless of document escaping")

        let reloaded = try FeedbackAttachmentJob.load(draft.incident.id)
        XCTAssertEqual(reloaded.document.utf8.count, heavyDoc.utf8.count)
        XCTAssertEqual(reloaded.key, job.key)

        // Corrupt job.json and verify prepare refuses to overwrite it.
        let corruptBytes = Data("{corrupt".utf8)
        try corruptBytes.write(to: job.folder.appendingPathComponent("job.json"))
        XCTAssertThrowsError(try FeedbackAttachmentJob.loadIfPresent(draft.incident.id))
        XCTAssertThrowsError(try FeedbackAttachmentJob.prepare(draft, zip: dummyZip))
        XCTAssertEqual(try Data(contentsOf: job.folder.appendingPathComponent("job.json")), corruptBytes)
    }

    func testTamperedZIPRejectedAndStagedMissingZIPRepairedUnderSameKey() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("job-tamper-\(UUID().uuidString)")
        FeedbackAttachmentJob.directoryOverride = root
        defer { FeedbackAttachmentJob.directoryOverride = nil; try? FileManager.default.removeItem(at: root) }

        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.includeDiagnostics = false
        draft.notes = "initial note"
        draft.materialContext = FeedbackMaterialContext(document: "# Sample", sample: nil, originalURL: nil, provenance: "test", displayName: "sample.md")
        let zip = try draft.prepareDocumentAttachment(in: root.appendingPathComponent("staged"))
        let first = try FeedbackAttachmentJob.prepare(draft, zip: zip)

        // S2-F7: Updating notes when diagnostics are excluded leaves fingerprint unchanged and updates job cleanly.
        draft.notes = "updated note after browser failure"
        let updated = try FeedbackAttachmentJob.prepare(draft, zip: zip)
        XCTAssertEqual(updated.key, first.key)
        XCTAssertEqual(updated.notes, "updated note after browser failure")

        // S2-F4: If a never-submitted staged job loses its ZIP, prepare repairs it under the SAME key.
        try FileManager.default.removeItem(at: first.zip)
        let repaired = try FeedbackAttachmentJob.prepare(draft, zip: zip)
        XCTAssertEqual(repaired.key, first.key)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repaired.zip.path))

        // S2-F5: Tampering with the committed ZIP on disk is rejected before upload.
        try Data("tampered bytes".utf8).write(to: repaired.zip)
        XCTAssertThrowsError(try repaired.readVerifiedZIP()) { error in
            XCTAssertEqual(error as? FeedbackAttachmentError, .tampered)
        }
        XCTAssertThrowsError(try FeedbackAttachmentJob.prepare(draft, zip: zip)) { error in
            XCTAssertEqual(error as? FeedbackAttachmentError, .tampered)
        }
    }

    func testPruneExpiredRemovesExpiredJobsAndPreservesLiveAndUncertainCapabilities() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("job-prune-\(UUID().uuidString)")
        FeedbackAttachmentJob.directoryOverride = root
        defer { FeedbackAttachmentJob.directoryOverride = nil; try? FileManager.default.removeItem(at: root) }

        func makeJob(receiptExpiry: Int?, state: FeedbackAttachmentJob.UploadState, created: Date = Date()) throws -> FeedbackAttachmentJob {
            let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
            draft.materialContext = FeedbackMaterialContext(document: "# doc", sample: nil, originalURL: nil, provenance: "test")
            let zip = try draft.prepareDocumentAttachment(in: root.appendingPathComponent("pkg-\(draft.incident.id.uuidString)"))
            var job = try FeedbackAttachmentJob.prepare(draft, zip: zip)
            job.uploadState = state
            job.created = created
            if let receiptExpiry {
                job.receipt = FeedbackAttachmentReceipt(
                    id: String(repeating: "a", count: 64),
                    url: nil,
                    size: job.zipSize ?? 1,
                    sha256: job.zipSHA256 ?? String(repeating: "b", count: 64),
                    delete_token: String(repeating: "c", count: 64),
                    expires_at: receiptExpiry,
                    visibility: "private"
                )
            }
            try job.save(writeDocument: false)
            return job
        }

        let now = Date()
        let expired = try makeJob(receiptExpiry: Int(now.addingTimeInterval(-7200).timeIntervalSince1970), state: .uploaded)
        let live = try makeJob(receiptExpiry: Int(now.addingTimeInterval(86400).timeIntervalSince1970), state: .uploaded)
        let uncertain = try makeJob(receiptExpiry: nil, state: .uncertain, created: now.addingTimeInterval(-10 * 86400))

        FeedbackAttachmentJob.pruneExpired(now: now)
        XCTAssertNil(try FeedbackAttachmentJob.loadIfPresent(expired.incident.id))
        XCTAssertNotNil(try FeedbackAttachmentJob.loadIfPresent(live.incident.id))
        XCTAssertNotNil(try FeedbackAttachmentJob.loadIfPresent(uncertain.incident.id))
    }

    // MARK: - S2-F2: Serialized Coordinator & Network Cancellation

    func testCoordinatorSerializesUploadAndRevokeAcrossWindows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coord-\(UUID().uuidString)")
        FeedbackAttachmentJob.directoryOverride = root
        SerializedAttachmentProtocol.reset()
        defer {
            FeedbackAttachmentJob.directoryOverride = nil
            SerializedAttachmentProtocol.reset()
            try? FileManager.default.removeItem(at: root)
        }

        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: "# Race test", sample: nil, originalURL: nil, provenance: "test")
        let zip = try draft.prepareDocumentAttachment(in: root.appendingPathComponent("pkg"))
        let job = try FeedbackAttachmentJob.prepare(draft, zip: zip)
        let bytes = try job.readVerifiedZIP()

        let sem = DispatchSemaphore(value: 0)
        let postStarted = expectation(description: "POST started")
        SerializedAttachmentProtocol.postBytes = bytes
        SerializedAttachmentProtocol.blockPostSemaphore = sem
        SerializedAttachmentProtocol.postStartedExpectation = postStarted

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SerializedAttachmentProtocol.self]
        let uploadClient = FeedbackAttachmentClient(configuration: config)
        let revokeClient = FeedbackAttachmentClient(configuration: config)

        let uploadTask = Task {
            try await FeedbackAttachmentCoordinator.shared.upload(
                incident: job.incident.id,
                expectedKey: job.key,
                expectedSHA256: job.zipSHA256!,
                sharePublic: false,
                client: uploadClient
            )
        }
        await fulfillment(of: [postStarted], timeout: 3)

        // Start a concurrent revoke and synchronize on ACTUAL admission to the coordinator's
        // pending waiter queue while POST is still blocked (B10-39, B22-75: clear hook in awaited teardown!).
        let revokeQueued = expectation(description: "revoke queued on coordinator behind active upload")
        await FeedbackAttachmentCoordinator.shared.setOnAcquireWaiterQueuedForTesting { incidentID in
            if incidentID == job.incident.id {
                revokeQueued.fulfill()
            }
        }
        let revokeTask = Task {
            return try await FeedbackAttachmentCoordinator.shared.revoke(incident: job.incident.id, client: revokeClient)
        }
        await fulfillment(of: [revokeQueued], timeout: 3)
        await FeedbackAttachmentCoordinator.shared.setOnAcquireWaiterQueuedForTesting(nil)

        // Confirm DELETE has NOT started while POST is still blocked behind the gate.
        SerializedAttachmentProtocol.lock.lock()
        let eventsWhileBlocked = SerializedAttachmentProtocol.events
        SerializedAttachmentProtocol.lock.unlock()
        XCTAssertFalse(eventsWhileBlocked.contains { $0.hasPrefix("DELETE ") }, "DELETE must never start while POST is still in flight")

        // Release the blocked POST so server commits the object.
        sem.signal()
        _ = try await uploadTask.value
        let revokeOutcome = try await revokeTask.value

        // Revoke must have waited for upload, issued DELETE only AFTER POST committed, and removed the local folder.
        SerializedAttachmentProtocol.lock.lock()
        let timedOut = SerializedAttachmentProtocol.postGateTimedOut
        let deleteBeforeCommit = SerializedAttachmentProtocol.deleteSawUncommittedPost
        let finalEvents = SerializedAttachmentProtocol.events
        let finalReceipt = SerializedAttachmentProtocol.storedReceipt
        SerializedAttachmentProtocol.lock.unlock()
        XCTAssertFalse(timedOut, "Blocked POST gate must be released by test, never via timeout")
        XCTAssertFalse(deleteBeforeCommit, "DELETE must not execute before gated POST commits")
        XCTAssertEqual(revokeOutcome, .serverRevoked)
        XCTAssertTrue(finalEvents.contains { $0.hasPrefix("DELETE /feedback/objects/") })
        XCTAssertNil(finalReceipt)
        XCTAssertNil(try FeedbackAttachmentJob.loadIfPresent(job.incident.id))
    }

    func testTaskCancellationCancelsUnderlyingURLSessionTask() async throws {
        SerializedAttachmentProtocol.reset()
        defer { SerializedAttachmentProtocol.reset() }

        let sem = DispatchSemaphore(value: 0)
        let postStarted = expectation(description: "POST started")
        let postCancelled = expectation(description: "blocked POST URLSessionTask cancelled")
        let bytes = Data("PK\u{03}\u{04}cancel-test".utf8)
        SerializedAttachmentProtocol.postBytes = bytes
        SerializedAttachmentProtocol.blockPostSemaphore = sem
        SerializedAttachmentProtocol.postStartedExpectation = postStarted
        SerializedAttachmentProtocol.postCancelledExpectation = postCancelled

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SerializedAttachmentProtocol.self]
        let client = FeedbackAttachmentClient(configuration: config)

        let task = Task {
            try await client.upload(bytes, incident: UUID(), key: String(repeating: "c", count: 64), sharePublic: false)
        }
        await fulfillment(of: [postStarted], timeout: 3)
        task.cancel()
        await fulfillment(of: [postCancelled], timeout: 3)
        sem.signal()

        do {
            _ = try await task.value
            XCTFail("Cancelled upload task must throw")
        } catch {
            // Expected cancellation / NSURLErrorCancelled
        }
        XCTAssertNil(SerializedAttachmentProtocol.storedReceipt, "Cancelled POST must not commit a receipt")
    }

    // MARK: - S2-F1 & Q29-23: Failed Document Replacement Preserves Captured Material & Copy Failure Reports Honestly

    @MainActor
    func testFailedReplacementClearsPreviousDocumentAndCopyFailureReportsHonestly() {
        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: "# Original", sample: nil, originalURL: nil, provenance: "test", displayName: "orig.md")
        let controller = IncidentReportWindow(draft: draft)
        defer { controller.window?.close() }

        // Q29-23: Choosing an unreadable replacement must preserve the previously captured document
        // instead of discarding the user's captured work, while invalidating consent and surfacing
        // an actionable message so the user can retry or uncheck the attachment.
        controller.applyChosenDocument(URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString).md"))
        XCTAssertEqual(draft.materialContext?.document, "# Original")
        XCTAssertNil(draft.attachmentURL)
        XCTAssertTrue(
            controller.statusTextForTesting.contains(ErrorFeedback.text("Could not read the selected document. Your previous captured content was kept; choose another file or uncheck the attachment to continue.")),
            "Failed replacement must explain that previous captured content was kept: \(controller.statusTextForTesting)"
        )

        // Failed pasteboard copy must not claim success.
        controller.copyToPasteboard = { _ in false }
        controller.perform(NSSelectorFromString("copyReport"))
        func labels(_ view: NSView) -> [String] {
            let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
            return own + view.subviews.flatMap(labels)
        }
        let allText = labels(controller.window!.contentView!)
        XCTAssertFalse(allText.contains(ErrorFeedback.text("Report copied.")))
        XCTAssertTrue(allText.contains(ErrorFeedback.text("Could not copy the report. Select the text or save it instead.")))
    }

    // MARK: - S2-F9 & S2-F10: Tail-Window Offset & Registry Eviction Fallback

    func testRendererRegistryTranslatesLineOffsetAndEvictsFIFOOver100() {
        let registry = RendererErrorRegistry()
        let gen = registry.beginDocument()
        registry.sourceContext = { ("line1001\nline1002\nline1003\nline1004", nil) }
        registry.sourceLineOffset = { 1000 }

        // Offset line numbers > 1_000_000 are accepted when local window lines are valid.
        registry.sourceLineOffset = { 1_500_000 }
        let huge = registry.receive([
            "action": "record", "kind": "math", "generation": gen, "id": "1",
            "lineStart": 1_500_002, "lineEnd": 1_500_003
        ])
        XCTAssertNotNil(huge)

        let previousPresenter = ErrorFeedback.materialPresenter
        defer { ErrorFeedback.materialPresenter = previousPresenter }
        var captured: IncidentDraft?
        ErrorFeedback.materialPresenter = { captured = $0 }
        registry.handle(["action": "materials", "kind": "math", "generation": gen, "id": "1"])
        XCTAssertEqual(captured?.materialContext?.sample, "line1002\nline1003")

        // Record 105 distinct IDs: 101st..105th succeed and evicted ID "1" still activates cleanly.
        for i in 2...105 {
            XCTAssertNotNil(registry.receive(["action": "record", "kind": "math", "generation": gen, "id": "\(i)"]))
        }
        XCTAssertNotNil(registry.receive(["action": "inspect", "kind": "math", "generation": gen, "id": "105"]))
        XCTAssertNotNil(registry.receive(["action": "inspect", "kind": "math", "generation": gen, "id": "1"]))
        // Never-recorded IDs remain rejected.
        XCTAssertNil(registry.receive(["action": "inspect", "kind": "math", "generation": gen, "id": "9999"]))
    }

    // MARK: - S2-F12: Follow-Up State Compaction

    func testFollowUpStateCompactsLargeReplyHistoryBelow8MiBWithoutResurfacingAcknowledged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("followup-compact-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state.json")

        let incident = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var state = FeedbackFollowUpState()
        state.register(incident: incident, date: baseDate)
        try state.associate(
            incident: incident,
            candidates: [FeedbackIssue(number: 99, title: "Large history", body: "Incident: \(incident.uuidString)", author: "reporter", createdAt: baseDate)]
        )

        let longBody = String(repeating: "a", count: 4000)
        // 23 batches * 100 * 4000 bytes > 9.2 MiB uncompacted.
        for batch in 0..<23 {
            let replies = (1...100).map { offset -> FeedbackReply in
                let id = Int64(batch * 100 + offset)
                return FeedbackReply(id: id, author: "maintainer", body: longBody, createdAt: baseDate.addingTimeInterval(Double(id)))
            }
            state.merge(number: 99, replies: replies)
        }
        // Acknowledge the first 2,200 replies, leaving 100 unread.
        for item in state.unread.prefix(2200) {
            XCTAssertTrue(state.activate(item, open: { _ in true }))
        }
        try state.save(to: file)
        let diskSize = try Data(contentsOf: file).count
        XCTAssertLessThanOrEqual(diskSize, FeedbackFollowUpState.maxEncodedBytes)

        var reloaded = try FeedbackFollowUpState.load(from: file)
        XCTAssertEqual(reloaded.unread.count, 100)
        XCTAssertEqual(reloaded.unread.first?.reply.id, 2201)

        // Re-merging an already-compacted acknowledged reply must NOT resurface it as unread.
        reloaded.merge(number: 99, replies: [FeedbackReply(id: 1, author: "maintainer", body: "old", createdAt: baseDate.addingTimeInterval(1))])
        XCTAssertEqual(reloaded.unread.count, 100)
    }

    // MARK: - S1-F01..F04: Follow-Up Concurrency, Isolation, Disable Cancellation & Delivery-Gated Notifications

    @MainActor
    func testFollowUpIsolatesDiscoveryAndPerIssueErrorsAndStopsPaginationOnDisable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("followup-iso-\(UUID().uuidString)")
        IsolatedGitHubProtocol.reset()
        defer {
            IsolatedGitHubProtocol.reset()
            try? FileManager.default.removeItem(at: root)
        }

        // B5-38: Use an isolated UUID UserDefaults suite and empty attachment jobs provider
        // so tests never touch UserDefaults.standard or the live FeedbackUploads directory.
        let suite = "FeedbackHardeningTests.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        isolatedDefaults.set(true, forKey: "feedback.followReplies")

        let file = root.appendingPathComponent("state.json")
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let unlinkedID = UUID()
        let brokenID = UUID()
        let healthyID = UUID()

        var state = FeedbackFollowUpState()
        state.register(incident: unlinkedID, date: base)
        state.register(incident: brokenID, date: base)
        state.register(incident: healthyID, date: base)
        try state.associate(incident: brokenID, candidates: [FeedbackIssue(number: 10, title: "Broken", body: "Incident: \(brokenID)", author: "rep", createdAt: base)], manual: true)
        try state.associate(incident: healthyID, candidates: [FeedbackIssue(number: 20, title: "Healthy", body: "Incident: \(healthyID)", author: "rep", createdAt: base)], manual: true)
        try state.save(to: file)

        IsolatedGitHubProtocol.handler = { req in
            let url = req.url!.absoluteString
            if url.contains("/issues?") {
                // Simulate 500 error in auto-discovery.
                return (500, [:], ["message": "discovery error"])
            }
            if url.contains("/issues/10/comments") {
                return (500, [:], ["message": "issue 10 broken"])
            }
            if url.contains("/issues/20/comments") {
                return (200, [:], [["id": 501, "body": "Fixed!", "user": ["login": "maintainer"], "created_at": "2026-11-17T07:00:00Z"]])
            }
            return (404, [:], ["message": "not found"])
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IsolatedGitHubProtocol.self]
        let controller = FeedbackFollowUpController(
            file: file,
            session: URLSession(configuration: config),
            defaults: isolatedDefaults,
            attachmentJobsProvider: { [] }
        )

        // Delivery-gated notification test: first attempt fails, second succeeds.
        let notifLogKey = "feedback.notifiedReplies"
        isolatedDefaults.removeObject(forKey: notifLogKey)
        var shouldFailNotif = true
        var notifAttempts = 0
        controller.notificationAdder = { _, done in
            notifAttempts += 1
            done(shouldFailNotif ? CocoaError(.featureUnsupported) : nil)
        }

        controller.refresh(force: true)
        for _ in 0..<100 {
            if controller.unreadCount == 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(controller.unreadCount, 1, "Healthy issue #20 must still receive replies despite discovery & #10 failures")
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(notifAttempts, 1)
        XCTAssertFalse((isolatedDefaults.stringArray(forKey: notifLogKey) ?? []).contains("20:501"))

        // Second notification attempt succeeds -> now recorded in dedup log.
        shouldFailNotif = false
        controller.notifyNewReplies()
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(notifAttempts, 2)
        XCTAssertTrue((isolatedDefaults.stringArray(forKey: notifLogKey) ?? []).contains("20:501"))

        // Denied authorization sets notificationsDenied flag.
        controller.notificationAuthorizer = { done in done(false, nil) }
        controller.askNotifications()
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(controller.notificationsDenied)

        // Untrack removes only the unlinked report.
        controller.untrack(unlinkedID)
        XCTAssertEqual(controller.state.reports.count, 2)
        XCTAssertFalse(controller.state.reports.contains { $0.incident == unlinkedID })

        // Disabling mid-pagination prevents page 2 from ever being requested (B10-40).
        IsolatedGitHubProtocol.reset()
        let page1Hit = expectation(description: "page 1 requested")
        let page1Release = DispatchSemaphore(value: 0)
        var page1Signaled = false
        defer {
            if !page1Signaled {
                page1Signaled = true
                page1Release.signal()
            }
        }
        let pageLock = NSLock()
        var handledPage1 = false
        var unexpectedPages: [String] = []
        IsolatedGitHubProtocol.handler = { req in
            let pageValue = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "page" })?.value
            if pageValue == "1" {
                pageLock.lock()
                let isFirst = !handledPage1
                handledPage1 = true
                pageLock.unlock()
                if isFirst {
                    page1Hit.fulfill()
                    _ = page1Release.wait(timeout: .now() + 3)
                }
                let rows: [[String: Any]] = (1...100).map { ["id": $0 + 1000, "body": "r", "user": ["login": "m"], "created_at": "2026-11-17T08:00:00Z"] }
                return (200, [:], rows)
            }
            pageLock.lock()
            unexpectedPages.append(req.url?.absoluteString ?? "<nil>")
            pageLock.unlock()
            return (200, [:], [])
        }
        controller.refresh(force: true)
        await fulfillment(of: [page1Hit], timeout: 3)
        controller.enable(false)
        page1Signaled = true
        page1Release.signal()
        // Synchronize on actual refresh termination instead of a fixed 120 ms sleep (B10-40).
        let stopDeadline = Date().addingTimeInterval(3.0)
        while controller.isRefreshingForTesting && Date() < stopDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(controller.isRefreshingForTesting, "Refresh must settle promptly after disabling follow-up")
        await controller.waitForPersistenceForTesting()
        IsolatedGitHubProtocol.lock.lock()
        let recordedPaths = IsolatedGitHubProtocol.paths
        IsolatedGitHubProtocol.lock.unlock()
        pageLock.lock()
        let badPages = unexpectedPages
        pageLock.unlock()
        XCTAssertTrue(badPages.isEmpty, "Unexpected non-page-1 requests observed: \(badPages)")
        let requestedPages = recordedPaths.compactMap { raw -> String? in
            URL(string: raw).flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value }
        }
        XCTAssertFalse(requestedPages.contains("2"), "Disabling follow-up must stop subsequent pages (observed pages=\(requestedPages))")
    }

    // MARK: - S1-F05, S1-F06, S1-F09: General Feedback URL Budget, Draft Store & Clipboard

    @MainActor
    func testGeneralFeedbackLinkPreservesIncidentIDOverUnicodeBudgetAndChecksCopyResult() throws {
        let id = UUID()
        let desc = "Incident: \(id.uuidString)\n" + String(repeating: "中文العربية😀", count: 800)
        let link = FeedbackIssueLink.bug(version: "1.52.900", report: nil, description: desc)
        XCTAssertTrue(link.omitted)
        XCTAssertLessThanOrEqual(link.url.absoluteString.utf8.count, 6000)
        let items = try XCTUnwrap(URLComponents(url: link.url, resolvingAgainstBaseURL: false)?.queryItems)
        let descriptionValue = try XCTUnwrap(items.first(where: { $0.name == "description" })?.value)
        XCTAssertTrue(descriptionValue.contains("Incident: \(id.uuidString)"), "Incident tracking ID must never be dropped")

        let store = GeneralFeedbackDraftStore()
        store.notes = "User typed details"
        store.includeDiagnostics = false
        XCTAssertTrue(store.fullReport.contains("Incident: \(store.trackingIncident.id.uuidString)"))
        XCTAssertFalse(store.copyReport(using: { _ in false }))
        XCTAssertNotEqual(store.status, NSLocalizedString("Report copied.", comment: ""))
    }

    // MARK: - S1-F06, S1-F07, S1-F08: Material Window Sync, Mode Isolation & Async ZIP

    @MainActor
    func testMaterialWindowSyncsParentOptionsIsolatesDocumentReplacementAndPreservesSampleMode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("A.md")
        let fileB = dir.appendingPathComponent("B.md")
        try "# Doc A".write(to: fileA, atomically: true, encoding: .utf8)
        try "# Doc B".write(to: fileB, atomically: true, encoding: .utf8)

        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.notes = "note 1"
        draft.includeDiagnostics = true
        draft.materialContext = FeedbackMaterialContext(document: "# Doc A", sample: "$a$", originalURL: fileA, provenance: "captured-render-input", displayName: "A.md")

        let controller = FeedbackMaterialWindow(draft)
        defer { controller.window?.close() }

        // S1-F06: Reopening syncs updated parent diagnostics opt-out and notes.
        let updatedParent = IncidentDraft(draft.incident)
        updatedParent.notes = "note 2"
        updatedParent.includeDiagnostics = false
        controller.sync(from: updatedParent)
        XCTAssertFalse(controller.draft.includeDiagnostics)
        XCTAssertEqual(controller.draft.notes, "note 2")

        // S1-F07: A -> choose B -> switch to sample -> switch back to document -> must retain B's URL & provenance!
        controller.applyChosenDocument(fileB)
        controller.selectMode(0)
        controller.selectMode(1)

        var handedOff: IncidentDraft?
        controller.reportHandler = { handedOff = $0 }
        controller.openPage()
        XCTAssertEqual(handedOff?.materialContext?.originalURL, fileB)
        XCTAssertEqual(handedOff?.materialContext?.provenance, "selected-at-report-time")
        XCTAssertEqual(handedOff?.materialContext?.mode, "document")

        // Switching to sample and clicking Open Feedback Page preserves mode == "sample" and packages sample.md.
        controller.selectMode(0)
        controller.openPage()
        XCTAssertEqual(handedOff?.materialContext?.mode, "sample")
        let zip = try XCTUnwrap(handedOff).prepareDocumentAttachment(in: dir.appendingPathComponent("pkg"))
        let listRes = try runBoundedSubprocess(executable: "/usr/bin/unzip", arguments: ["-Z1", zip.path], timeout: 15.0)
        XCTAssertFalse(listRes.unresolvedOwnership, "unzip -Z1 left unresolved process group")
        XCTAssertFalse(listRes.timedOut, "unzip -Z1 timed out")
        XCTAssertFalse(listRes.killedSurvivingDescendants, "unzip -Z1 left surviving descendants")
        XCTAssertEqual(listRes.terminationStatus, 0, "unzip -Z1 failed: \(listRes.stderrString)")
        let list = listRes.stdoutString
        XCTAssertTrue(list.contains("sample.md"))
        XCTAssertFalse(list.contains("document.md"))
    }

    @MainActor
    func testMaterialWindowWriteZIPRunsOffMainThreadAndCancelsOnClose() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mat-async-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let slowStub = dir.appendingPathComponent("slow-ditto.sh")
        try "#!/bin/sh\nsleep 10\n".write(to: slowStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowStub.path)

        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: "# Async", sample: nil, originalURL: nil, provenance: "test")
        let controller = FeedbackMaterialWindow(draft)
        controller.compressorURL = slowStub

        let pkg = try FeedbackReproduction.prepare(source: "# Async", mode: "document", diagnostics: "", incident: draft.incident.id)
        let finished = expectation(description: "cancelled cleanly")
        var receivedError: Error?
        controller.writePackageAsync(to: dir.appendingPathComponent("out.zip"), package: pkg) { result in
            if case .failure(let err) = result { receivedError = err }
            finished.fulfill()
        }
        // Main thread remains responsive; switching material mode while open cancels the slow compressor promptly
        // (while closing after Save Panel confirmation intentionally lets confirmed writes finish independently — H14-13).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            controller.selectMode(0)
        }
        wait(for: [finished], timeout: 3)
        XCTAssertTrue(receivedError is CancellationError)
    }

    // MARK: - S2-T1, S2-T2, S2-T3: Telemetry Retention, Atomic Opt-Out Gate & Honest Ack

    func testTelemetryPrunesExpiredBucketsAndScrubsExpiredLifecycleWithoutRecreatingFirstUse() {
        var state = UsageTelemetryState()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        state.record(source: "app", version: "1.0.0", os: "15.0", at: t0, seconds: 10, views: 1)
        XCTAssertNotNil(state.lifecycle)
        XCTAssertFalse(state.lifecycleAcknowledged)

        // 100 days later without any new activity: broker preparation must prune both bucket and lifecycle metadata.
        let t100 = t0.addingTimeInterval(100 * 86400)
        XCTAssertFalse(state.hasPendingUpload(at: t100))
        XCTAssertNil(state.prepare(at: t100))
        XCTAssertTrue(state.buckets.isEmpty)
        XCTAssertNil(state.lifecycle, "Expired lifecycle metadata must be scrubbed from storage")
        XCTAssertTrue(state.lifecycleAcknowledged)

        // New activity later must NOT recreate a second first-use lifecycle event.
        state.record(source: "app", version: "1.0.0", os: "15.0", at: t100, seconds: 5, views: 1)
        XCTAssertNil(state.lifecycle)
    }

    func testTelemetryOptOutBeforeLockedResumePreventsTransmissionAndMissingLifecycleAckReturnsFalse() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("telem-gate-\(UUID().uuidString)")
        TelemetryGateProtocol.reset()
        defer {
            TelemetryGateProtocol.reset()
            try? FileManager.default.removeItem(at: root)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TelemetryGateProtocol.self]
        let uploader = UsageTelemetry(directory: root, configuration: config)
        let host = UsageTelemetry(directory: root, configuration: config)

        let now = Date()
        uploader.transaction { $0.record(source: "quicklook", version: "1.0.0", os: "15.0", at: now, seconds: 20, views: 1) }

        // S2-T1: Opt-out from another instance right before resume gate must abort upload with 0 requests sent.
        uploader.beforeResumeHook = {
            XCTAssertTrue(host.setEnabled(false))
        }
        let optedOut = expectation(description: "flush aborted by opt-out")
        uploader.flush(now: now) { ok in
            XCTAssertFalse(ok)
            optedOut.fulfill()
        }
        wait(for: [optedOut], timeout: 3)
        XCTAssertEqual(TelemetryGateProtocol.count, 0, "Opt-out completing before resume gate must prevent transmission")

        // S2-T3: Server accepts counters on v4 but omits lifecycle_ack -> flush reports false and keeps lifecycle pending.
        uploader.beforeResumeHook = nil
        XCTAssertTrue(host.setEnabled(true))
        uploader.transaction { $0.record(source: "quicklook", version: "1.0.0", os: "15.0", at: now, seconds: 20, views: 1) }
        let bucketID = try XCTUnwrap(uploader.transaction { $0.buckets.first?.bucket_id } ?? nil)
        TelemetryGateProtocol.handler = { _ in
            let ack = try! JSONSerialization.data(withJSONObject: ["accepted": [bucketID: 1]])
            return (200, ack)
        }
        let incomplete = expectation(description: "missing lifecycle ack returns false")
        uploader.flush(now: now) { ok in
            XCTAssertFalse(ok)
            incomplete.fulfill()
        }
        wait(for: [incomplete], timeout: 3)
        XCTAssertEqual(uploader.transaction { $0.buckets.first?.acknowledged }, 1)
        XCTAssertTrue(uploader.transaction { $0.hasPendingLifecycle } == true)
    }
}
