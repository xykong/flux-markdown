import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Custom URLProtocol mock for isolated Round 36 attachment upload/delete concurrency tests (QS-01, QS-02, QS-05).
private final class R36AttachmentMockProtocol: URLProtocol {
    private static let lock = NSLock()
    static var handler: ((URLRequest) -> (status: Int, body: Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
        guard let fn else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, body) = fn(req)
            let response = HTTPURLResponse(
                url: req.url ?? URL(string: "https://t.xykong.cc")!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 36 Wave R36-2 (Quick Look Extension, XPC Broker,
/// ShortcutProbe & Shared Core: QS-01..QS-19 + WR-02 native recovery routing).
final class Round36SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r36-shared")
        R36AttachmentMockProtocol.handler = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
        ErrorFeedback.alertPresenterForTesting = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        R36AttachmentMockProtocol.handler = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
        ErrorFeedback.alertPresenterForTesting = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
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
    private func waitUntilAsync(timeout: TimeInterval = 5.0, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func waitSemaphoreAsync(_ semaphore: DispatchSemaphore, timeout: TimeInterval = 5.0) async -> DispatchTimeoutResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: semaphore.wait(timeout: .now() + timeout))
            }
        }
    }

    private func makeIsolatedController(sharedStore: SharedPreferenceStore? = nil) -> (PreviewViewController, AppearancePreference, SharedPreferenceStore) {
        let suite = "com.xykong.Markdown.test.r36.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let store = sharedStore ?? SharedPreferenceStore(
            fileURL: isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist"),
            alwaysReload: false
        )
        let prefs = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)
        let prev = PreviewViewController.defaultAppearancePreferencesProvider
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        let controller = PreviewViewController()
        PreviewViewController.defaultAppearancePreferencesProvider = prev
        return (controller, prefs, store)
    }

    private func makeMockClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R36AttachmentMockProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func hexID(_ digit: String) -> String {
        String(repeating: digit, count: 64)
    }

    private func makeReceiptJSON(id: String, zipBytes: Data, visibility: String = "private") throws -> (FeedbackAttachmentReceipt, Data) {
        let sha = FeedbackAttachmentClient.digest(zipBytes)
        let token = String(repeating: "a", count: 64)
        let obj: [String: Any] = [
            "schema_version": 2,
            "id": id,
            "visibility": visibility,
            "size": zipBytes.count,
            "sha256": sha,
            "delete_token": token,
            "url": visibility == "public" ? "https://t.xykong.cc/feedback/files/\(id).zip" : NSNull(),
            "expires_at": 1_893_456_000,
        ]
        let data = try JSONSerialization.data(withJSONObject: obj)
        let receipt = try JSONDecoder().decode(FeedbackAttachmentReceipt.self, from: data)
        return (receipt, data)
    }

    private func stageJob(id: UUID, doc: String = "# R36 Test\n") throws -> (IncidentDraft, FeedbackAttachmentJob, Data) {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("jobs-\(id.uuidString)", isDirectory: true)
        let stageDir = isolation.rootDirectory.appendingPathComponent("stage-\(id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir
        IncidentDraft.attachmentDirectoryOverride = stageDir

        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let draft = IncidentDraft(incident)
        draft.notes = "Initial notes"
        draft.includeDocument = true
        draft.includeDiagnostics = true
        draft.shareAttachment = false
        draft.materialContext = FeedbackMaterialContext(
            document: doc,
            sample: nil,
            originalURL: nil,
            provenance: "test",
            displayName: "r36.md"
        )
        let zipURL = try draft.prepareDocumentAttachment()
        let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)
        let job = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: zipSHA)
        let zipBytes = try Data(contentsOf: job.zip)
        return (draft, job, zipBytes)
    }

    // MARK: - QS-01 (P1): Completed DELETE(R1) must NOT discard replacement receipt R2

    func testQS01_CompletedDeleteOfStaleReceiptRetainsReplacementUploadRecord() async throws {
        let (_, job, zipBytes) = try stageJob(id: UUID())
        let (r1, _) = try makeReceiptJSON(id: hexID("1"), zipBytes: zipBytes)
        let (r2, _) = try makeReceiptJSON(id: hexID("2"), zipBytes: zipBytes)

        // Seed persisted job with R1.
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: job.incident.id, expectedKey: job.key) { cur in
            cur.receipt = r1
            cur.uploadState = .uploaded
            return true
        }

        let deleteEntered = DispatchSemaphore(value: 0)
        let allowDeleteReply = DispatchSemaphore(value: 0)
        R36AttachmentMockProtocol.handler = { req in
            if req.httpMethod == "DELETE" {
                deleteEntered.signal()
                _ = allowDeleteReply.wait(timeout: .now() + 5)
                return (404, Data())
            }
            return (404, Data())
        }

        let coordinatorA = FeedbackAttachmentCoordinator()
        let clientA = makeMockClient()
        let revokeTask = Task {
            try await coordinatorA.revoke(incident: job.incident.id, expectedKey: job.key, client: clientA)
        }

        let entered = await waitSemaphoreAsync(deleteEntered, timeout: 5)
        XCTAssertEqual(entered, .success)

        // Simulate Process B replacing R1 with R2 under the same upload key while A awaits DELETE(R1).
        let updatedToR2 = try FeedbackAttachmentJob.updateMetadataCAS(incident: job.incident.id, expectedKey: job.key) { cur in
            cur.receipt = r2
            cur.uploadState = .uploaded
            return true
        }
        XCTAssertNotNil(updatedToR2)
        allowDeleteReply.signal()

        let outcome = try await revokeTask.value
        XCTAssertEqual(outcome, .keyMismatch, "QS-01: DELETE(R1) seeing newer R2 must report keyMismatch instead of discarding R2")

        let surviving = try FeedbackAttachmentJob.loadMetadata(job.incident.id)
        XCTAssertEqual(surviving.receipt?.id, r2.id, "QS-01: Replacement receipt R2 must remain intact and manageable")
        XCTAssertEqual(surviving.effectiveUploadState, .uploaded)
    }

    // MARK: - QS-02 (P1): Suspended sender cannot POST after delete, and active send lease prevents premature discard

    func testQS02_CrossProcessSendLeaseAndPrePostRevalidationPreventOrphanedUpload() async throws {
        // Part 1: Sender pauses AFTER 404 lookup and BEFORE lease/POST; Process B marks deletion pending;
        // sender resumes -> MUST abort BEFORE sending HTTP POST.
        let (_, job1, _) = try stageJob(id: UUID())
        let zipSHA1 = try XCTUnwrap(job1.zipSHA256)
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            func get() -> Int { lock.withLock { value } }
        }
        let postCounter = CounterBox()
        R36AttachmentMockProtocol.handler = { req in
            if req.httpMethod == "POST" {
                postCounter.increment()
                return (500, Data())
            }
            return (404, Data())
        }

        let pausedAfterLookup = DispatchSemaphore(value: 0)
        let resumeSender = DispatchSemaphore(value: 0)
        let coordA = FeedbackAttachmentCoordinator()
        await coordA.setAfterLookupBeforeSendLeaseHookForTesting {
            pausedAfterLookup.signal()
            _ = resumeSender.wait(timeout: .now() + 5)
        }
        let clientA = makeMockClient()
        let uploadTask1 = Task {
            try await coordA.upload(
                incident: job1.incident.id,
                expectedKey: job1.key,
                expectedSHA256: zipSHA1,
                sharePublic: false,
                client: clientA
            )
        }
        let paused1 = await waitSemaphoreAsync(pausedAfterLookup, timeout: 5)
        XCTAssertEqual(paused1, .success)

        // Process B marks deletion pending while A is suspended before POST.
        let coordB = FeedbackAttachmentCoordinator()
        let revoke1 = try await coordB.revoke(incident: job1.incident.id, expectedKey: job1.key, client: makeMockClient())
        XCTAssertEqual(revoke1, .pendingConfirmation)

        resumeSender.signal()
        do {
            _ = try await uploadTask1.value
            XCTFail("Suspended sender must abort when deletion is requested before POST")
        } catch {
            // Expected FeedbackAttachmentError.busy
        }
        XCTAssertEqual(postCounter.get(), 0, "QS-02: Revalidation before POST must prevent sending POST after deletion request")

        // Part 2: Sender acquires send lease and pauses right before POST; even if clock advances > 300s,
        // Process B's revoke observes the active send lease and returns .pendingConfirmation rather than discarding!
        let (_, job2, zipBytes2) = try stageJob(id: UUID())
        let zipSHA2 = try XCTUnwrap(job2.zipSHA256)
        let receipt2ID = hexID("3")
        let (_, r2Data) = try makeReceiptJSON(id: receipt2ID, zipBytes: zipBytes2)
        R36AttachmentMockProtocol.handler = { req in
            if req.httpMethod == "POST" {
                return (200, r2Data)
            }
            return (404, Data())
        }
        let leaseAcquired = DispatchSemaphore(value: 0)
        let releasePost = DispatchSemaphore(value: 0)
        let coordA2 = FeedbackAttachmentCoordinator()
        await coordA2.setAfterSendLeaseBeforePostHookForTesting {
            leaseAcquired.signal()
            _ = releasePost.wait(timeout: .now() + 5)
        }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let uploadTask2 = Task {
            try await coordA2.upload(
                incident: job2.incident.id,
                expectedKey: job2.key,
                expectedSHA256: zipSHA2,
                sharePublic: false,
                client: makeMockClient(),
                now: { t0 }
            )
        }
        let acquired2 = await waitSemaphoreAsync(leaseAcquired, timeout: 5)
        XCTAssertEqual(acquired2, .success)

        // First revoke records uncertainDeletionRequestedAt at t0 + 10.
        let coordB2 = FeedbackAttachmentCoordinator()
        let firstRevoke = try await coordB2.revoke(
            incident: job2.incident.id,
            expectedKey: job2.key,
            client: makeMockClient(),
            now: { t0.addingTimeInterval(10) }
        )
        XCTAssertEqual(firstRevoke, .pendingConfirmation)

        // Second revoke at t0 + 1000 (> 300s grace window!) while A2 STILL holds send lease -> MUST NOT discard!
        let secondRevoke = try await coordB2.revoke(
            incident: job2.incident.id,
            expectedKey: job2.key,
            client: makeMockClient(),
            now: { t0.addingTimeInterval(1000) }
        )
        XCTAssertEqual(secondRevoke, .pendingConfirmation, "QS-02: Active cross-process send lease must prevent discarding job past 300s")
        XCTAssertNotNil(try? FeedbackAttachmentJob.loadMetadata(job2.incident.id))

        releasePost.signal()
        do {
            _ = try await uploadTask2.value
        } catch {
            // Expected .busy because uncertainDeletionRequestedAt was preserved while persisting receipt
        }
        let savedAfterPost = try FeedbackAttachmentJob.loadMetadata(job2.incident.id)
        XCTAssertEqual(savedAfterPost.receipt?.id, receipt2ID,
                       "QS-02: Uploaded receipt must be durably persisted so Delete can revoke it on server")
    }

    // MARK: - QS-03 (P1): Closing busy report must NOT overwrite newer merged notes

    @MainActor
    func testQS03_ClosingBusyReportPreservesNewerMergedMaterialHandoffNotes() throws {
        let (draft, _, zipBytes) = try stageJob(id: UUID())
        let (_, rData) = try makeReceiptJSON(id: hexID("4"), zipBytes: zipBytes)
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            func get() -> Bool { lock.withLock { value } }
        }
        let uploadStarted = FlagBox()
        let releaseUpload = DispatchSemaphore(value: 0)
        R36AttachmentMockProtocol.handler = { req in
            if req.httpMethod == "POST" {
                uploadStarted.set()
                _ = releaseUpload.wait(timeout: .now() + 5)
                return (200, rData)
            }
            return (404, Data())
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R36AttachmentMockProtocol.self]

        let (win, _) = ErrorFeedback.rememberForTesting(draft)
        let controller = IncidentReportWindow(draft: win)
        openedWindows.append(controller)
        controller.attachmentClient = { FeedbackAttachmentClient(configuration: cfg) }
        XCTAssertTrue(waitUntil(timeout: 4.0) { !controller.isPreparingForTesting && controller.isSubmitEnabledForTesting })

        // Start upload and hold POST open without blocking the Main Thread RunLoop.
        controller.clickSubmitForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { uploadStarted.get() && controller.isUploadingOrDeletingForTesting })

        // While upload is busy, hand off a newer revision with edited notes into ErrorFeedback.
        let newer = IncidentDraft(draft.incident)
        newer.notes = "NEWER_HANDOFF_NOTES_QS03"
        newer.textEditRevision = ErrorFeedback.nextEditRevision(for: draft.incident.id)
        newer.materialRevision = win.materialRevision + 1
        newer.explicitMaterialSelection = true
        newer.materialContext = draft.materialContext
        let (merged, _) = ErrorFeedback.rememberForTesting(newer)
        XCTAssertEqual(merged.notes, "NEWER_HANDOFF_NOTES_QS03")
        controller.refreshFromDraft(invalidateConsent: true, failed: nil)

        // Close busy window before upload finishes (simulating Escape).
        controller.window?.isReleasedWhenClosed = false
        controller.close()
        releaseUpload.signal()

        XCTAssertEqual(win.notes, "NEWER_HANDOFF_NOTES_QS03",
                       "QS-03: Closing a busy report must NOT overwrite newer merged notes with stale editor text")
        XCTAssertEqual(win.textEditRevision, newer.textEditRevision)
    }

    // MARK: - QS-04 (P2): Cached draft invalidates receipt after deletion through My Feedback

    @MainActor
    func testQS04_DirectNoticeReportAfterClosedWindowDeletionDoesNotReuseDeletedReceipt() async throws {
        let (draft, job, zipBytes) = try stageJob(id: UUID())
        let (receipt, _) = try makeReceiptJSON(id: hexID("5"), zipBytes: zipBytes)
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: job.incident.id, expectedKey: job.key) { cur in
            cur.receipt = receipt
            cur.uploadState = .uploaded
            return true
        }
        draft.preparedAttachmentJobKey = job.key
        draft.uploadedAttachmentReference = receipt.reference
        draft.uploadedAttachmentFingerprint = job.fingerprint
        draft.uploadedAttachmentVisibility = "private"
        draft.uploadedAttachmentRevocationGeneration = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: draft.incident.id)
        let (cached, _) = ErrorFeedback.rememberForTesting(draft)

        // Delete job via coordinator while no IncidentReportWindow is open.
        R36AttachmentMockProtocol.handler = { req in
            req.httpMethod == "DELETE" ? (204, Data()) : (404, Data())
        }
        let outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: job.incident.id,
            expectedKey: job.key,
            client: makeMockClient()
        )
        XCTAssertEqual(outcome, .serverRevoked)

        // Direct report on the original notice must NOT include the deleted attachment reference.
        var capturedURL: URL?
        ErrorFeedback.report(cached, openURL: { url in capturedURL = url; return true })
        let opened = await waitUntilAsync(timeout: 3.0) { capturedURL != nil }
        XCTAssertTrue(opened)
        let body = URLComponents(url: try XCTUnwrap(capturedURL), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertFalse(body.contains(receipt.reference),
                       "QS-04: Direct report must not export a deleted attachment reference from cached draft")
    }

    // MARK: - QS-05 (P2): Post-upload inspection rejects conflicted/staged same-key metadata

    @MainActor
    func testQS05_PostUploadInspectionRejectsConflictedSameKeyMetadata() throws {
        let (draft, _, zipBytes) = try stageJob(id: UUID())
        let (r1, r1Data) = try makeReceiptJSON(id: hexID("6"), zipBytes: zipBytes)
        let (r2, _) = try makeReceiptJSON(id: hexID("7"), zipBytes: zipBytes)
        R36AttachmentMockProtocol.handler = { req in
            if req.httpMethod == "POST" { return (200, r1Data) }
            return (404, Data())
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R36AttachmentMockProtocol.self]

        var inspectCount = 0
        IncidentReportWindow.defaultMetadataInspectorForTesting = { id in
            inspectCount += 1
            // After upload completes (post-upload inspection), simulate Process B recording a conflict under the same key!
            if inspectCount >= 2, var meta = try? FeedbackAttachmentJob.loadMetadata(id) {
                meta.receipt = r2
                meta.uploadState = .uncertain
                meta.receiptIDConflictDetected = true
                return .loaded(meta)
            }
            return FeedbackAttachmentJob.inspectMetadata(id)
        }

        let controller = IncidentReportWindow(draft: draft)
        openedWindows.append(controller)
        controller.attachmentClient = { FeedbackAttachmentClient(configuration: cfg) }
        var browserOpened = 0
        controller.openFeedback = { _ in browserOpened += 1 }
        XCTAssertTrue(waitUntil(timeout: 4.0) { !controller.isPreparingForTesting && controller.isSubmitEnabledForTesting })

        controller.clickSubmitForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { inspectCount >= 2 && !controller.isUploadingOrDeletingForTesting })
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        XCTAssertEqual(browserOpened, 0, "QS-05: Browser must NOT open when post-upload inspection sees a conflicted receipt under the same key")
        XCTAssertNil(draft.uploadedAttachmentReference)
        _ = r1
    }

    // MARK: - QS-06 (P2): Reopening verified ZIP via cached keyless draft preserves restoredSourceDocumentMissing

    func testQS06_RememberDifferentKeyPreservesRestoredSourceDocumentMissing() throws {
        let (_, job, _) = try stageJob(id: UUID())
        // Corrupt document.txt while keeping metadata + reproduction.zip intact.
        try Data([0xFF, 0xFE, 0x80]).write(to: job.documentFile)

        // Pre-populate ErrorFeedback cache with a keyless draft for the same incident.
        let keyless = IncidentDraft(job.incident)
        keyless.notes = "Keyless note"
        let (cached, _) = ErrorFeedback.rememberForTesting(keyless)
        XCTAssertNil(cached.preparedAttachmentJobKey)
        XCTAssertFalse(cached.restoredSourceDocumentMissing)

        // Load restored metadata draft (My Feedback route) and merge via ErrorFeedback.remember.
        let restored = try FeedbackAttachmentJob.loadMetadata(job.incident.id).draft()
        XCTAssertTrue(restored.restoredSourceDocumentMissing)
        let (merged, changed) = ErrorFeedback.rememberForTesting(restored)
        XCTAssertTrue(changed)
        XCTAssertTrue(merged.restoredSourceDocumentMissing,
                      "QS-06: Different-key remember branch must preserve restoredSourceDocumentMissing")

        // Preparing using the merged draft must succeed without decoding damaged document.txt.
        let prepared = try FeedbackAttachmentJob.prepare(
            merged,
            zip: job.zip,
            expectedZipSHA256: try XCTUnwrap(job.zipSHA256)
        )
        XCTAssertEqual(prepared.key, job.key)
    }

    // MARK: - QS-07 (P2): Second Find does NOT reuse stale search probe across size epoch drift

    @MainActor
    func testQS07_SecondFindAfterNewerOversizedObservationDoesNotReuseStaleSmallProbe() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("qs07.md")
        try "Small initial\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)

        var probeCount = 0
        let firstProbeEntered = DispatchSemaphore(value: 0)
        let releaseFirstProbe = DispatchSemaphore(value: 0)
        var launchedHost = 0

        vc.readingLimitRecheckForTesting = { _ in
            probeCount += 1
            if probeCount == 1 {
                firstProbeEntered.signal()
                _ = releaseFirstProbe.wait(timeout: .now() + 5)
                return 100 // stale small observation
            }
            return UInt64(BoundedFileReader.documentLimit) + 4096 // fresh oversized observation
        }
        vc.searchDocumentOutcomeOpener = { _, done in
            launchedHost += 1
            done(.confirmed)
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()

        // Pause Follow so Find triggers a paused-Follow size probe.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isFileReadInFlightForTesting })
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)

        // 1. Trigger Find #1 -> blocks in probe #1 (which will return stale small 100 bytes).
        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(firstProbeEntered.wait(timeout: .now() + 5), .success)

        // 2. Simulate an external oversized size observation advancing previewSizeObservationEpoch.
        vc.recordObservedFileSizeForTesting(UInt64(BoundedFileReader.documentLimit) + 4096)

        // 3. Trigger Find #2 -> MUST NOT attach to stale probe #1; must launch fresh probe #2.
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { probeCount >= 2 })
        releaseFirstProbe.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))

        XCTAssertEqual(launchedHost, 0, "QS-07: Stale small probe must NOT launch host app after newer oversized observation")
        XCTAssertTrue(vc.isObservedBeyondAppLimitForTesting)
    }

    // MARK: - QS-08 (P2): Diagram Save preflight enforces ONE monotonic deadline across epoch retries

    @MainActor
    func testQS08_DiagramPreflightEnforcesSingleMonotonicDeadlineAcrossRetries() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("qs08.md")
        try "```mermaid\ngraph TD\nA-->B\n```\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.fileReadTimeoutIntervalForTesting = 0.25

        var attempts = 0
        vc.readingLimitRecheckForTesting = { _ in
            attempts += 1
            // Each probe takes 0.18s (< 0.25s individually, but 2 probes = 0.36s > 0.25s total!).
            Thread.sleep(forTimeInterval: 0.18)
            if attempts == 1 {
                // Bump size epoch before probe #1 returns to force an epoch-drift retry.
                DispatchQueue.main.sync { vc.recordObservedFileSizeForTesting(200) }
            }
            return 200
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isFileReadInFlightForTesting })
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)

        var outcome: DiagramOpenPreflightOutcome?
        let exp = expectation(description: "diagram preflight")
        vc.runDiagramPreflightForTesting { res in
            outcome = res
            exp.fulfill()
        }
        wait(for: [exp], timeout: 4.0)

        if case .failed(let err) = outcome {
            XCTAssertEqual((err as NSError).code, Int(ETIMEDOUT),
                           "QS-08: Combined retries exceeding stage budget must fail with ETIMEDOUT, not allowHost")
        } else {
            XCTFail("QS-08: Expected ETIMEDOUT when combined probes exceed single stage deadline; got \(String(describing: outcome))")
        }
    }

    // MARK: - QS-09 (P2): Dismissing Open notice cancels its pending size check without disturbing diagram waiter

    @MainActor
    func testQS09_DismissingOpenNoticeCancelsItsPendingSizeCheck() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("qs09.md")
        try "Small doc\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)

        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        var hostLaunchCount = 0
        vc.readingLimitRecheckForTesting = { _ in
            probeEntered.signal()
            _ = releaseProbe.wait(timeout: .now() + 5)
            return 100
        }
        vc.readingDocumentOutcomeOpener = { _, done in
            hostLaunchCount += 1
            done(.confirmed)
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isFileReadInFlightForTesting })
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)

        // Mount an Open in FluxMarkdown notice, click its recovery (starts paused size probe),
        // then dismiss the notice BEFORE the probe finishes.
        vc.attachOpenNoticeForTesting()
        let notice = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.first)
        notice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 5), .success)

        // Attach a concurrent diagram preflight sharing the same physical probe; dismissing the
        // Open notice must cancel ONLY the open-reading waiter, preserving the diagram waiter!
        var diagramOutcome: DiagramOpenPreflightOutcome?
        vc.runDiagramPreflightForTesting { diagramOutcome = $0 }

        notice.triggerCloseForTesting()
        releaseProbe.signal()

        XCTAssertTrue(waitUntil(timeout: 3.0) { diagramOutcome != nil })
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        XCTAssertEqual(hostLaunchCount, 0, "QS-09: Late size result after notice dismissal must NOT launch host app")
        if case .allowHost = diagramOutcome {
            // Expected: diagram waiter survived dismissal of the unrelated Open notice!
        } else {
            XCTFail("QS-09: Independent diagram waiter must remain intact; got \(String(describing: diagramOutcome))")
        }
    }

    // MARK: - QS-10 (P2): Remote-only Markdown classifies as .none (not .confirmedLocal)

    func testQS10_ClassifyLocalImageCandidateFiltersNonLocalSchemes() {
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "![chart](https://example.org/chart.png)"),
            .none
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "![inline](data:image/png;base64,AA==)"),
            .none
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "<img src=\"http://example.org/a.png\">"),
            .none
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "![local](images/plot.png)\n![remote](https://example.org/a.png)"),
            .confirmedLocal
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "![abs](/tmp/plot.png)"),
            .confirmedLocal
        )
        // > 512 KiB remains .inconclusive
        let huge = "![chart](https://example.org/chart.png)\n" + String(repeating: "a", count: 520 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.classifyLocalImageCandidate(in: huge), .inconclusive)
    }

    // MARK: - QS-11 (P2): Paused Follow refreshes shared UI language labels without committing waiting tail content

    @MainActor
    func testQS11_PausedFollowRefreshesToolbarLanguageWithoutCommittingWaitingLines() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("qs11-prefs.plist")
        try (["uiLanguage": "en"] as NSDictionary).write(to: prefsURL)
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: true)

        let fileURL = isolation.rootDirectory.appendingPathComponent("qs11.md")
        try "Line 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController(sharedStore: store)
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.preferencePollMinIntervalForTesting = 0

        var renderedPayloads: [String] = []
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done([
                    "active": kCFBooleanTrue!,
                    "paused": kCFBooleanTrue!,
                    "selected": kCFBooleanFalse!,
                    "copying": kCFBooleanFalse!,
                ], nil)
            } else {
                done(nil, nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { script, done in
            renderedPayloads.append(script)
            done(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()

        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isFileReadInFlightForTesting })
        vc.setWebViewLoadedForTesting(true)
        let renderExp = expectation(description: "initial render")
        vc.renderCurrentModeForTesting { _ in renderExp.fulfill() }
        wait(for: [renderExp], timeout: 4.0)
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)

        // Append waiting line AND change shared UI language on disk to zh-Hans!
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        handle.write(Data("WAITING_LINE_MUST_NOT_COMMIT\n".utf8))
        try handle.synchronize()

        let countBefore = renderedPayloads.count
        // Advance mtime explicitly so fingerprint detects the external preference write.
        try (["uiLanguage": "zh-Hans"] as NSDictionary).write(to: prefsURL)
        vc.triggerFollowPollTickForTesting()

        XCTAssertTrue(waitUntil(timeout: 4.0) {
            LocalizationManager.activeLanguage == "zh-Hans"
        }, "QS-11: Paused Follow must pick up external UI language change without requiring resume/reload")
        XCTAssertEqual(renderedPayloads.count, countBefore,
                       "QS-11: Paused Follow preference refresh must NOT commit waiting tail content")
    }

    // MARK: - QS-12 (P2): FeedbackReproduction rejects mid-read modified files

    func testQS12_FeedbackReproductionRejectsShortOrConcurrentRewrite() throws {
        // Stable read succeeds cleanly.
        let fileURL = isolation.rootDirectory.appendingPathComponent("qs12-stable.md")
        try "Stable content\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let snap = try FeedbackReproduction.document(fileURL)
        XCTAssertEqual(snap.source, "Stable content\n")

        // Verify BoundedFileReader.readWithRevision detects same-length in-place rewrite via beforeFinalStat.
        let mutatingURL = isolation.rootDirectory.appendingPathComponent("qs12-mutate.md")
        try "AAAA1111\n".write(to: mutatingURL, atomically: true, encoding: .utf8)
        let res = try BoundedFileReader.readWithRevision(
            mutatingURL,
            maxBytes: FeedbackReproduction.inputLimit,
            rejectSymlink: true,
            beforeFinalStat: {
                let h = try? FileHandle(forWritingTo: mutatingURL)
                try? h?.seek(toOffset: 0)
                h?.write(Data("BBBB2222\n".utf8))
                try? h?.synchronize()
                try? h?.close()
                // Bump mtime by +2s so same-second filesystems still observe revision change.
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(2)],
                    ofItemAtPath: mutatingURL.path
                )
            }
        )
        XCTAssertTrue(res.changedDuringRead, "QS-12: In-place rewrite during read must be flagged as changedDuringRead")
    }

    // MARK: - QS-13 (P2): Permission/I/O error after .absent transitions to .unavailable (trackReplies == false)

    func testQS13_PermissionErrorAfterAbsentReportsUnavailableNotVerifiedMissing() throws {
        let lockedDir = isolation.rootDirectory.appendingPathComponent("qs13-locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDir.path) }

        let plistURL = lockedDir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)

        // 1. Genuine missing file -> .verifiedMissing.
        XCTAssertEqual(store.verifiedBool(forKey: "feedbackFollowRepliesEnabled"), .verifiedMissing)

        // 2. Host writes opt-out, then directory becomes unreadable (chmod 000 -> EACCES on stat & open).
        try (["feedbackFollowRepliesEnabled": false] as NSDictionary).write(to: plistURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)

        // Guard against running as root where chmod 000 does not return EACCES.
        if geteuid() != 0 {
            XCTAssertEqual(store.verifiedBool(forKey: "feedbackFollowRepliesEnabled"), .unavailable,
                           "QS-13: EACCES after .absent must return .unavailable, never .verifiedMissing")

            let suite = "com.xykong.Markdown.test.qs13.\(UUID().uuidString)"
            isolatedDefaultSuites.append(suite)
            let prefs = AppearancePreference(sharedStore: store, localStore: UserDefaults(suiteName: suite)!, migrateFromAppGroup: false)
            let exp = expectation(description: "async follow-replies preference")
            var resolved: Bool?
            prefs.resolveFeedbackFollowRepliesEnabledAsync(timeout: 1.0) { val in
                resolved = val
                exp.fulfill()
            }
            wait(for: [exp], timeout: 3.0)
            XCTAssertEqual(resolved, false, "QS-13: Unverifiable preference must map to trackReplies == false")
        }
    }

    // MARK: - QS-14 & QS-15 (P2): Host handoff failure preserves replyTrackingPending, and stale host failure ignores superseded attempts

    @MainActor
    func testQS14_And_QS15_HostHandoffPreservesTrackingPendingAndRejectsStaleFailures() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let incident = ErrorIncident(kind: .renderer, source: .quicklook, phase: .failed)
        let draft = IncidentDraft(incident)

        var followUpHandlers: [(SearchLaunchOutcome) -> Void] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, done in
            if transport == .hostFollowUp {
                followUpHandlers.append(done)
            } else {
                done(.confirmed)
            }
        }

        // Open Quick Look fallback window with Retry Reply Tracking visible.
        ErrorFeedback.showDraft(draft, failed: false, bringForward: false, trackingPending: true)
        let win = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(win)
        XCTAssertFalse(win.hostHandoffRetryButtonForTesting.isHidden)
        XCTAssertEqual(win.hostHandoffRetryButtonForTesting.title, ErrorFeedback.text("Retry Reply Tracking"))

        // QS-14: Trigger My Feedback (A), let it fail -> shows Open My Feedback while retaining replyTrackingPending.
        ErrorFeedback.openFollowUp(incident)
        XCTAssertEqual(followUpHandlers.count, 1)
        followUpHandlers[0](.failed)
        XCTAssertEqual(win.hostHandoffRetryButtonForTesting.title, ErrorFeedback.text("Open My Feedback"))

        // Retry My Feedback (B) and confirm -> clears host failure and REVEALS Retry Reply Tracking again!
        ErrorFeedback.openFollowUp(incident)
        XCTAssertEqual(followUpHandlers.count, 2)
        followUpHandlers[1](.confirmed)
        XCTAssertFalse(win.hostHandoffRetryButtonForTesting.isHidden)
        XCTAssertEqual(win.hostHandoffRetryButtonForTesting.title, ErrorFeedback.text("Retry Reply Tracking"),
                       "QS-14: Clearing My Feedback host failure must restore unresolved Retry Reply Tracking")

        // QS-15: Reversed completion order without an open window: dispatch A, dispatch B, confirm B, then timeout A.
        let incident2 = ErrorIncident(kind: .mermaid, source: .quicklook, phase: .failed)
        let draft2 = IncidentDraft(incident2)
        var materialsHandlers: [(SearchLaunchOutcome) -> Void] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, done in
            if transport == .hostMaterials {
                materialsHandlers.append(done)
            } else {
                done(.confirmed)
            }
        }
        ErrorFeedback.prepareMaterials(draft2, skipConfirmation: true)
        draft2.notes = "Edited notes for attempt B"
        ErrorFeedback.prepareMaterials(draft2, skipConfirmation: true)
        XCTAssertEqual(materialsHandlers.count, 2)

        // Confirm B first, then deliver late timeout for A -> must NOT open a fallback window!
        materialsHandlers[1](.confirmed)
        materialsHandlers[0](.unconfirmedTimeout)
        XCTAssertNil(ErrorFeedback.windowForTesting(incidentID: incident2.id),
                     "QS-15: Stale older host failure after newer confirmation must NOT open a fallback window")
    }

    // MARK: - QS-16 (P2): Appearance change performs ZERO synchronous disk reads

    func testQS16_SetAppearancePerformsZeroSynchronousDiskReads() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("qs16-prefs.plist")
        try (["preferredAppearanceMode": "system"] as NSDictionary).write(to: prefsURL)
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false)
        let suite = "com.xykong.Markdown.test.qs16.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let history = SettingsHistoryStore(fileURL: isolation.rootDirectory.appendingPathComponent("qs16-history.json"))
        let prefs = AppearancePreference(
            sharedStore: store,
            localStore: UserDefaults(suiteName: suite)!,
            migrateFromAppGroup: false,
            history: history,
            reportSaveFailures: false
        )

        // Inject a stalled disk reader that would block if any synchronous disk reload were invoked.
        var syncReadTriggered = false
        store.diskDataReaderForTesting = { _ in
            syncReadTriggered = true
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        // Touch file mtime so any `snapshot()` call WOULD trigger `diskDataReaderForTesting`.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)],
            ofItemAtPath: prefsURL.path
        )

        prefs.setAppearance(.dark, source: .toolbar)
        XCTAssertEqual(prefs.currentMode, .dark)
        XCTAssertFalse(syncReadTriggered, "QS-16: setAppearance must perform ZERO synchronous disk reads on the caller thread")
    }

    // MARK: - QS-17 (P3): Concurrent feedbackURLWithMetadata builds synchronize urlBuildCountForTesting

    func testQS17_ConcurrentFeedbackURLBuildsSynchronizeCounter() {
        ErrorIncident.urlBuildCountForTesting = 0
        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let group = DispatchGroup()
        for _ in 0..<24 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                _ = incident.feedbackURLWithMetadata(includeDiagnostics: true, notes: "Concurrent note")
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertGreaterThanOrEqual(ErrorIncident.urlBuildCountForTesting, 24)
    }

    // MARK: - QS-18 (P3): ShortcutProbe flags malformed AX values on .success as inconclusive (exit 5)

    func testQS18_ShortcutProbeFlagsMalformedAXAttributeAndActionValuesAsErrors() {
        // Valid strings & actions
        let okRole = QuickLookShortcutProbeScanner.decodeStringAttribute(errorCode: 0, rawValue: "AXButton")
        XCTAssertEqual(okRole.value, "AXButton")
        XCTAssertFalse(okRole.axError)

        // Explicit absence (.noValue = -25212, .attributeUnsupported = -25205) is NOT an error
        XCTAssertFalse(QuickLookShortcutProbeScanner.decodeStringAttribute(errorCode: -25212, rawValue: nil).axError)
        XCTAssertFalse(QuickLookShortcutProbeScanner.decodeStringAttribute(errorCode: -25205, rawValue: nil).axError)
        XCTAssertFalse(QuickLookShortcutProbeScanner.decodeActionNames(errorCode: -25212, rawActions: nil).axError)

        // .success (0) with malformed non-string identifier or non-[String] action array MUST flag axError
        let badID = QuickLookShortcutProbeScanner.decodeStringAttribute(errorCode: 0, rawValue: NSNumber(value: 123))
        XCTAssertTrue(badID.axError, "QS-18: Non-string AX identifier on .success must flag axError")
        let badActions = QuickLookShortcutProbeScanner.decodeActionNames(errorCode: 0, rawActions: [1, 2, 3])
        XCTAssertTrue(badActions.axError, "QS-18: Non-[String] AX actions on .success must flag axError")

        // End-to-end scanner report returns inconclusive-scan (exit 5)
        let report = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 16,
            maxDepth: 4,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            checkFocus: { .unchanged },
            inspectNode: { _, _ in
                QuickLookShortcutProbeScanner.NodeResult(role: "AXButton", identifier: "", axErrorOccurred: badID.axError)
            },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )
        XCTAssertEqual(report.status, "inconclusive-scan")
        XCTAssertEqual(report.exitCode, 5)
        XCTAssertEqual(report.axErrorCount, 1)
    }

    // MARK: - QS-19 (P3): Fixed-width UTF-16 & UTF-32 tails invoke beforePostReadStabilityCheckForTesting

    func testQS19_FixedWidthUTFTailsInvokePostReadStabilityHookAndDetectRewrite() throws {
        for (label, bom, encoding) in [
            ("utf16le", Data([0xFF, 0xFE]), String.Encoding.utf16LittleEndian),
            ("utf32le", Data([0xFF, 0xFE, 0x00, 0x00]), String.Encoding.utf32LittleEndian),
        ] {
            let url = isolation.rootDirectory.appendingPathComponent("qs19-\(label).md")
            let body = String(repeating: "Line of text for tail stability check\n", count: 80)
            var encoded = bom
            encoded.append(try XCTUnwrap(body.data(using: encoding)))
            try encoded.write(to: url)

            var hookCalls = 0
            let snap = try PreviewFileReader.readTail(
                url,
                window: 256,
                rejectSymlink: true,
                beforePostReadStabilityCheckForTesting: {
                    hookCalls += 1
                    try? FileManager.default.setAttributes(
                        [.modificationDate: Date().addingTimeInterval(3)],
                        ofItemAtPath: url.path
                    )
                }
            )
            XCTAssertEqual(hookCalls, 1, "QS-19: \(label) tail reader must invoke beforePostReadStabilityCheckForTesting exactly once")
            XCTAssertTrue(snap.changedDuringRead, "QS-19: \(label) tail reader must detect revision drift injected by post-read hook")
        }
    }

    // MARK: - WR-02 Native Side: RendererErrorRegistry preserves immutable recoveryAction & rejects invalid values

    func testWR02_RendererErrorRegistryRecordsImmutableRecoveryActionAndRejectsInvalidValues() {
        let registry = RendererErrorRegistry()
        let gen = registry.scope.uuidString

        // 1. Ambiguous image recoveryAction = openDocument is frozen on record.
        let recOpen = registry.receive([
            "action": "record",
            "kind": "images",
            "generation": gen,
            "id": "1",
            "reason": "resourceUnavailable",
            "recoveryAction": "openDocument",
        ])
        XCTAssertEqual(recOpen?.incident.recoveryAction, .openDocument)

        // 2. Folder-eligible image recoveryAction = chooseImageFolder is frozen on record.
        let recFolder = registry.receive([
            "action": "record",
            "kind": "images",
            "generation": gen,
            "id": "2",
            "reason": "resourceUnavailable",
            "recoveryAction": "chooseImageFolder",
        ])
        XCTAssertEqual(recFolder?.incident.recoveryAction, .chooseImageFolder)

        // 3. Unknown recoveryAction is rejected by bridge validation.
        let recInvalid = registry.receive([
            "action": "record",
            "kind": "images",
            "generation": gen,
            "id": "3",
            "reason": "resourceUnavailable",
            "recoveryAction": "arbitraryShellCommand",
        ])
        XCTAssertNil(recInvalid)
    }
}
