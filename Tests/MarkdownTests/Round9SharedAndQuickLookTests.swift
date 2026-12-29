import AppKit
import Foundation
import WebKit
import XCTest

/// Deterministic mock URLProtocol for Round 9 attachment/upload tests so no XCTest ever contacts live endpoints.
private final class R9AttachmentURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var lookupStatus = 404
    static var uploadStatus = 200
    static var deleteStatus = 204
    static var onUploadStart: (() -> Void)?
    static var uploadGate: DispatchSemaphore?
    static var receivedURLs: [URL] = []

    static func reset() {
        lock.lock()
        lookupStatus = 404
        uploadStatus = 200
        deleteStatus = 204
        onUploadStart = nil
        uploadGate = nil
        receivedURLs = []
        lock.unlock()
    }

    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        Self.receivedURLs.append(url)
        let lookup = Self.lookupStatus
        let upload = Self.uploadStatus
        let del = Self.deleteStatus
        let hook = Self.onUploadStart
        let gate = Self.uploadGate
        Self.lock.unlock()

        let method = (request.httpMethod ?? "GET").uppercased()
        if method == "POST" && url.path.hasSuffix("/uploads") {
            let reqSHA = request.value(forHTTPHeaderField: "X-Content-SHA256") ?? String(repeating: "a", count: 64)
            var bodyBytes = request.httpBody ?? Data()
            if bodyBytes.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    bodyBytes.append(buf, count: n)
                }
            }
            let reqSize = bodyBytes.count > 0 ? bodyBytes.count : (Int(request.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 128)
            DispatchQueue.global(qos: .userInitiated).async {
                hook?()
                if let gate {
                    _ = gate.wait(timeout: .now() + 5)
                }
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let body: Data
                if upload == 200 {
                    let idHex = String(repeating: "1", count: 64)
                    let delHex = String(repeating: "2", count: 64)
                    let json: [String: Any] = [
                        "id": idHex,
                        "size": reqSize,
                        "sha256": reqSHA,
                        "delete_token": delHex,
                        "expires_at": Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
                        "visibility": "private",
                        "schema_version": 2,
                    ]
                    body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                } else {
                    body = Data()
                }
                let resp = HTTPURLResponse(url: url, statusCode: upload, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            }
        } else if method == "DELETE" {
            let resp = HTTPURLResponse(url: url, statusCode: del, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            let resp = HTTPURLResponse(url: url, statusCode: lookup, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

/// Mock `DocumentOpening` controller for `UpdateRestorationManager` tests (Q9-25).
private final class R9MockDocumentController: DocumentOpening {
    var openedURLs: [URL] = []
    var openPanelCount = 0

    func openDocument(withContentsOf url: URL, display displayDocument: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
        openedURLs.append(url)
        completionHandler(nil, false, nil)
    }

    func openDocument(_ sender: Any?) {
        openPanelCount += 1
    }
}

/// Test double for `WKURLSchemeTask` supporting synchronous `stop` callbacks inside `didReceive(response)` / `didReceive(data)`.
private final class R9MockSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var responseCount = 0
    var dataCount = 0
    var finishCount = 0
    var failCount = 0
    var onResponse: (() -> Void)?
    var onData: (() -> Void)?

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    func didReceive(_ response: URLResponse) {
        responseCount += 1
        onResponse?()
    }

    func didReceive(_ data: Data) {
        dataCount += 1
        onData?()
    }

    func didFinish() {
        finishCount += 1
    }

    func didFailWithError(_ error: Error) {
        failCount += 1
    }
}

/// Regression tests for Round 9 Wave R9-2 (Quick Look Extension & Shared Core: Q9-01..Q9-26).
final class Round9SharedAndQuickLookTests: XCTestCase {
    private var iso: TestEnvironmentIsolationGuard!
    private var savedQLPrefProvider: (() -> AppearancePreference)!
    private var savedQLLocBootstrapper: ((String) -> Void)!
    private var savedAlertPresenter: ((ErrorIncident, String?, String?, (() -> Void)?) -> Void)?
    private var savedCopyWriter: ((String) -> Bool)?

    override func setUpWithError() throws {
        try super.setUpWithError()
        iso = try TestEnvironmentIsolationGuard(label: "r9-ql")
        R9AttachmentURLProtocol.reset()
        savedQLPrefProvider = PreviewViewController.defaultAppearancePreferencesProvider
        savedQLLocBootstrapper = PreviewViewController.localizationBootstrapper
        savedAlertPresenter = ErrorFeedback.alertPresenterForTesting
        savedCopyWriter = IncidentNotice.copyReportWriter
        let isolatedPref = iso.preference
        PreviewViewController.defaultAppearancePreferencesProvider = { isolatedPref }
        PreviewViewController.localizationBootstrapper = { _ in }
        ErrorFeedback.clearHistory()
    }

    override func tearDown() {
        ErrorFeedback.clearHistory()
        ErrorFeedback.beforeHandoffConsumeForTesting = nil
        IncidentReportWindow.onPersistedJobReadForTesting = nil
        ErrorFeedback.alertPresenterForTesting = savedAlertPresenter
        IncidentNotice.copyReportWriter = savedCopyWriter
        PreviewViewController.defaultAppearancePreferencesProvider = savedQLPrefProvider
        PreviewViewController.localizationBootstrapper = savedQLLocBootstrapper
        R9AttachmentURLProtocol.reset()
        iso?.tearDown()
        iso = nil
        super.tearDown()
    }

    private func makeMockAttachmentClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R9AttachmentURLProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIssue(_ number: Int, title: String? = nil, createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> FeedbackIssue {
        FeedbackIssue(
            number: number,
            title: title ?? "Issue #\(number)",
            body: "",
            author: "reporter",
            createdAt: createdAt
        )
    }

    private func makeReply(id: Int64, body: String, createdAt: Date = Date(timeIntervalSince1970: 1_700_000_100)) -> FeedbackReply {
        FeedbackReply(id: id, author: "maintainer", body: body, createdAt: createdAt, updatedAt: nil)
    }

    private func preparePersistedJob(for draft: IncidentDraft) throws -> FeedbackAttachmentJob {
        let zipURL = try draft.prepareDocumentAttachment()
        let sha = try XCTUnwrap(draft.attachmentZipSHA256)
        return try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: sha)
    }

    // MARK: - Q9-01 (P1): Resolving stale feedback conflict against untouched disk state

    func testQ9_01_StaleOppositeConflictResolutionIsRejectedAndPreservesDiskUnreadReplies() throws {
        let incidentID = UUID()
        let issue10 = makeIssue(10)
        let issue20 = makeIssue(20)
        let issue30 = makeIssue(30)
        let unreadReply = makeReply(id: 1001, body: "Important unread reply on #10")

        // Disk state after instance A already kept #10 (clearing conflict #20) and received an unread reply on #10.
        var diskAfterA = FeedbackFollowUpState()
        diskAfterA.register(incident: incidentID, date: Date())
        try diskAfterA.associate(incident: incidentID, candidates: [issue10], manual: true)
        diskAfterA.merge(number: 10, replies: [unreadReply])

        let expectChoose20 = FeedbackConflictResolution(
            expectedPrimaryIssueNumber: 10,
            expectedConflictingIssueNumber: 20,
            chosenIssueNumber: 20
        )

        // Instance B had stale view (#10 vs #20) and locally chose #20.
        var staleB = FeedbackFollowUpState()
        staleB.register(incident: incidentID, date: Date())
        try staleB.associate(incident: incidentID, candidates: [issue20], manual: true)

        do {
            var working = diskAfterA
            try working.mergeAtomicDelta(
                from: staleB,
                loadedFromDisk: [incidentID],
                untracked: [],
                conflictResolutions: [incidentID: expectChoose20],
                clearedUnlinkedConflicts: [:]
            )
            XCTFail("Stale opposite choice (#20 after disk already kept #10) must throw conflictChanged")
        } catch let FeedbackStateError.conflictChanged(conflictID, latestDisk) {
            XCTAssertEqual(conflictID, incidentID)
            let diskReport = try XCTUnwrap(latestDisk.reports.first(where: { $0.incident == incidentID }))
            XCTAssertEqual(diskReport.issue?.number, 10)
            XCTAssertNil(diskReport.conflictingIssue)
            XCTAssertEqual(diskReport.replies.map(\.id), [1001], "Unread reply on #10 must survive intact")
        }

        // Reverse save order: disk already resolved to #20 while instance A tries to keep #10.
        var diskAfterB = FeedbackFollowUpState()
        diskAfterB.register(incident: incidentID, date: Date())
        try diskAfterB.associate(incident: incidentID, candidates: [issue20], manual: true)
        diskAfterB.merge(number: 20, replies: [makeReply(id: 2002, body: "Reply on #20")])

        var staleA = FeedbackFollowUpState()
        staleA.register(incident: incidentID, date: Date())
        try staleA.associate(incident: incidentID, candidates: [issue10], manual: true)
        let expectKeep10 = FeedbackConflictResolution(
            expectedPrimaryIssueNumber: 10,
            expectedConflictingIssueNumber: 20,
            chosenIssueNumber: 10
        )
        do {
            var working = diskAfterB
            try working.mergeAtomicDelta(
                from: staleA,
                loadedFromDisk: [incidentID],
                untracked: [],
                conflictResolutions: [incidentID: expectKeep10],
                clearedUnlinkedConflicts: [:]
            )
            XCTFail("Stale keep-#10 after disk chose #20 must throw conflictChanged")
        } catch let FeedbackStateError.conflictChanged(conflictID, latestDisk) {
            XCTAssertEqual(conflictID, incidentID)
            XCTAssertEqual(latestDisk.reports.first?.issue?.number, 20)
            XCTAssertEqual(latestDisk.reports.first?.replies.map(\.id), [2002])
        }

        // Disk having a NEW conflict (#10 vs #30) when B tries to resolve old (#10 vs #20).
        var session30 = FeedbackFollowUpState()
        session30.register(incident: incidentID, date: Date())
        try session30.associate(incident: incidentID, candidates: [issue30], manual: true)
        var diskWith30 = session30
        diskWith30.mergeRecoveredDiskHistory(diskAfterA)
        XCTAssertEqual(diskWith30.reports.first?.issue?.number, 10)
        XCTAssertEqual(diskWith30.reports.first?.conflictingIssue?.number, 30)
        do {
            var working = diskWith30
            try working.mergeAtomicDelta(
                from: staleB,
                loadedFromDisk: [incidentID],
                untracked: [],
                conflictResolutions: [incidentID: expectChoose20],
                clearedUnlinkedConflicts: [:]
            )
            XCTFail("Stale (#10 vs #20) must not overwrite newer (#10 vs #30) conflict")
        } catch let FeedbackStateError.conflictChanged(conflictID, latestDisk) {
            XCTAssertEqual(conflictID, incidentID)
            XCTAssertEqual(latestDisk.reports.first?.conflictingIssue?.number, 30)
        }
    }

    // MARK: - Q9-02 & Q9-17: Notes edit invalidates restored ZIP check + persisted job reads stay off main

    @MainActor
    func testQ9_02_and_Q9_17_NotesEditInvalidatesRestoredZipAndPersistedReadsRunOffMain() throws {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let docURL = iso.rootDirectory.appendingPathComponent("note-test.md")
        try "# Note Test\n".write(to: docURL, atomically: true, encoding: .utf8)

        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = true
        draft.notes = "Notes A"
        draft.materialContext = FeedbackMaterialContext.captured(document: "# Note Test\n", url: docURL, first: nil, last: nil)
        draft.includeDocument = true

        // Prepare and persist an initial job with Notes A.
        let initialJob = try preparePersistedJob(for: draft)
        XCTAssertTrue(FileManager.default.fileExists(atPath: initialJob.zip.path))

        // Reopen with Notes A and monitor whether persisted reads run off main (Q9-17).
        let reopenDraft = initialJob.draft()
        let readLock = NSLock()
        var persistedReadMainFlags: [Bool] = []
        IncidentReportWindow.onPersistedJobReadForTesting = { onMain in
            readLock.lock()
            persistedReadMainFlags.append(onMain)
            readLock.unlock()
        }

        let panel = IncidentReportWindow(draft: reopenDraft)
        panel.attachmentClient = { self.makeMockAttachmentClient() }
        panel.window?.isReleasedWhenClosed = false
        defer { panel.close() }

        XCTAssertTrue(waitUntil(timeout: 5.0) { !panel.isPreparingForTesting })
        panel.simulateNotesEditForTesting("Notes B")
        // Trigger rebuild preparation via Continue -> must read persisted candidate off main and rebuild with Notes B!
        panel.triggerContinueForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { !panel.isPreparingForTesting })

        readLock.lock()
        let flags = persistedReadMainFlags
        readLock.unlock()
        XCTAssertFalse(flags.isEmpty, "Expected persisted job verification to run")
        XCTAssertTrue(flags.allSatisfy { !$0 }, "Persisted job load/ZIP verification must never run on main thread (Q9-17)")

        // Verify the rebuilt temporary ZIP contains Notes B, and FeedbackAttachmentJob.prepare refuses
        // to silently reuse the Notes A persisted ZIP when notes changed to Notes B (Q9-02).
        let builtZip = try XCTUnwrap(reopenDraft.attachmentURL)
        XCTAssertNotEqual(reopenDraft.attachmentZipSHA256, initialJob.zipSHA256)
        let unzipDir = iso.rootDirectory.appendingPathComponent("unzip-q9-02")
        try FileManager.default.createDirectory(at: unzipDir, withIntermediateDirectories: true)
        let dittoRes = try runBoundedSubprocess(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", builtZip.path, unzipDir.path],
            timeout: 15.0
        )
        XCTAssertFalse(dittoRes.timedOut)
        XCTAssertFalse(dittoRes.killedSurvivingDescendants)
        XCTAssertFalse(dittoRes.unresolvedOwnership)
        XCTAssertEqual(dittoRes.terminationStatus, 0, dittoRes.stderrString)
        let diagText = try String(contentsOf: unzipDir.appendingPathComponent("diagnostics.txt"), encoding: .utf8)
        XCTAssertTrue(diagText.contains("Notes B"), "Archived diagnostics.txt must match edited Notes B")

        XCTAssertThrowsError(try FeedbackAttachmentJob.prepare(reopenDraft, zip: builtZip, expectedZipSHA256: reopenDraft.attachmentZipSHA256)) { error in
            XCTAssertEqual(error as? FeedbackAttachmentError, .existingJobConflict, "Journal reuse must reject mismatched notes when diagnostics are included")
        }
    }

    // MARK: - Q9-03: Delayed file picker result cannot overwrite newer materials handoff

    @MainActor
    func testQ9_03_DelayedChooserResultCannotOverwriteNewerMaterialsHandoff() throws {
        let docA = iso.rootDirectory.appendingPathComponent("docA.md")
        let docB = iso.rootDirectory.appendingPathComponent("docB.md")
        try "# Document A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# Document B\n".write(to: docB, atomically: true, encoding: .utf8)

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext.captured(document: "# Initial\n", url: nil, first: nil, last: nil)
        draft.includeDocument = true

        let panel = IncidentReportWindow(draft: draft)
        panel.attachmentClient = { self.makeMockAttachmentClient() }
        panel.window?.isReleasedWhenClosed = false
        defer { panel.close() }

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        panel.documentReaderForTesting = { _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
            return FeedbackReproduction.Snapshot(source: "# Document A\n")
        }

        // Start delayed chooser for A.
        panel.applyChosenDocumentAsyncForTesting(docA)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(panel.isReplacingDocumentForTesting)

        // While A is in flight, materials window sends newer sample B and refreshes the panel.
        draft.materialContext = FeedbackMaterialContext(
            document: "# Document B\n",
            sample: "# Document B\n",
            originalURL: docB,
            provenance: "user-sample",
            displayName: "docB.md",
            startLineOffset: 0,
            mode: "sample"
        )
        draft.materialRevision &+= 1
        panel.refreshFromDraft(invalidateConsent: true, failed: false)
        XCTAssertFalse(panel.isReplacingDocumentForTesting, "Newer material revision must retire stale chooser token")

        // Release delayed A -> must NOT overwrite B!
        release.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { !panel.isPreparingForTesting })
        XCTAssertEqual(draft.materialContext?.document, "# Document B\n")
        XCTAssertEqual(draft.materialContext?.displayName, "docB.md")

        // Also test delayed failure of A cannot clear B.
        let enteredFail = DispatchSemaphore(value: 0)
        let releaseFail = DispatchSemaphore(value: 0)
        panel.documentReaderForTesting = { _ in
            enteredFail.signal()
            _ = releaseFail.wait(timeout: .now() + 5)
            throw CocoaError(.fileReadNoSuchFile)
        }
        panel.applyChosenDocumentAsyncForTesting(docA)
        XCTAssertEqual(enteredFail.wait(timeout: .now() + 5), .success)
        draft.materialContext = FeedbackMaterialContext(
            document: "# Document B2\n",
            sample: "# Document B2\n",
            originalURL: docB,
            provenance: "user-sample",
            displayName: "docB2.md",
            startLineOffset: 0,
            mode: "sample"
        )
        draft.materialRevision &+= 1
        panel.refreshFromDraft(invalidateConsent: true, failed: false)
        releaseFail.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { !panel.isPreparingForTesting })
        XCTAssertEqual(draft.materialContext?.document, "# Document B2\n")
    }

    // MARK: - Q9-04: Late upload receipt preserves concurrent pending deletion

    func testQ9_04_LateUploadReceiptPreservesPendingDeletionAndAllowsFollowUpRevoke() async throws {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let docURL = iso.rootDirectory.appendingPathComponent("upload-del.md")
        try "# Upload Del\n".write(to: docURL, atomically: true, encoding: .utf8)

        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext.captured(document: "# Upload Del\n", url: docURL, first: nil, last: nil)
        draft.includeDocument = true
        let job = try preparePersistedJob(for: draft)

        let uploadEntered = DispatchSemaphore(value: 0)
        let uploadRelease = DispatchSemaphore(value: 0)
        R9AttachmentURLProtocol.onUploadStart = { uploadEntered.signal() }
        R9AttachmentURLProtocol.uploadGate = uploadRelease
        R9AttachmentURLProtocol.lookupStatus = 404
        R9AttachmentURLProtocol.uploadStatus = 200
        R9AttachmentURLProtocol.deleteStatus = 204

        // Two distinct coordinator instances simulate two independent app processes sharing one journal.
        let coordA = FeedbackAttachmentCoordinator()
        let coordB = FeedbackAttachmentCoordinator()
        let clientA = makeMockAttachmentClient()
        let clientB = makeMockAttachmentClient()

        let uploadTask = Task { () -> Result<FeedbackAttachmentReceipt, Error> in
            do {
                let r = try await coordA.upload(
                    incident: incident.id,
                    expectedKey: job.key,
                    expectedSHA256: job.zipSHA256 ?? "",
                    sharePublic: false,
                    client: clientA
                )
                return .success(r)
            } catch {
                return .failure(error)
            }
        }
        XCTAssertEqual(uploadEntered.wait(timeout: .now() + 5), .success)

        // Concurrently, process B requests deletion while server lookup still returns 404 -> pendingConfirmation!
        let delOutcome = try await coordB.revoke(incident: incident.id, expectedKey: job.key, client: clientB)
        XCTAssertEqual(delOutcome, .pendingConfirmation)

        // Release A's late upload receipt!
        uploadRelease.signal()
        let uploadResult = await uploadTask.value
        if case .failure(let error) = uploadResult {
            XCTAssertEqual(error as? FeedbackAttachmentError, .busy, "Late upload colliding with concurrent deletion must throw busy")
        } else {
            XCTFail("Late upload receipt must not silently report clean .uploaded over a concurrent deletion request")
        }

        // Verify persisted journal preserved BOTH pending deletion AND the saved receipt!
        let afterLateReceipt = try XCTUnwrap(FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        XCTAssertNotNil(afterLateReceipt.uncertainDeletionRequestedAt)
        XCTAssertEqual(afterLateReceipt.effectiveUploadState, .uncertain)
        XCTAssertEqual(afterLateReceipt.receipt?.id, String(repeating: "1", count: 64))

        // Follow-up revoke now deletes cleanly on server using the retained receipt!
        let finalRevoke = try await coordB.revoke(incident: incident.id, expectedKey: job.key, client: clientB)
        XCTAssertEqual(finalRevoke, .serverRevoked)
    }

    // MARK: - Q9-05: Queued diagram save cancelled on scope rotation does not overwrite file

    @MainActor
    func testQ9_05_QueuedDiagramSaveCancelledOnScopeSwitchDoesNotWrite() throws {
        let bridge = DiagramExportBridge()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let file1 = iso.rootDirectory.appendingPathComponent("d1.svg")
        let file2 = iso.rootDirectory.appendingPathComponent("d2.svg")
        try "OLD-2".write(to: file2, atomically: true, encoding: .utf8)

        let firstWriteEntered = DispatchSemaphore(value: 0)
        let releaseFirstWrite = DispatchSemaphore(value: 0)
        let writeLock = NSLock()
        var writtenURLs: [URL] = []
        bridge.fileWriter = { data, url in
            writeLock.lock()
            writtenURLs.append(url)
            let isFirst = (url == file1)
            writeLock.unlock()
            if isFirst {
                firstWriteEntered.signal()
                _ = releaseFirstWrite.wait(timeout: .now() + 5)
            }
            try data.write(to: url, options: .atomic)
        }

        let destQueue = [file1, file2]
        var destIdx = 0
        bridge.saveDestinationProviderForTesting = { _ in
            defer { destIdx += 1 }
            return destQueue[destIdx]
        }

        var replies: [(id: String, status: String)] = []
        bridge.replyObserver = { id, _, status in
            replies.append((id, status))
        }

        let scope1 = UUID().uuidString
        var scopeCurrent = true
        let validSVG = #"<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100" viewBox="0 0 100 100"><rect width="10" height="10"/></svg>"#
        let req1 = try XCTUnwrap(DiagramExportRequest.decode([
            "id": "1",
            "generation": scope1,
            "action": "svg",
            "svg": validSVG,
        ], generation: scope1))
        let req2 = try XCTUnwrap(DiagramExportRequest.decode([
            "id": "2",
            "generation": scope1,
            "action": "svg",
            "svg": validSVG,
        ], generation: scope1))

        bridge.handleRequest(req1, webView: webView, generation: scope1, fileURL: nil, quickLook: false, isCurrent: { scopeCurrent }, reload: {})
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            writeLock.lock()
            let entered = writtenURLs.contains(file1)
            writeLock.unlock()
            return entered
        })

        // Queue second SVG save while first is paused inside fileWriter, then switch documents (`cancelAll`).
        bridge.handleRequest(req2, webView: webView, generation: scope1, fileURL: nil, quickLook: false, isCurrent: { scopeCurrent }, reload: {})
        scopeCurrent = false
        bridge.cancelAll()
        releaseFirstWrite.signal()

        XCTAssertTrue(waitUntil(timeout: 5.0) {
            replies.filter { $0.status != "acknowledged" }.count == 2
        })
        let terminalReplies = replies.filter { $0.status != "acknowledged" }
        writeLock.lock()
        let executed = writtenURLs
        writeLock.unlock()
        XCTAssertEqual(executed, [file1], "Second queued write must be cancelled before executing writer")
        XCTAssertEqual(try String(contentsOf: file2, encoding: .utf8), "OLD-2", "Cancelled second write must not overwrite destination")
        XCTAssertEqual(terminalReplies.first(where: { $0.id == "1" })?.status, "saved", "Already-committed first write must report truthful saved status")
        XCTAssertEqual(terminalReplies.first(where: { $0.id == "2" })?.status, "cancelled")
    }

    // MARK: - Q9-06: Preference migration and concurrent flush never deadlock

    func testQ9_06_ConcurrentMigrationAndFlushFinishWithoutDeadlockAndPreserveDirtyValues() throws {
        let plist = iso.rootDirectory.appendingPathComponent("prefs-q9-06.plist")
        let store = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        let suiteName = "com.xykong.flux-markdown.test.r9-mig-\(UUID().uuidString)"
        let legacy = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { legacy.removePersistentDomain(forName: suiteName) }
        legacy.set("de", forKey: "uiLanguage")
        legacy.set("github", forKey: "codeHighlightTheme")

        let flushEntered = DispatchSemaphore(value: 0)
        let flushRelease = DispatchSemaphore(value: 0)
        let migDone = expectation(description: "migration finished")
        let flushDone = expectation(description: "flush finished")
        var callbackWasCalled = false

        store.beforeDiskReadInSynchronize = {
            flushEntered.signal()
            _ = flushRelease.wait(timeout: .now() + 5)
        }

        store.set("nord", forKey: "codeHighlightTheme")
        DispatchQueue.global().async {
            _ = store.synchronize()
            flushDone.fulfill()
        }
        XCTAssertEqual(flushEntered.wait(timeout: .now() + 5), .success)

        DispatchQueue.global().async {
            store.migrateFromAppGroupIfNeeded(
                legacyDefaults: legacy,
                onMigration: { _, _ in callbackWasCalled = true }
            )
            migDone.fulfill()
        }

        flushRelease.signal()
        wait(for: [flushDone, migDone], timeout: 5.0)
        XCTAssertTrue(callbackWasCalled)
        XCTAssertEqual(store.string(forKey: "uiLanguage"), "de")
        XCTAssertEqual(store.string(forKey: "codeHighlightTheme"), "nord", "Newer dirty value must not be clobbered by migration")
    }

    // MARK: - Q9-07: Transient startup read failure preserves pre-existing incident history

    func testQ9_07_TransientStartupUnreadableHistorySurvivesNewEvent() throws {
        let histURL = iso.rootDirectory.appendingPathComponent("incidents-q9-07.json")
        let store1 = ErrorIncidentStore(fileURL: histURL)
        let oldIncident = ErrorIncident(kind: .renderer, source: .app)
        store1.record(oldIncident)
        XCTAssertEqual(store1.incidents.map(\.id), [oldIncident.id])

        // Make history temporarily unreadable at startup.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: histURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: histURL.path) }

        let store2 = ErrorIncidentStore(fileURL: histURL)
        XCTAssertTrue(store2.unavailable)
        let duringOutage = ErrorIncident(kind: .fileRead, source: .app)
        store2.record(duringOutage)

        // Restore read permissions and record another new event -> oldIncident MUST survive!
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: histURL.path)
        let afterRestore = ErrorIncident(kind: .mermaid, source: .app)
        store2.record(afterRestore)

        XCTAssertFalse(store2.unavailable)
        let survivingIDs = Set(store2.incidents.map(\.id))
        XCTAssertTrue(survivingIDs.contains(oldIncident.id), "Pre-existing incident must be recovered and merged instead of overwritten")
        XCTAssertTrue(survivingIDs.contains(duringOutage.id))
        XCTAssertTrue(survivingIDs.contains(afterRestore.id))
    }

    // MARK: - Q9-08: Switching from followed tail to Source restores head position saving

    @MainActor
    func testQ9_08_SwitchingFromFollowedTailToSourceCommitsZeroOffsetAndReenablesPositionSaving() throws {
        let file = iso.rootDirectory.appendingPathComponent("tail-to-source.md")
        try "# Head\n\nBody\n".write(to: file, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.viewDidLoad()
        controller.currentURL = file
        controller.isWebViewLoaded = true
        controller.setPendingMarkdownForTesting("# Head\n\nBody\n")

        controller.setCommittedWindowStartByteForTesting(1_048_576)
        controller.setWindowOffsetsForTesting(startByte: 0, startLine: 0)
        XCTAssertFalse(controller.canSaveReadingJourneyForTesting)

        // Failed source render -> must keep stale positive offset!
        controller.evalScriptRunnerForTesting = { _, cb in
            cb(["ok": false, "status": "failed"], nil)
        }
        let failExp = expectation(description: "failed source render")
        controller.triggerSourceRenderForTesting { outcome in
            XCTAssertEqual(outcome, .failed)
            failExp.fulfill()
        }
        wait(for: [failExp], timeout: 5.0)
        XCTAssertEqual(controller.committedWindowStartByteForTesting, 1_048_576)
        XCTAssertFalse(controller.canSaveReadingJourneyForTesting)

        // Successful source render -> must commit 0 and re-enable reading-journey saves!
        controller.evalScriptRunnerForTesting = { _, cb in
            cb(["ok": true, "status": "completed"], nil)
        }
        let okExp = expectation(description: "succeeded source render")
        controller.triggerSourceRenderForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            okExp.fulfill()
        }
        wait(for: [okExp], timeout: 5.0)
        XCTAssertEqual(controller.committedWindowStartByteForTesting, 0)
        XCTAssertTrue(controller.canSaveReadingJourneyForTesting)
    }

    // MARK: - Q9-09: Bounded Follow passes sourceLineStartUnknown instead of fake line 1

    @MainActor
    func testQ9_09_BoundedFollowEmitsSourceLineStartUnknownAndExactThresholdKeepsLineOffset() throws {
        let file = iso.rootDirectory.appendingPathComponent("bounded-follow.md")
        let line = String(repeating: "x", count: 62) + "\n\n"
        let content = String(repeating: line, count: 2048)
        try content.write(to: file, atomically: true, encoding: .utf8)

        let window = 16 * 1024
        let belowBound = try PreviewFileReader.readTail(file, window: window, maxPrefixScanBytes: 256 * 1024)
        XCTAssertFalse(belowBound.prefixScanBounded)
        XCTAssertGreaterThan(belowBound.startLine, 0)

        let aboveBound = try PreviewFileReader.readTail(file, window: window, maxPrefixScanBytes: 32 * 1024)
        XCTAssertTrue(aboveBound.prefixScanBounded)
        XCTAssertEqual(aboveBound.startLine, 0)

        let controller = PreviewViewController()
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.viewDidLoad()
        controller.currentURL = file
        controller.isWebViewLoaded = true
        controller.setPendingMarkdownForTesting(aboveBound.content)
        controller.setWindowOffsetsForTesting(startByte: aboveBound.startByte, startLine: 0, lineUnknown: true)

        var capturedPreviewJS = ""
        let previewDone = expectation(description: "preview options captured")
        controller.asyncScriptRunnerForTesting = { js, cb in
            capturedPreviewJS = js
            cb(.success(["status": ["status": "completed"]]))
            previewDone.fulfill()
        }
        controller.triggerPreviewRenderForTesting()
        wait(for: [previewDone], timeout: 5.0)
        XCTAssertTrue(capturedPreviewJS.contains("\"sourceLineStartUnknown\":true"))
        XCTAssertFalse(capturedPreviewJS.contains("\"sourceLineStart\":0"))

        var capturedSourceJS = ""
        let sourceDone = expectation(description: "source options captured")
        controller.evalScriptRunnerForTesting = { js, cb in
            capturedSourceJS = js
            cb(["ok": true, "status": "completed"], nil)
            sourceDone.fulfill()
        }
        controller.triggerSourceRenderForTesting()
        wait(for: [sourceDone], timeout: 5.0)
        XCTAssertTrue(capturedSourceJS.contains("\"sourceLineStartUnknown\":true"))
    }

    // MARK: - Q9-10: Oversized inline image recovery reveals in Finder and makes no host reading handoff

    @MainActor
    func testQ9_10_OversizedInlineImageRecoveryRevealsInFinderWithoutHostHandoff() throws {
        let file = iso.rootDirectory.appendingPathComponent("oversized.md")
        try "![missing](missing.png)\n".write(to: file, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.viewDidLoad()
        controller.currentURL = file
        controller.isWebViewLoaded = true
        controller.setPendingMarkdownForTesting("![missing](missing.png)\n", truncated: true, fileSize: UInt64(BoundedFileReader.documentLimit) + 1024)

        var revealedURLs: [URL] = []
        var openedURLs: [URL] = []
        controller.fileRevealer = { revealedURLs.append($0) }
        controller.readingDocumentOpener = { url, cb in
            openedURLs.append(url)
            cb(true)
        }

        var capturedJS = ""
        let renderDone = expectation(description: "render captured")
        controller.asyncScriptRunnerForTesting = { js, cb in
            capturedJS = js
            cb(.success(["status": ["status": "completed"]]))
            renderDone.fulfill()
        }
        controller.triggerPreviewRenderForTesting()
        wait(for: [renderDone], timeout: 5.0)
        XCTAssertTrue(capturedJS.contains("\"canOpenInHostApp\":false"))

        let scope = controller.currentFeedbackScopeForTesting
        controller.handleErrorFeedbackForTesting([
            "action": "record",
            "kind": "images",
            "generation": scope,
            "id": "1",
        ])
        controller.handleErrorFeedbackForTesting([
            "action": "recover",
            "kind": "images",
            "generation": scope,
            "id": "1",
        ])
        XCTAssertEqual(revealedURLs, [file])
        XCTAssertTrue(openedURLs.isEmpty, "Oversized document recovery must not invoke host reading handoff")
    }

    // MARK: - Q9-11: Backticks in separate list items do not hide real image; multiline code span in one item still masks

    func testQ9_11_BackticksInSeparateListItemsDoNotHideImage() throws {
        let cat = iso.rootDirectory.appendingPathComponent("cat.png")
        let md = iso.rootDirectory.appendingPathComponent("list.md")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: cat)
        let canonCat = cat.standardizedFileURL.resolvingSymlinksInPath().path

        let twoItems = "- One `\n- ![cat](cat.png) `\n"
        let resTwo = MarkdownImageDataCollector.analyze(from: md, content: twoItems, readableRoots: [iso.rootDirectory])
        XCTAssertTrue(resTwo.authorizedResources.map(\.canonicalPath).contains(canonCat))

        let orderedTwoItems = "1. One `\n2. ![cat](cat.png) `\n"
        let resOrdered = MarkdownImageDataCollector.analyze(from: md, content: orderedTwoItems, readableRoots: [iso.rootDirectory])
        XCTAssertTrue(resOrdered.authorizedResources.map(\.canonicalPath).contains(canonCat))

        let nestedItem = "- One `\n  - ![cat](cat.png) `\n"
        let resNested = MarkdownImageDataCollector.analyze(from: md, content: nestedItem, readableRoots: [iso.rootDirectory])
        XCTAssertTrue(resNested.authorizedResources.map(\.canonicalPath).contains(canonCat))

        let singleItemMultiline = "- One `\n  ![cat](cat.png) `\n"
        let resSingle = MarkdownImageDataCollector.analyze(from: md, content: singleItemMultiline, readableRoots: [iso.rootDirectory])
        XCTAssertTrue(resSingle.authorizedResources.isEmpty, "Genuine multiline code span inside one list item must stay masked")
    }

    // MARK: - Q9-12: Continued blockquote paragraph does not override real image definition

    func testQ9_12_ContinuedBlockquoteParagraphDoesNotOverrideRealImageDefinition() throws {
        let cat = iso.rootDirectory.appendingPathComponent("cat.png")
        let old = iso.rootDirectory.appendingPathComponent("old.png")
        let valid = iso.rootDirectory.appendingPathComponent("valid.png")
        let md = iso.rootDirectory.appendingPathComponent("bq.md")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: cat)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: old)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: valid)
        let canonCat = cat.standardizedFileURL.resolvingSymlinksInPath().path
        let canonValid = valid.standardizedFileURL.resolvingSymlinksInPath().path

        let continued = """
        > paragraph
        > [x]: old.png

        [x]: cat.png

        ![cat][x]
        """
        let resCont = MarkdownImageDataCollector.analyze(from: md, content: continued, readableRoots: [iso.rootDirectory])
        XCTAssertEqual(resCont.authorizedResources.map(\.canonicalPath), [canonCat])

        let afterBlankQuote = """
        > paragraph
        >
        > [x]: valid.png

        [x]: cat.png

        ![cat][x]
        """
        let resBlank = MarkdownImageDataCollector.analyze(from: md, content: afterBlankQuote, readableRoots: [iso.rootDirectory])
        XCTAssertEqual(resBlank.authorizedResources.map(\.canonicalPath), [canonValid])
    }

    // MARK: - Q9-13: SVG <image> href always wins over xlink:href regardless of attribute order

    func testQ9_13_SVGImageHrefAlwaysPreferredOverXlinkHrefRegardlessOfOrder() throws {
        let legacy = iso.rootDirectory.appendingPathComponent("legacy.png")
        let current = iso.rootDirectory.appendingPathComponent("current.png")
        let md = iso.rootDirectory.appendingPathComponent("svg.md")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: legacy)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: current)

        let xlinkFirst = #"<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="legacy.png" href="current.png"/></svg>"#
        let hrefFirst = #"<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image href="current.png" xlink:href="legacy.png"/></svg>"#
        let emptyHref = #"<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="legacy.png" href=""/></svg>"#
        let legacyOnly = #"<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="legacy.png"/></svg>"#

        let canonCurrent = current.standardizedFileURL.resolvingSymlinksInPath().path
        let canonLegacy = legacy.standardizedFileURL.resolvingSymlinksInPath().path

        XCTAssertEqual(MarkdownImageDataCollector.analyze(from: md, content: xlinkFirst, readableRoots: [iso.rootDirectory]).authorizedResources.map(\.canonicalPath), [canonCurrent])
        XCTAssertEqual(MarkdownImageDataCollector.analyze(from: md, content: hrefFirst, readableRoots: [iso.rootDirectory]).authorizedResources.map(\.canonicalPath), [canonCurrent])
        XCTAssertTrue(MarkdownImageDataCollector.analyze(from: md, content: emptyHref, readableRoots: [iso.rootDirectory]).authorizedResources.isEmpty)
        XCTAssertEqual(MarkdownImageDataCollector.analyze(from: md, content: legacyOnly, readableRoots: [iso.rootDirectory]).authorizedResources.map(\.canonicalPath), [canonLegacy])
    }

    // MARK: - Q9-14: RendererBundleSchemeHandler stops synchronously during didReceive callbacks

    @MainActor
    func testQ9_14_BundleSchemeStopsSynchronouslyDuringResponseAndDataDelivery() throws {
        let dir = iso.rootDirectory.appendingPathComponent("bundle-q9-14")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "<html>ok</html>".write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        let handler = RendererBundleSchemeHandler(rootDirectory: dir)
        let webView = WKWebView(frame: .zero)
        let url = RendererBundleSchemeHandler.rendererURL(for: "index.html")

        let taskStopOnResponse = R9MockSchemeTask(url: url)
        taskStopOnResponse.onResponse = {
            handler.webView(webView, stop: taskStopOnResponse)
        }
        handler.webView(webView, start: taskStopOnResponse)
        XCTAssertTrue(waitUntil(timeout: 2.0) { taskStopOnResponse.responseCount == 1 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(taskStopOnResponse.responseCount, 1)
        XCTAssertEqual(taskStopOnResponse.dataCount, 0)
        XCTAssertEqual(taskStopOnResponse.finishCount, 0)

        let taskStopOnData = R9MockSchemeTask(url: url)
        taskStopOnData.onData = {
            handler.webView(webView, stop: taskStopOnData)
        }
        handler.webView(webView, start: taskStopOnData)
        XCTAssertTrue(waitUntil(timeout: 2.0) { taskStopOnData.dataCount == 1 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(taskStopOnData.responseCount, 1)
        XCTAssertEqual(taskStopOnData.dataCount, 1)
        XCTAssertEqual(taskStopOnData.finishCount, 0)
    }

    // MARK: - Q9-15: Deferred statistics disclosure is never marked shown after stop()

    @MainActor
    func testQ9_15_DeferredDisclosureNotMarkedShownAfterSessionStops() throws {
        let telemetryDir = iso.rootDirectory.appendingPathComponent("telemetry-q9-15", isDirectory: true)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R9AttachmentURLProtocol.self]
        let telemetry = UsageTelemetry(directory: telemetryDir, configuration: cfg)
        let session = UsageTelemetrySession(source: "quicklook", telemetry: telemetry)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let doc = iso.rootDirectory.appendingPathComponent("doc.md")

        let incident = ErrorIncident(kind: .images, source: .quicklook)
        let notice = IncidentNotice.attach(to: view, incident: incident, recoveryTitle: "Open", recovery: {})
        session.attach(view, document: doc)
        session.setHostVisible(true)
        session.rendered()
        XCTAssertFalse(telemetry.readSnapshot()?.disclosed ?? true)

        session.setHostVisible(false)
        session.stop()
        notice.removeFromSuperview()
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertFalse(telemetry.readSnapshot()?.disclosed ?? true, "Removing notice after stop() must not mark telemetry disclosed")

        let session2 = UsageTelemetrySession(source: "quicklook", telemetry: telemetry)
        let view2 = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        session2.attach(view2, document: doc)
        session2.setHostVisible(true)
        session2.rendered()
        XCTAssertTrue(waitUntil(timeout: 2.0) { telemetry.readSnapshot()?.disclosed == true })
        session2.stop()
    }

    // MARK: - Q9-16: Quick Look handoff receive runs I/O off main queue without blocking caller

    func testQ9_16_QuickLookHandoffReceiveRunsOffMainQueue() throws {
        let dir = iso.rootDirectory.appendingPathComponent("handoff-q9-16")
        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        var req = IncidentFeedbackRequest(incident: incident, includeDiagnostics: true, notes: "async note")
        req.review = true
        let transfer = IncidentDocumentTransfer(request: req, document: "# Async Transfer\n", sample: nil, displayName: "async.md")
        req.transferToken = try transfer.persist(in: dir)
        let token = try IncidentFeedbackHandoff(request: req, createdAt: Date()).persist(in: dir)
        let url = IncidentFeedbackHandoff.hostURL(for: token)

        let consumeEntered = DispatchSemaphore(value: 0)
        let consumeRelease = DispatchSemaphore(value: 0)
        var consumeWasOnMain = true
        ErrorFeedback.beforeHandoffConsumeForTesting = {
            consumeWasOnMain = Thread.isMainThread
            consumeEntered.signal()
            _ = consumeRelease.wait(timeout: .now() + 5)
        }

        let delivered = expectation(description: "handoff delivered on main")
        var deliveredOnMain = false
        var receivedDoc: String?
        let handled = ErrorFeedback.receive(url, handoffDirectory: dir) { draft, review in
            deliveredOnMain = Thread.isMainThread
            receivedDoc = draft.materialContext?.document
            XCTAssertTrue(review)
            delivered.fulfill()
        }
        XCTAssertTrue(handled)
        XCTAssertEqual(consumeEntered.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(consumeWasOnMain, "Handoff & document transfer consume must run off the main thread")
        consumeRelease.signal()

        wait(for: [delivered], timeout: 5.0)
        XCTAssertTrue(deliveredOnMain)
        XCTAssertEqual(receivedDoc, "# Async Transfer\n")
    }

    // MARK: - Q9-18: Immediate local-image failures respect synchronous stop inside observer

    @MainActor
    func testQ9_18_ImmediateLocalSchemeFailuresRespectSynchronousStopInObserver() throws {
        let handler = LocalSchemeHandler()
        let img1 = iso.rootDirectory.appendingPathComponent("img1.png")
        let img2 = iso.rootDirectory.appendingPathComponent("img2.png")
        let md = iso.rootDirectory.appendingPathComponent("imgs.md")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img1)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img2)

        let analysis = MarkdownImageDataCollector.analyze(
            from: md,
            content: "![](img1.png)\n![](img2.png)\n",
            readableRoots: [iso.rootDirectory]
        )
        handler.limits = MarkdownImageDataCollector.Limits(
            maxImageCount: 0,
            maxImageBytes: 1024,
            maxTotalBytes: 4096
        )
        _ = handler.setAuthorizedResources(analysis.authorizedResources, baseDirectory: analysis.canonicalBaseDirectory)

        let webView = WKWebView(frame: .zero)
        let url1 = try XCTUnwrap(URL(string: "local-md://image\(img1.standardizedFileURL.resolvingSymlinksInPath().path)"))
        let url2 = try XCTUnwrap(URL(string: "local-md://image\(img2.standardizedFileURL.resolvingSymlinksInPath().path)"))
        let stoppedTask = R9MockSchemeTask(url: url1)
        let activeTask = R9MockSchemeTask(url: url2)

        var stopTarget = true
        handler.onReadFailureWithGeneration = { _ in
            if stopTarget {
                stopTarget = false
                handler.webView(webView, stop: stoppedTask)
            }
        }
        handler.webView(webView, start: stoppedTask)
        XCTAssertEqual(stoppedTask.failCount, 0, "Synchronously stopped immediate-failure task must not receive didFailWithError")

        handler.webView(webView, start: activeTask)
        XCTAssertEqual(activeTask.failCount, 1)
    }

    // MARK: - Q9-19: Closing a short followed document does not save follow scroll position

    @MainActor
    func testQ9_19_ClosingShortFollowedDocumentDoesNotSaveScrollPosition() throws {
        let file = iso.rootDirectory.appendingPathComponent("short-follow.md")
        try "# Short\n\nLine\n".write(to: file, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.viewDidLoad()
        controller.currentURL = file
        controller.isWebViewLoaded = true
        controller.setPendingMarkdownForTesting("# Short\n\nLine\n")
        controller.setWindowOffsetsForTesting(startByte: 0, startLine: 0)
        controller.setCommittedWindowStartByteForTesting(0)
        controller.evalScriptRunnerForTesting = { _, cb in
            cb(420.0, nil)
        }

        // Case 1: Short followed document (< 2 MiB, both offsets == 0, Follow enabled) -> close must NOT save scroll!
        controller.markCommittedVisibleRenderForTesting()
        controller.startFollowingForTesting()
        XCTAssertTrue(controller.isFollowEnabledForTesting)
        controller.viewWillDisappear()
        XCTAssertNil(controller.appearancePreferences.getScrollPosition(for: file.path))

        // Case 2: Ordinary browsing with a visible committed render (Follow disabled, both offsets == 0) -> close DOES save scroll!
        let controller2 = PreviewViewController()
        controller2.appearancePreferences = controller.appearancePreferences
        controller2.loadView()
        controller2.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller2.viewDidLoad()
        controller2.currentURL = file
        controller2.isWebViewLoaded = true
        controller2.setPendingMarkdownForTesting("# Short\n\nLine\n")
        controller2.setWindowOffsetsForTesting(startByte: 0, startLine: 0)
        controller2.setCommittedWindowStartByteForTesting(0)
        controller2.markCommittedVisibleRenderForTesting()
        controller2.evalScriptRunnerForTesting = { _, cb in
            cb(420.0, nil)
        }
        XCTAssertFalse(controller2.isFollowEnabledForTesting)
        controller2.viewWillDisappear()
        XCTAssertEqual(controller2.appearancePreferences.getScrollPosition(for: file.path), 420.0)
    }

    // MARK: - Q9-20: Windows-1252 `Café` (`43 61 66 E9`) explicit ambiguity & growing UTF-8 completion

    func testQ9_20_ReadTailHandlesWindows1252EndOfFileAndGrowingUTF8() throws {
        let file = iso.rootDirectory.appendingPathComponent("cafe.md")
        try Data([0x43, 0x61, 0x66, 0xE9]).write(to: file)

        let ambiguous = try PreviewFileReader.readTail(file, window: 1024)
        XCTAssertEqual(ambiguous.content, "Caf")
        XCTAssertTrue(ambiguous.hasIncompleteTrailingSequence)

        let cp1252 = try PreviewFileReader.readTail(file, window: 1024, preferredEncoding: .windowsCP1252)
        XCTAssertEqual(cp1252.content, "Café")
        XCTAssertEqual(cp1252.encoding, .windowsCP1252)
        XCTAssertFalse(cp1252.hasIncompleteTrailingSequence)

        try Data([0x43, 0x61, 0x66, 0xE9, 0x9D, 0x92]).write(to: file)
        let completedUTF8 = try PreviewFileReader.readTail(file, window: 1024, previous: ambiguous)
        XCTAssertEqual(completedUTF8.content, "Caf青")
        XCTAssertEqual(completedUTF8.encoding, .utf8)
        XCTAssertFalse(completedUTF8.hasIncompleteTrailingSequence)
    }

    // MARK: - Q9-21: Reproduction resource names accept percent-encoded `#`/`?` and stray `%` like preview

    func testQ9_21_ReproductionAllowsPercentEncodedHashAndStrayPercentNames() throws {
        let docDir = iso.rootDirectory.appendingPathComponent("repro-q9-21")
        try FileManager.default.createDirectory(at: docDir, withIntermediateDirectories: true)
        let md = docDir.appendingPathComponent("doc.md")
        let hashImg = docDir.appendingPathComponent("plot#1.png")
        let pctImg = docDir.appendingPathComponent("100%.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: hashImg)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: pctImg)

        let content = "![plot](plot%231.png)\n![pct](100%.png)\n"
        try content.write(to: md, atomically: true, encoding: .utf8)

        let incident = ErrorIncident(kind: .images, source: .quicklook)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext.captured(document: content, url: md, first: nil, last: nil)
        draft.includeDocument = true
        draft.attachmentResources = [hashImg, pctImg]

        let job = try preparePersistedJob(for: draft)
        let unzipDir = iso.rootDirectory.appendingPathComponent("unzip-q9-21")
        try FileManager.default.createDirectory(at: unzipDir, withIntermediateDirectories: true)
        let dittoRes = try runBoundedSubprocess(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", job.zip.path, unzipDir.path],
            timeout: 15.0
        )
        XCTAssertFalse(dittoRes.timedOut)
        XCTAssertFalse(dittoRes.killedSurvivingDescendants)
        XCTAssertFalse(dittoRes.unresolvedOwnership)
        XCTAssertEqual(dittoRes.terminationStatus, 0, dittoRes.stderrString)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unzipDir.appendingPathComponent("plot#1.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unzipDir.appendingPathComponent("100%.png").path))
    }

    // MARK: - Q9-22: HTML export budget is independent of srcset slot order

    func testQ9_22_HTMLExportBudgetIsIndependentOfSlotOrder() throws {
        let html = #"<img srcset="__SLOT0__"><img src="x" srcset="__SLOT1__">"#
        XCTAssertEqual(html.utf8.count, 56)

        let slot0 = ExportImageSlot(
            token: "__SLOT0__",
            attribute: "srcset",
            required: true,
            candidates: [
                ExportImageCandidate(url: "local-md://image/missing.png", descriptor: nil, isLocal: true, fragment: nil),
                ExportImageCandidate(url: "https://e.test/1", descriptor: nil, isLocal: false, fragment: nil),
            ]
        )
        let slot1 = ExportImageSlot(
            token: "__SLOT1__",
            attribute: "srcset",
            required: false,
            candidates: [
                ExportImageCandidate(url: "local-md://image/missing2.png", descriptor: nil, isLocal: true, fragment: nil),
            ]
        )

        let emptySnapshot = LocalSchemeHandler().currentAuthorizedResourcesSnapshot()
        let forward = try HTMLExportAssembler.assemble(
            package: HTMLExportPackage(html: html, slots: [slot0, slot1]),
            snapshot: emptySnapshot,
            maxTotalOutputBytes: 56
        ).get()
        let reverse = try HTMLExportAssembler.assemble(
            package: HTMLExportPackage(html: html, slots: [slot1, slot0]),
            snapshot: emptySnapshot,
            maxTotalOutputBytes: 56
        ).get()
        XCTAssertEqual(forward, reverse)
        XCTAssertEqual(forward.utf8.count, 54)
    }

    // MARK: - Q9-23: Superseded resource check retires newly built temporary archive

    @MainActor
    func testQ9_23_SupersededResourceVerificationRetiresTemporaryArchive() throws {
        let docDir = iso.rootDirectory.appendingPathComponent("repro-q9-23")
        try FileManager.default.createDirectory(at: docDir, withIntermediateDirectories: true)
        let md = docDir.appendingPathComponent("doc.md")
        let img = docDir.appendingPathComponent("pic.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x01]).write(to: img)
        try "![pic](pic.png)\n".write(to: md, atomically: true, encoding: .utf8)

        let incident = ErrorIncident(kind: .images, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext.captured(document: "![pic](pic.png)\n", url: md, first: nil, last: nil)
        draft.includeDocument = true
        draft.attachmentResources = [img]

        let panel = IncidentReportWindow(draft: draft)
        panel.attachmentClient = { self.makeMockAttachmentClient() }
        panel.window?.isReleasedWhenClosed = false
        XCTAssertTrue(waitUntil(timeout: 5.0) { !panel.isPreparingForTesting })

        // `init` prepared and bound `reviewedPackage` with original img bytes.
        // Mutate img on disk so Continue enters resource verification and builds a replacement temporary ZIP.
        try Data([0x89, 0x50, 0x4E, 0x47, 0x02, 0x03]).write(to: img)

        let beforeDirs = Set((try? FileManager.default.contentsOfDirectory(atPath: IncidentDraft.attachmentDirectory.path)) ?? [])
        let verifyEntered = DispatchSemaphore(value: 0)
        let verifyRelease = DispatchSemaphore(value: 0)
        panel.beforeVerifyCompleteForTesting = {
            verifyEntered.signal()
            _ = verifyRelease.wait(timeout: .now() + 5)
        }

        panel.triggerContinueForTesting()
        XCTAssertEqual(verifyEntered.wait(timeout: .now() + 5), .success)

        // Close window while rebuilt temporary ZIP is in flight -> newly created dir MUST be cleaned up!
        panel.close()
        verifyRelease.signal()

        XCTAssertTrue(waitUntil(timeout: 5.0) {
            let afterDirs = Set((try? FileManager.default.contentsOfDirectory(atPath: IncidentDraft.attachmentDirectory.path)) ?? [])
            return afterDirs.subtracting(beforeDirs).isEmpty
        }, "Superseded/closed resource verification must retire its newly built temporary ZIP directory")
    }

    // MARK: - Q9-24: Stopping HostFileMonitor from onInitialRevision closes FD once without installing handles

    @MainActor
    func testQ9_24_StoppingHostFileMonitorFromInitialCallbackClosesDescriptorOnce() throws {
        let file = iso.rootDirectory.appendingPathComponent("mon.md")
        try "hello".write(to: file, atomically: true, encoding: .utf8)

        let fakeFD: Int32 = 9876
        var closedFDs: [Int32] = []
        let monitor = HostFileMonitor(
            revisionProvider: { BoundedFileReader.revision(at: $0) },
            openDescriptor: { _ in fakeFD },
            closeDescriptor: { closedFDs.append($0) }
        )

        let done = expectation(description: "initial callback ran")
        monitor.start(
            url: file,
            isStillActive: { true },
            onInitialRevision: { _ in
                monitor.stop()
                done.fulfill()
            },
            onPollRevision: { _ in XCTFail("Stopped monitor must not poll") },
            onWriteEvent: { XCTFail("Stopped monitor must not fire write events") },
            onRenameOrDelete: { XCTFail("Stopped monitor must not fire rename events") }
        )
        wait(for: [done], timeout: 5.0)
        XCTAssertEqual(closedFDs, [fakeFD], "Unadopted FD must be closed exactly once when stop() runs inside onInitialRevision")
    }

    // MARK: - Q9-25: Clearing restoration target cancels delayed restore

    @MainActor
    func testQ9_25_ClearingRestorationTargetCancelsDelayedRestore() throws {
        let suiteName = "com.xykong.flux-markdown.test.r9-restore-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let file = iso.rootDirectory.appendingPathComponent("restore-me.md")
        try "# Restore".write(to: file, atomically: true, encoding: .utf8)

        let manager = UpdateRestorationManager(store: defaults)
        let mockController = R9MockDocumentController()
        var presentedUnavailable = false
        manager.unavailablePresenterForTesting = { _, _, _, _, _ in
            presentedUnavailable = true
        }
        manager.saveLastOpenedFile(url: file)
        manager.markUpdatePending()

        manager.restoreLastOpenedFile(controller: mockController, delay: 0.15)
        // Explicitly clear target before delay fires -> delayed attempt must be cancelled!
        manager.clearLastOpenedFile()

        _ = waitUntil(timeout: 0.35) { !mockController.openedURLs.isEmpty || presentedUnavailable }
        XCTAssertTrue(mockController.openedURLs.isEmpty, "Cleared restoration target must not open after delay")
        XCTAssertFalse(presentedUnavailable, "Cleared restoration target must not show recovery after delay")
    }

    // MARK: - Q9-26: Fresh CLI read-only preferences match interactive defaults and validation

    func testQ9_26_FreshCLIReadOnlyPreferencesMatchInteractiveDefaultsAndValidation() throws {
        let missingPlist = iso.rootDirectory.appendingPathComponent("absent-prefs.plist")
        let interactiveStore = SharedPreferenceStore(fileURL: missingPlist, alwaysReload: false)
        let interactiveSuite = "com.xykong.flux-markdown.test.r9-int-\(UUID().uuidString)"
        let localDefaults = try XCTUnwrap(UserDefaults(suiteName: interactiveSuite))
        defer { localDefaults.removePersistentDomain(forName: interactiveSuite) }

        let interactive = AppearancePreference(
            sharedStore: interactiveStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        let interactiveSnap = WebRendererHost.RenderingPreferences(from: interactive)
        let cliSnap = WebRendererHost.RenderingPreferences.readOnly(from: missingPlist)

        XCTAssertEqual(cliSnap.fontSize, interactiveSnap.fontSize)
        XCTAssertEqual(cliSnap.fontSize, 14.0)
        XCTAssertEqual(cliSnap.codeHighlightTheme, interactiveSnap.codeHighlightTheme)
        XCTAssertEqual(cliSnap.codeHighlightTheme, "default")
        XCTAssertEqual(cliSnap.showLineNumbers, interactiveSnap.showLineNumbers)
        XCTAssertEqual(cliSnap.showCopyButtons, interactiveSnap.showCopyButtons)
        XCTAssertEqual(cliSnap.enableMermaid, interactiveSnap.enableMermaid)

        let invalidPlist = iso.rootDirectory.appendingPathComponent("invalid-prefs.plist")
        let badDict: [String: Any] = [
            "baseFontSize": 999.0,
            "codeHighlightTheme": "nonexistent-theme",
            "showLineNumbers": true,
            "enableMermaid": "true",
            "enableKatex": 1,
            "showCopyButtons": "false",
            "collapseBlockquotesByDefault": "yes",
            "uiLanguage": "xx-Unsupported",
        ]
        try PropertyListSerialization.data(fromPropertyList: badDict, format: .xml, options: 0).write(to: invalidPlist)
        let interactiveBad = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: invalidPlist, alwaysReload: false),
            localStore: localDefaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        let intBadSnap = WebRendererHost.RenderingPreferences(from: interactiveBad)
        let cliBadSnap = WebRendererHost.RenderingPreferences.readOnly(from: invalidPlist)
        XCTAssertEqual(cliBadSnap.fontSize, intBadSnap.fontSize)
        XCTAssertEqual(cliBadSnap.codeHighlightTheme, intBadSnap.codeHighlightTheme)
        XCTAssertEqual(cliBadSnap.showLineNumbers, intBadSnap.showLineNumbers)
        XCTAssertEqual(cliBadSnap.enableMermaid, intBadSnap.enableMermaid)
        XCTAssertTrue(intBadSnap.enableMermaid)
        XCTAssertEqual(cliBadSnap.enableKatex, intBadSnap.enableKatex)
        XCTAssertTrue(intBadSnap.enableKatex)
        XCTAssertEqual(cliBadSnap.showCopyButtons, intBadSnap.showCopyButtons)
        XCTAssertTrue(intBadSnap.showCopyButtons)
        XCTAssertEqual(cliBadSnap.collapseBlockquotesByDefault, intBadSnap.collapseBlockquotesByDefault)
        XCTAssertFalse(intBadSnap.collapseBlockquotesByDefault)
        XCTAssertEqual(cliBadSnap.uiLanguage, intBadSnap.uiLanguage)
        XCTAssertEqual(intBadSnap.uiLanguage, "system")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingPlist.path))
    }
}
