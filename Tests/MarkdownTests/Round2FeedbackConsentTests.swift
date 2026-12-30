import AppKit
import XCTest

private final class R2AttachmentMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var events: [String] = []
    static var lookupMode: String = "404" // "404", "receipt", "oversize"
    static var storedReceipt: FeedbackAttachmentReceipt?
    static var postCount = 0
    static var oversizeChunksServed = 0

    static func reset() {
        lock.lock()
        events = []
        lookupMode = "404"
        storedReceipt = nil
        postCount = 0
        oversizeChunksServed = 0
        lock.unlock()
    }

    static func currentPostCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return postCount
    }

    static func currentOversizeChunksServed() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return oversizeChunksServed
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
        let mode = Self.lookupMode
        let receipt = Self.storedReceipt
        if method == "POST" && path.hasSuffix("/uploads") { Self.postCount += 1 }
        Self.lock.unlock()

        if mode == "oversize" {
            // Stream > 64 KiB without Content-Length (chunked-style) to test streaming cap (S2-27).
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunk = Data(repeating: 0x41, count: 32 * 1024)
            for _ in 0..<3 {
                Self.lock.lock()
                Self.oversizeChunksServed += 1
                Self.lock.unlock()
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        var status = 200
        var body = Data()
        if method == "GET" && path.hasSuffix("/uploads") {
            if let receipt, mode == "receipt" {
                body = (try? JSONEncoder().encode(receipt)) ?? Data()
            } else {
                status = 404
            }
        } else if method == "DELETE" {
            Self.lock.lock()
            Self.storedReceipt = nil
            Self.lock.unlock()
            status = 204
        } else {
            status = 500
        }

        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class R2SuspendGitHubProtocol: URLProtocol {
    static let lock = NSLock()
    static var requestCount = 0
    static var sem: DispatchSemaphore?
    static var firstHit: XCTestExpectation?

    static func reset() {
        lock.lock()
        requestCount = 0
        sem = nil
        firstHit = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requestCount += 1
        let count = Self.requestCount
        let s = Self.sem
        let hit = Self.firstHit
        Self.lock.unlock()

        if count == 1 {
            hit?.fulfill()
            if let s {
                DispatchQueue.global().async { [weak self] in
                    _ = s.wait(timeout: .now() + 3)
                    self?.deliverEmpty()
                }
                return
            }
        }
        deliverEmpty()
    }

    private func deliverEmpty() {
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("[]".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round2FeedbackConsentTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // B8-01 & B8-19: Isolate ErrorFeedback, preference store, job directory, and ZIP staging root.
        isolation = try TestEnvironmentIsolationGuard(label: "r2-consent")
    }

    override func tearDownWithError() throws {
        ErrorFeedback.clearHistory()
        isolation?.tearDown()
        isolation = nil
        try super.tearDownWithError()
    }

    // MARK: - S1-03 / S2-02: Mutated referenced resource between review and Continue makes zero POSTs

    @MainActor
    func testChangedReferencedResourceBetweenReviewAndContinueStopsWithZeroPOSTs() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-consent-\(UUID().uuidString)", isDirectory: true)
        let stagingDir = dir.appendingPathComponent("staging", isDirectory: true)
        let outsideSentinelDir = dir.appendingPathComponent("outside-sentinel", isDirectory: true)
        let outsideSentinel = outsideSentinelDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outsideSentinel, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3 * 86400)],
            ofItemAtPath: outsideSentinel.path
        )
        let prevJobs = FeedbackAttachmentJob.directoryOverride
        let prevStaging = IncidentDraft.attachmentDirectoryOverride
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = stagingDir
        R2AttachmentMockProtocol.reset()
        defer {
            FeedbackAttachmentJob.directoryOverride = prevJobs
            IncidentDraft.attachmentDirectoryOverride = prevStaging
            R2AttachmentMockProtocol.reset()
            try? FileManager.default.removeItem(at: dir)
        }

        let img = dir.appendingPathComponent("shot.png")
        try Data("v1-reviewed-image".utf8).write(to: img)
        let docURL = dir.appendingPathComponent("doc.md")

        let draft = IncidentDraft(ErrorIncident(kind: .images, source: .app))
        draft.materialContext = FeedbackMaterialContext(
            document: "![shot](shot.png)\n",
            sample: nil,
            originalURL: docURL,
            provenance: "test",
            displayName: "doc.md"
        )
        draft.attachmentResources = [img]
        draft.shareAttachment = true

        let controller = IncidentReportWindow(draft: draft)
        defer { controller.window?.close() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R2AttachmentMockProtocol.self]
        controller.attachmentClient = { FeedbackAttachmentClient(configuration: config) }

        // Wait for initial ZIP review preparation to finish.
        for _ in 0..<100 {
            if draft.attachmentURL != nil && draft.attachmentZipSHA256 != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let reviewedURL = try XCTUnwrap(draft.attachmentURL)
        let reviewedSHA = try XCTUnwrap(draft.attachmentZipSHA256)
        XCTAssertTrue(
            reviewedURL.standardizedFileURL.path.hasPrefix(stagingDir.standardizedFileURL.path + "/"),
            "Initial ZIP must be staged strictly under isolated staging root: \(reviewedURL.path)"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideSentinel.path), "Staging prune must never touch directories outside the test staging root")

        // Mutate the referenced image on disk AFTER review and BEFORE clicking Continue.
        try Data("v2-MUTATED-SECRET".utf8).write(to: img)

        controller.perform(NSSelectorFromString("openPage"))
        // Wait deterministically for async re-preparation to complete (never pass on nil/stale state, B7-37).
        var rebuiltURL: URL?
        var rebuiltSHA: String?
        for _ in 0..<200 {
            if let currentURL = draft.attachmentURL,
               let currentSHA = draft.attachmentZipSHA256,
               currentURL != reviewedURL,
               currentSHA != reviewedSHA {
                rebuiltURL = currentURL
                rebuiltSHA = currentSHA
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(R2AttachmentMockProtocol.currentPostCount(), 0, "Changed resource between review and Continue must NOT POST without renewed confirmation")
        let finalURL = try XCTUnwrap(rebuiltURL, "Re-preparation must produce a non-nil replacement ZIP URL")
        let finalSHA = try XCTUnwrap(rebuiltSHA, "Re-preparation must produce a non-nil replacement ZIP SHA-256")
        XCTAssertNotEqual(finalURL, reviewedURL, "Each preparation must use a fresh immutable ZIP path")
        XCTAssertNotEqual(finalSHA, reviewedSHA, "Updated reviewed SHA must reflect the new package pending renewed confirmation")
        XCTAssertTrue(FileManager.default.fileExists(atPath: finalURL.path), "Rebuilt ZIP must exist on disk")
        XCTAssertTrue(
            finalURL.standardizedFileURL.path.hasPrefix(stagingDir.standardizedFileURL.path + "/"),
            "Rebuilt ZIP must be staged strictly under isolated staging root: \(finalURL.path)"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideSentinel.path))

        // Verify the rebuilt ZIP actually contains the updated resource bytes under bounded execution (B24-44).
        let zipRead = try runBoundedSubprocess(
            executable: "/usr/bin/unzip",
            arguments: ["-p", finalURL.path, "shot.png"],
            timeout: 15.0
        )
        XCTAssertFalse(zipRead.timedOut)
        XCTAssertFalse(zipRead.killedSurvivingDescendants)
        XCTAssertFalse(zipRead.unresolvedOwnership)
        XCTAssertEqual(zipRead.terminationStatus, 0, zipRead.stderrString)
        XCTAssertEqual(zipRead.stdoutString, "v2-MUTATED-SECRET")

        // Negative control (B7-37): if a referenced resource becomes unreadable/deleted before Continue,
        // re-preparation fails closed (attachmentURL/SHA cleared, ZERO POSTs).
        try FileManager.default.removeItem(at: img)
        controller.perform(NSSelectorFromString("openPage"))
        for _ in 0..<150 {
            if draft.attachmentURL == nil && draft.attachmentZipSHA256 == nil { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(R2AttachmentMockProtocol.currentPostCount(), 0, "Deleted/unreadable resource must never POST")
        XCTAssertNil(draft.attachmentURL, "Deleted/unreadable resource must clear attachmentURL rather than reusing stale ZIP")
        XCTAssertNil(draft.attachmentZipSHA256, "Deleted/unreadable resource must clear attachmentZipSHA256")
    }

    // MARK: - S1-02 / S2-03: Explicit sample selection replaces older full document and refreshes open panel

    @MainActor
    func testExplicitSampleSelectionReplacesOlderFullDocumentInRememberedDraftAndOpenWindow() async throws {
        let incident = ErrorIncident(kind: .math, source: .app)
        let fullDraft = IncidentDraft(incident)
        fullDraft.materialContext = FeedbackMaterialContext(
            document: "# Full Secret Document\nWith private lines\n",
            sample: "$x$",
            originalURL: nil,
            provenance: "captured-render-input",
            displayName: "secret.md",
            mode: "document"
        )
        fullDraft.shareAttachment = true

        // 1. Open report window with the full document first (and wait boundedly for initial ZIP staging).
        ErrorFeedback.showDraft(fullDraft, bringForward: false)
        defer {
            if let win = ErrorFeedback.windowForTesting(incidentID: incident.id)?.window {
                win.isReleasedWhenClosed = false
                win.close()
            }
        }
        let initialDeadline = Date(timeIntervalSinceNow: 5.0)
        while fullDraft.attachmentURL == nil && Date() < initialDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let initialZip = fullDraft.attachmentURL

        // 2. Now select ONLY the short sample in FeedbackMaterialWindow and hand off to review.
        let matWindow = FeedbackMaterialWindow(fullDraft)
        defer {
            if let win = matWindow.window {
                win.isReleasedWhenClosed = false
                win.close()
            }
        }
        matWindow.selectMode(0)
        matWindow.setEditorTextForTesting("$x+1$")
        matWindow.reportHandler = { handoff in
            ErrorFeedback.showDraft(handoff, bringForward: false)
        }
        matWindow.openPage()
        let sampleDeadline = Date(timeIntervalSinceNow: 5.0)
        while (fullDraft.attachmentURL == nil || fullDraft.attachmentURL == initialZip) && Date() < sampleDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // The remembered draft MUST now hold the explicit sample only, with public sharing reset!
        XCTAssertEqual(fullDraft.materialContext?.mode, "sample")
        XCTAssertEqual(fullDraft.materialContext?.document, "$x+1$")
        XCTAssertFalse(fullDraft.shareAttachment, "New material revision must reset prior public-sharing consent")

        let zip = try XCTUnwrap(fullDraft.attachmentURL)
        XCTAssertTrue(
            zip.standardizedFileURL.path.hasPrefix(isolation.attachmentStagingDirectory.standardizedFileURL.path + "/"),
            "Remembered draft ZIP must be staged strictly inside isolated staging root"
        )
        let unzip = try runBoundedSubprocess(
            executable: "/usr/bin/unzip",
            arguments: ["-Z1", zip.path],
            timeout: 15.0
        )
        XCTAssertFalse(unzip.timedOut)
        XCTAssertFalse(unzip.killedSurvivingDescendants)
        XCTAssertFalse(unzip.unresolvedOwnership)
        XCTAssertEqual(unzip.terminationStatus, 0, unzip.stderrString)
        let listing = unzip.stdoutString
        XCTAssertTrue(listing.contains("sample.md"))
        XCTAssertFalse(listing.contains("document.md"))
    }

    // MARK: - S2-04, S2-05, S2-06, S2-07, S2-08, S2-09, S2-27, S2-30, S2-31

    func testPruneExpiredPreservesLinkedCapabilitiesAndReceiptlessLegacyJobs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("r2-prune-\(UUID().uuidString)", isDirectory: true)
        FeedbackAttachmentJob.directoryOverride = root
        defer { FeedbackAttachmentJob.directoryOverride = nil; try? FileManager.default.removeItem(at: root) }

        func makeReceipt(expiresAt: Int, visibility: String) -> FeedbackAttachmentReceipt {
            let id = String(repeating: "a", count: 64)
            return FeedbackAttachmentReceipt(
                id: id,
                url: visibility == "public" ? URL(string: "https://t.xykong.cc/feedback/files/\(id).zip")! : nil,
                size: 16,
                sha256: String(repeating: "b", count: 64),
                delete_token: String(repeating: "c", count: 64),
                expires_at: expiresAt,
                visibility: visibility
            )
        }

        let now = Date()
        let oldExpiry = Int(now.addingTimeInterval(-86400).timeIntervalSince1970)

        // Linked public beyond old 7-day expiry -> MUST stay!
        let linkedPub = FeedbackAttachmentJob(
            incident: ErrorIncident(kind: .math, source: .app), notes: "", includeDiagnostics: true,
            document: "pub", displayName: "p.md", fingerprint: "fp1", key: String(repeating: "1", count: 64),
            receipt: makeReceipt(expiresAt: oldExpiry, visibility: "public"), sharePublic: true, linked: true, uploadState: .uploaded
        )
        try linkedPub.save()

        // Linked private beyond old 7-day expiry -> MUST stay!
        let linkedPriv = FeedbackAttachmentJob(
            incident: ErrorIncident(kind: .math, source: .app), notes: "", includeDiagnostics: true,
            document: "priv", displayName: "q.md", fingerprint: "fp2", key: String(repeating: "2", count: 64),
            receipt: makeReceipt(expiresAt: oldExpiry, visibility: "private"), sharePublic: false, linked: true, uploadState: .uploaded
        )
        try linkedPriv.save()

        // Unlinked expired -> MUST be pruned!
        let unlinkedExp = FeedbackAttachmentJob(
            incident: ErrorIncident(kind: .math, source: .app), notes: "", includeDiagnostics: true,
            document: "exp", displayName: "e.md", fingerprint: "fp3", key: String(repeating: "3", count: 64),
            receipt: makeReceipt(expiresAt: oldExpiry, visibility: "private"), sharePublic: false, linked: false, uploadState: .uploaded
        )
        try unlinkedExp.save()

        // Legacy receipt-less job (missing `uploadState`, > 10 days old) -> classified as `.uncertain` (S2-05), MUST stay!
        let legacyID = ErrorIncident(kind: .math, source: .app)
        let legacyFolder = root.appendingPathComponent(legacyID.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: legacyFolder, withIntermediateDirectories: true)
        let legacyJSON: [String: Any] = [
            "incident": try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyID)),
            "notes": "legacy",
            "includeDiagnostics": true,
            "document": "# Legacy Embedded Document\n",
            "displayName": "legacy.md",
            "fingerprint": "fp-legacy",
            "key": String(repeating: "4", count: 64),
            "created": now.addingTimeInterval(-10 * 86400).timeIntervalSinceReferenceDate,
        ]
        try JSONSerialization.data(withJSONObject: legacyJSON).write(to: legacyFolder.appendingPathComponent("job.json"))

        // S2-30: allMetadata() must NOT retain legacy embedded document strings in memory!
        let metas = FeedbackAttachmentJob.allMetadata()
        let legacyMeta = try XCTUnwrap(metas.first { $0.incident.id == legacyID.id })
        XCTAssertEqual(legacyMeta.document, "", "allMetadata must not materialize legacy embedded document text")
        XCTAssertEqual(legacyMeta.effectiveUploadState, .uncertain, "Receipt-less legacy job must be classified as .uncertain")

        FeedbackAttachmentJob.pruneExpired(now: now)
        XCTAssertNotNil(try FeedbackAttachmentJob.loadMetadataIfPresent(linkedPub.incident.id))
        XCTAssertNotNil(try FeedbackAttachmentJob.loadMetadataIfPresent(linkedPriv.incident.id))
        XCTAssertNil(try FeedbackAttachmentJob.loadMetadataIfPresent(unlinkedExp.incident.id))
        XCTAssertNotNil(try FeedbackAttachmentJob.loadMetadataIfPresent(legacyID.id))

        // S2-06: Metadata update on legacy job migrates embedded document to document.txt BEFORE rewriting job.json!
        let updated = try FeedbackAttachmentJob.updateMetadataCAS(incident: legacyID.id, expectedKey: legacyMeta.key) { job in
            job.opened = true
            return true
        }
        XCTAssertNotNil(updated)
        let reloadedLegacy = try FeedbackAttachmentJob.load(legacyID.id)
        XCTAssertEqual(reloadedLegacy.document, "# Legacy Embedded Document\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyFolder.appendingPathComponent("document.txt").path))
    }

    func testCorruptDocumentTextDoesNotBlockRevokeAndSingle404DoesNotFinalizeUncertainPOST() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("r2-revoke-\(UUID().uuidString)", isDirectory: true)
        FeedbackAttachmentJob.directoryOverride = root
        R2AttachmentMockProtocol.reset()
        defer {
            FeedbackAttachmentJob.directoryOverride = nil
            R2AttachmentMockProtocol.reset()
            try? FileManager.default.removeItem(at: root)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R2AttachmentMockProtocol.self]
        let client = FeedbackAttachmentClient(configuration: config)

        // 1. S2-07: Corrupt document.txt (invalid UTF-8) MUST NOT block Delete when receipt is intact!
        let receipt = FeedbackAttachmentReceipt(
            id: String(repeating: "a", count: 64),
            url: nil,
            size: 16,
            sha256: String(repeating: "b", count: 64),
            delete_token: String(repeating: "c", count: 64),
            expires_at: Int(Date().timeIntervalSince1970) + 604800,
            visibility: "private"
        )
        let job1 = FeedbackAttachmentJob(
            incident: ErrorIncident(kind: .math, source: .app), notes: "", includeDiagnostics: true,
            document: "good", displayName: "d.md", fingerprint: "fp", key: String(repeating: "5", count: 64),
            receipt: receipt, sharePublic: false, uploadState: .uploaded
        )
        try job1.save()
        // Corrupt document.txt with invalid UTF-8 bytes.
        try Data([0xFF, 0xFE, 0x80]).write(to: job1.documentFile)
        XCTAssertThrowsError(try FeedbackAttachmentJob.load(job1.incident.id))

        let outcome1 = try await FeedbackAttachmentCoordinator.shared.revoke(incident: job1.incident.id, client: client)
        XCTAssertEqual(outcome1, .serverRevoked)
        XCTAssertNil(try FeedbackAttachmentJob.loadMetadataIfPresent(job1.incident.id))

        // S2-09: Coordinator markOpened after deletion MUST NOT recreate the deleted job folder!
        await FeedbackAttachmentCoordinator.shared.markOpened(incident: job1.incident.id, expectedKey: job1.key)
        XCTAssertFalse(FileManager.default.fileExists(atPath: job1.folder.path))

        // 2. S2-08: Uncertain POST gets initial 404 -> returns .pendingConfirmation and preserves key;
        //    then delayed commit appears -> second Delete finds receipt and issues DELETE!
        let now = Date()
        let uncertainJob = FeedbackAttachmentJob(
            incident: ErrorIncident(kind: .math, source: .app), notes: "", includeDiagnostics: true,
            document: "u", displayName: "u.md", fingerprint: "fpu", key: String(repeating: "6", count: 64),
            receipt: nil, sharePublic: false, zipSHA256: receipt.sha256, zipSize: receipt.size,
            uploadState: .uncertain, lastAttemptAt: now
        )
        try uncertainJob.save()

        R2AttachmentMockProtocol.lookupMode = "404"
        let firstRevoke = try await FeedbackAttachmentCoordinator.shared.revoke(incident: uncertainJob.incident.id, client: client, now: { now })
        XCTAssertEqual(firstRevoke, .pendingConfirmation, "Single 404 miss on uncertain POST must keep key pending")
        XCTAssertNotNil(try FeedbackAttachmentJob.loadMetadataIfPresent(uncertainJob.incident.id))

        // Delayed server commit finishes:
        R2AttachmentMockProtocol.storedReceipt = receipt
        R2AttachmentMockProtocol.lookupMode = "receipt"
        let secondRevoke = try await FeedbackAttachmentCoordinator.shared.revoke(incident: uncertainJob.incident.id, client: client, now: { now.addingTimeInterval(10) })
        XCTAssertEqual(secondRevoke, .serverRevoked)
        XCTAssertTrue(R2AttachmentMockProtocol.events.contains { $0.hasPrefix("DELETE /feedback/objects/") })
        XCTAssertNil(try FeedbackAttachmentJob.loadMetadataIfPresent(uncertainJob.incident.id))
    }

    func testOversizedStreamingJSONResponseAbortedBeforeBufferingAndMaxRevisionRejected() async throws {
        R2AttachmentMockProtocol.reset()
        defer { R2AttachmentMockProtocol.reset() }
        R2AttachmentMockProtocol.lookupMode = "oversize"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R2AttachmentMockProtocol.self]
        let client = FeedbackAttachmentClient(configuration: config)

        do {
            _ = try await client.lookup(size: 16, sha256: String(repeating: "a", count: 64), key: String(repeating: "b", count: 64))
            XCTFail("Oversized chunked JSON response must be rejected")
        } catch let err as FeedbackAttachmentError {
            XCTAssertEqual(err, .tooLarge)
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            // Cancelled task error is expected when the streaming delegate cancels mid-stream upon exceeding 64 KiB (B9-64).
        } catch {
            XCTFail("Expected FeedbackAttachmentError.tooLarge or URLError.cancelled, got unrelated error: \(error)")
        }
        let servedChunks = R2AttachmentMockProtocol.currentOversizeChunksServed()
        XCTAssertGreaterThanOrEqual(servedChunks, 3, "Stub must have streamed over-limit chunks (> 64 KiB) to prove cap triggered")

        // S2-31: Int.max revision in JSON must throw on decode instead of trapping on increment.
        let incident = ErrorIncident(kind: .math, source: .app)
        let badJSON: [String: Any] = [
            "incident": try JSONSerialization.jsonObject(with: JSONEncoder().encode(incident)),
            "notes": "", "includeDiagnostics": true, "displayName": "a.md",
            "fingerprint": "fp", "key": String(repeating: "7", count: 64),
            "revision": Int.max,
        ]
        let badData = try JSONSerialization.data(withJSONObject: badJSON)
        XCTAssertThrowsError(try JSONDecoder().decode(FeedbackAttachmentJob.self, from: badData))
    }

    // MARK: - S2-11: Linear FeedbackReproduction reference extraction & single-pass line slicing

    func testFeedbackReproductionReferencesAreLinearOnAdversarialInput() {
        let adversarial = String(repeating: "![unclosed ", count: 3000) + "\n" + String(repeating: "<img alt='x' ", count: 3000) + "\n![ok](real.png)"
        let start = CFAbsoluteTimeGetCurrent()
        let refs = FeedbackReproduction.references(adversarial)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(refs, ["real.png"])
        XCTAssertLessThan(elapsed, 0.5)
    }

    // MARK: - S2-12: Large GitHub Issue bodies compacted cleanly below 8 MiB

    func testFollowUpStateStripsLargeIssueBodiesBelow8MiB() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-issues-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("followup.json")

        var state = FeedbackFollowUpState()
        let hugeBody = String(repeating: "X", count: 65_000)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 1...150 {
            let id = UUID()
            state.register(incident: id, date: baseDate)
            let issue = FeedbackIssue(number: i, title: "Issue #\(i)", body: "Incident: \(id.uuidString)\n" + hugeBody, author: "rep", createdAt: baseDate)
            try state.associate(incident: id, candidates: [issue])
        }
        // 150 * 65 KiB would be ~9.75 MiB if bodies were retained!
        try state.save(to: file)
        let diskBytes = try Data(contentsOf: file).count
        XCTAssertLessThanOrEqual(diskBytes, FeedbackFollowUpState.maxEncodedBytes)
        let reloaded = try FeedbackFollowUpState.load(from: file)
        XCTAssertEqual(reloaded.reports.count, 150)
        XCTAssertTrue(reloaded.reports.allSatisfy { $0.issue?.body.isEmpty == true })
    }

    // MARK: - S1-09, S1-10, S1-11: Material window race guards & sample preservation

    @MainActor
    func testMaterialWindowGuardsLateResourceValidationPreservesSampleEditsAndInvalidatesZIPOnEdits() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-mat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let doc = dir.appendingPathComponent("doc.md")
        let img = dir.appendingPathComponent("a.png")
        try "![a](a.png)".write(to: doc, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)

        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: "original sample", originalURL: nil, provenance: "test", mode: "sample")
        let win = FeedbackMaterialWindow(draft)
        defer { win.window?.close() }

        // S1-10: Edit sample then directly choose a document -> switching back to sample preserves the edit!
        win.setEditorTextForTesting("redacted sample")
        win.applyChosenDocument(doc)
        XCTAssertEqual(win.sampleTextForTesting, "redacted sample")

        // S1-09: Start slow resource validation, click Remove Resources before it completes -> removed state wins!
        let entered = expectation(description: "validator entered")
        let release = DispatchSemaphore(value: 0)
        let completed = expectation(description: "validator finished")
        win.applyResourceSelectionAsync([img], validator: { _, _, _, _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 2)
            return true
        }, completion: { _ in completed.fulfill() })

        await fulfillment(of: [entered], timeout: 2)
        win.removeResources()
        release.signal()
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertTrue(win.currentResourcesForTesting.isEmpty, "Late validation must not restore removed resources")

        // S1-11: Switching mode during ZIP write invalidates packageURL!
        let pkg = try FeedbackReproduction.prepare(source: "![a](a.png)", mode: "document", diagnostics: "", incident: draft.incident.id)
        let slowStub = dir.appendingPathComponent("slow-zip.sh")
        try "#!/bin/sh\nsleep 2\n".write(to: slowStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowStub.path)
        win.compressorURL = slowStub
        let zipDone = expectation(description: "zip cancelled on mode switch")
        win.writePackageAsync(to: dir.appendingPathComponent("out.zip"), package: pkg) { _ in zipDone.fulfill() }
        win.selectMode(0)
        await fulfillment(of: [zipDone], timeout: 3)
        XCTAssertNil(win.packageURL)
    }

    // MARK: - S1-14, S1-21, S1-23: History clear failure, idempotent enable, general feedback kind

    @MainActor
    func testSettingsHistoryClearReturnsFalseOnUnwritablePathAndGeneralDraftPreservesCustomDiagnostics() throws {
        // S1-14: Pass a directory path as fileURL so writeAtomic fails -> clear() returns false!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-hist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsHistoryStore(fileURL: dir)
        XCTAssertFalse(store.clear(settings: [:]))

        // S1-23: GeneralFeedbackDraftStore uses `.general` (never fictitious `.renderer`) and preserves edited diagnostics.
        let general = GeneralFeedbackDraftStore()
        XCTAssertEqual(general.trackingIncident.kind, .general)
        general.notes = "Window layout bug"
        general.diagnostics = "EDITED-DIAG-MARKER"
        let matDraft = general.makeMaterialDraft()
        XCTAssertEqual(matDraft.incident.kind, .general)
        XCTAssertTrue(matDraft.report.contains("EDITED-DIAG-MARKER"))
        XCTAssertFalse(matDraft.report.contains("Operation: renderer"))
        let url = matDraft.incident.feedbackURL(includeDiagnostics: true, notes: matDraft.notes, customDiagnostics: matDraft.customDiagnostics)
        XCTAssertTrue(url.absoluteString.contains("EDITED-DIAG-MARKER"))
        XCTAssertFalse(url.absoluteString.contains("renderer"))
    }

    @MainActor
    func testRedundantEnableTrueWhileRefreshSuspendedDoesNotDeadlockFutureRefreshes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-enable-\(UUID().uuidString)", isDirectory: true)
        R2SuspendGitHubProtocol.reset()
        defer {
            R2SuspendGitHubProtocol.reset()
            try? FileManager.default.removeItem(at: dir)
        }

        let suite = "Round2FeedbackConsentTests.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        isolatedDefaults.set(true, forKey: "feedback.followReplies")

        let file = dir.appendingPathComponent("state.json")
        var state = FeedbackFollowUpState()
        state.register(incident: UUID(), date: Date())
        try state.save(to: file)

        let sem = DispatchSemaphore(value: 0)
        let hit = expectation(description: "first fetch started")
        R2SuspendGitHubProtocol.sem = sem
        R2SuspendGitHubProtocol.firstHit = hit

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R2SuspendGitHubProtocol.self]
        let controller = FeedbackFollowUpController(
            file: file,
            session: URLSession(configuration: config),
            defaults: isolatedDefaults,
            attachmentJobsProvider: { [] }
        )
        controller.refresh(force: true)
        await fulfillment(of: [hit], timeout: 2)

        // Redundant enable(true) while first refresh is suspended MUST NOT orphan syncing = true!
        controller.enable(true)
        sem.signal()
        try await Task.sleep(nanoseconds: 150_000_000)

        // Next forced Check Now MUST execute a second request!
        let before = R2SuspendGitHubProtocol.requestCount
        controller.refresh(force: true)
        for _ in 0..<50 {
            if R2SuspendGitHubProtocol.requestCount > before { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThan(R2SuspendGitHubProtocol.requestCount, before, "Redundant enable(true) must not leave syncing stuck")
    }
}
