import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round30MockUploadProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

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
        let (status, headers, data) = h(request)
        if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class Round30FakeSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    let lock = NSLock()
    var response: URLResponse?
    var receivedData = Data()
    var finished = false
    var failureError: Error?

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    func didReceive(_ response: URLResponse) {
        lock.lock(); self.response = response; lock.unlock()
    }

    func didReceive(_ data: Data) {
        lock.lock(); self.receivedData.append(data); lock.unlock()
    }

    func didFinish() {
        lock.lock(); self.finished = true; lock.unlock()
    }

    func didFailWithError(_ error: Error) {
        lock.lock(); self.failureError = error; lock.unlock()
    }
}

/// Isolated regression tests for Round 30 Wave R30-2 (Quick Look & Shared Core: Q-01..Q-24).
final class Round30SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r30-shared")
        Round30MockUploadProtocol.lock.lock()
        Round30MockUploadProtocol.handler = nil
        Round30MockUploadProtocol.lock.unlock()
        PreviewFileReader.headChunkReaderForTesting = nil
        WebRendererHost.beforePDFDestinationProbeHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = nil
        DestinationPublicationQueue.shared.expectationCaptureTimeoutForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        Round30MockUploadProtocol.lock.lock()
        Round30MockUploadProtocol.handler = nil
        Round30MockUploadProtocol.lock.unlock()
        PreviewFileReader.headChunkReaderForTesting = nil
        WebRendererHost.beforePDFDestinationProbeHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = nil
        DestinationPublicationQueue.shared.expectationCaptureTimeoutForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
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

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.test.r30.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeMockClient() -> FeedbackAttachmentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Round30MockUploadProtocol.self]
        return FeedbackAttachmentClient(configuration: config)
    }

    private func makeIsolatedPreviewController(
        defaults: UserDefaults? = nil,
        frame: NSRect = NSRect(x: 0, y: 0, width: 900, height: 640)
    ) -> PreviewViewController {
        let d = defaults ?? makeIsolatedDefaults()
        let store = SharedPreferenceStore(
            fileURL: isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist"),
            alwaysReload: false
        )
        let prefs = AppearancePreference(sharedStore: store, localStore: d, migrateFromAppGroup: false)
        let prev = PreviewViewController.defaultAppearancePreferencesProvider
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        let vc = PreviewViewController()
        PreviewViewController.defaultAppearancePreferencesProvider = prev
        vc.appearancePreferences = prefs
        vc.loadView()
        vc.view.frame = frame
        return vc
    }

    // MARK: - Q-01 (P1): Retrying an expired attachment preserves its own reviewed ZIP across 7-day sweep

    func testQ30_01_RetryingExpiredAttachmentPreservesPersistedZipAcrossSevenDaySweep() async throws {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("q01-jobs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.notes = "Expired job retry test"
        draft.materialContext = FeedbackMaterialContext(
            document: "# Original Captured Content\n",
            sample: nil,
            originalURL: nil,
            provenance: "captured",
            displayName: "orig.md"
        )
        draft.includeDocument = true
        let initialZip = try draft.prepareDocumentAttachment()
        let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)

        // Stage and seed an uploaded job whose server expiry passed 10 minutes ago (within the 1-hour grace window).
        let now = Date()
        let pastCreated = now.addingTimeInterval(-(7 * 86_400 + 600))
        let prepared = try FeedbackAttachmentJob.prepare(draft, zip: initialZip, expectedZipSHA256: zipSHA)
        let zipSize = try Data(contentsOf: prepared.zip).count
        var aged = prepared
        aged.created = pastCreated
        aged.uploadState = .uploaded
        aged.receipt = FeedbackAttachmentReceipt(
            id: String(repeating: "a", count: 64),
            url: nil,
            size: zipSize,
            sha256: zipSHA,
            delete_token: String(repeating: "d", count: 64),
            expires_at: Int(now.addingTimeInterval(-600).timeIntervalSince1970),
            visibility: "private"
        )
        try aged.save()
        let originalZipBytes = try Data(contentsOf: aged.zip)

        // Step 1: Server returns 404 for the old receipt -> marks job `.staged` with fresh `stagedRetryAt`.
        let client = makeMockClient()
        Round30MockUploadProtocol.lock.lock()
        Round30MockUploadProtocol.handler = { req in
            if req.httpMethod == "GET" {
                return (404, ["Content-Type": "application/json"], Data("{\"error\":\"not_found\"}".utf8))
            }
            return (500, [:], Data())
        }
        Round30MockUploadProtocol.lock.unlock()

        do {
            _ = try await FeedbackAttachmentCoordinator.shared.upload(
                incident: incident.id,
                expectedKey: aged.key,
                expectedSHA256: zipSHA,
                sharePublic: false,
                client: client,
                allowReplacementUpload: false
            )
            XCTFail("Expected existingReceiptMissing after 404")
        } catch FeedbackAttachmentError.existingReceiptMissing {
            // Expected
        }

        let after404 = try XCTUnwrap(try FeedbackAttachmentJob.load(incident.id))
        XCTAssertEqual(after404.uploadState, .staged)
        XCTAssertNotNil(after404.stagedRetryAt, "Q-01: 404 expiry must record a fresh local retry timestamp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: after404.zip.path))

        // Step 2: Retry passes the journal ZIP itself back into `prepare(...)`, which runs `pruneExpiredThrowing`.
        // The active job's ZIP MUST survive pruning and match the exact original reviewed bytes!
        let retried = try await FeedbackAttachmentCoordinator.shared.prepare(
            draft,
            zip: after404.zip,
            expectedZipSHA256: zipSHA,
            expectedRevocationGeneration: FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: retried.zip.path),
                      "Q-01: Active retried job ZIP must NOT be deleted by 7-day staged prune")
        XCTAssertEqual(try Data(contentsOf: retried.zip), originalZipBytes)
        XCTAssertEqual(retried.zipSHA256, zipSHA)

        // And a fresh prune sweep must ALSO preserve the retried job because `stagedRetryAt` is fresh.
        FeedbackAttachmentJob.pruneExpired(now: now.addingTimeInterval(60))
        XCTAssertNotNil(try FeedbackAttachmentJob.load(incident.id))
    }

    // MARK: - Q-02 (P1): Failed refresh invalidates obsolete stable file size and preserves >32 MiB routing for Find

    func testQ30_02_FailedRefreshInvalidatesStableSizeAndPreservesOverLimitForFind() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q02-grow.md")
        try "# Small initial doc\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        var searchDispatches = 0
        vc.searchDocumentOutcomeOpener = { _, completion in
            searchDispatches += 1
            completion(.confirmed)
        }
        vc.evalScriptRunnerForTesting = { _, completion in
            completion(true, nil)
        }

        let prepDone = expectation(description: "initial prepare")
        vc.preparePreviewOfFile(at: file) { err in
            XCTAssertNil(err)
            prepDone.fulfill()
        }
        wait(for: [prepDone], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.markCommittedVisibleRenderForTesting()

        // Replace with a sparse 40 MiB file where open+fstat succeed (publishing 40 MiB revision),
        // then the content read fails with EIO!
        let fd = open(file.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(ftruncate(fd, 40 * 1024 * 1024), 0)
        close(fd)

        PreviewFileReader.headChunkReaderForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }

        let reloadDone = expectation(description: "failing oversized reload")
        vc.triggerAutoPollReloadForTesting { outcome in
            XCTAssertEqual(outcome, .failed)
            reloadDone.fulfill()
        }
        wait(for: [reloadDone], timeout: 5.0)

        // Pressing Command-F while the failure persists MUST NOT launch the search broker using the obsolete small size!
        vc.triggerSearchRequestForTesting()
        let settled = waitUntil(timeout: 2.0) {
            vc.currentAllNoticesForTesting().contains { $0.failureKind == .previewLimitBeyondApp || $0.failureKind == .search }
        }
        XCTAssertEqual(searchDispatches, 0,
                       "Q-02: Failed 40 MiB refresh must invalidate obsolete small .stable size and block broker search launch")
        XCTAssertTrue(settled, "Q-02: Local oversized notice / Finder recovery must be presented instead")
    }

    // MARK: - Q-03 (P1): Post-upload metadata timeout clears busy text and offers Retry Reading Attachment

    func testQ30_03_PostUploadMetadataTimeoutClearsBusyTextAndOffersRetryReading() throws {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("q03-jobs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.notes = "Post-upload timeout test"
        draft.materialContext = FeedbackMaterialContext(
            document: "# Test Content\n",
            sample: nil,
            originalURL: nil,
            provenance: "captured",
            displayName: "q03.md"
        )
        draft.includeDocument = true

        let client = makeMockClient()
        Round30MockUploadProtocol.lock.lock()
        Round30MockUploadProtocol.handler = { req in
            if req.httpMethod == "GET" {
                return (404, ["Content-Type": "application/json"], Data("{\"error\":\"not_found\"}".utf8))
            }
            let body: Data
            if let stream = req.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&chunk, maxLength: chunk.count)
                    if n <= 0 { break }
                    buf.append(chunk, count: n)
                }
                body = buf
            } else {
                body = req.httpBody ?? Data()
            }
            let sha = FeedbackAttachmentClient.digest(body)
            let exp = Int(Date().addingTimeInterval(3600).timeIntervalSince1970)
            let receiptID = String(repeating: "3", count: 64)
            let deleteToken = String(repeating: "c", count: 64)
            let resp = """
            {"id":"\(receiptID)","size":\(body.count),"sha256":"\(sha)","delete_token":"\(deleteToken)","expires_at":\(exp),"visibility":"private","schema_version":2}
            """
            return (200, ["Content-Type": "application/json"], Data(resp.utf8))
        }
        Round30MockUploadProtocol.lock.unlock()

        var inspectCalls = 0
        var openedIssueForm = false
        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        win.attachmentClient = { client }
        win.openFeedback = { _ in openedIssueForm = true }
        win.metadataInspectorForTesting = { id in
            inspectCalls += 1
            // Post-upload inspection times out transiently after upload returns!
            if inspectCalls >= 3 {
                return .transientIOError(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            }
            return FeedbackAttachmentJob.inspectMetadata(id)
        }

        XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isPreparingForTesting && win.isSubmitEnabledForTesting })
        win.clickSubmitForTesting()

        XCTAssertTrue(waitUntil(timeout: 5.0) {
            !win.isUploadingOrDeletingForTesting && win.deleteAttachmentTitleForTesting == ErrorFeedback.text("Retry Reading Attachment")
        }, "Q-03: Post-upload transient metadata timeout must switch Delete button to Retry Reading Attachment")
        XCTAssertFalse(openedIssueForm, "Q-03: Issue form must not open when post-upload verification timed out")
        XCTAssertFalse(win.attachmentInfoTextForTesting.contains(ErrorFeedback.text("Uploading and verifying attachment…")),
                       "Q-03: Busy upload text must be replaced: \(win.attachmentInfoTextForTesting)")
        XCTAssertTrue(win.statusTextForTesting.contains(ErrorFeedback.text("Retry Reading Attachment")),
                      "Q-03: Status banner must explain upload acceptance and Retry Reading Attachment: \(win.statusTextForTesting)")
    }

    // MARK: - Q-04 (P1) & Q-16 (P2): Modal timeout preserves unconfirmed flag + operationID; modal forwards trackingPending

    func testQ30_04_And_Q30_16_ModalTimeoutPreservesUnconfirmedFlagAndOperationIDAndTrackingPending() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }

        // Part A (Q-04): Delayed modal report preserves `unconfirmed` status and same operationID on untouched retry.
        var sentRequests: [IncidentFeedbackRequest] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, _, finish in
            if let req = IncidentFeedbackRequest.decode(data) {
                sentRequests.append(req)
            }
            finish(.unconfirmedTimeout)
        }

        // Mirror `ErrorFeedback.present(...)` modal report callback (which freezes default notes and wires both
        // `onDeliveryFailure(..., unconfirmed:)` and `onTrackingPending`).
        let inc4 = ErrorIncident(kind: .usageSettings, source: .quicklook, stage: "usage-disable")
        let modalDraft = IncidentDraft(inc4)
        modalDraft.prepareDefaultContent()
        ErrorFeedback.report(
            modalDraft,
            onDeliveryFailure: { failedDraft, unconfirmed in
                ErrorFeedback.showDraft(failedDraft, failed: true, unconfirmed: unconfirmed)
            },
            onTrackingPending: { pendingDraft in
                ErrorFeedback.showDraft(pendingDraft, failed: false, trackingPending: true)
            }
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { sentRequests.count == 1 })
        let fallbackWin = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: inc4.id))
        openedWindows.append(fallbackWin)
        XCTAssertTrue(
            fallbackWin.statusTextForTesting.contains(ErrorFeedback.text("Could not confirm opening the feedback page in time. If the GitHub page did not open in your browser, copy the report or try again.")),
            "Q-04: Fallback window must show unconfirmed timeout guidance instead of hard failure: \(fallbackWin.statusTextForTesting)"
        )
        // Untouched retry MUST reuse the exact same operationID because notes were frozen before first dispatch!
        fallbackWin.clickSubmitForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { sentRequests.count == 2 })
        XCTAssertEqual(sentRequests[0].operationID, sentRequests[1].operationID,
                       "Q-04: Untouched retry after unconfirmed modal timeout must keep the identical operationID")
        XCTAssertEqual(sentRequests[0].notes, sentRequests[1].notes)

        // Real user edit MUST mint a new operationID!
        fallbackWin.simulateNotesEditForTesting(sentRequests[0].notes + "\nAdded detail")
        fallbackWin.clickSubmitForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { sentRequests.count == 3 })
        XCTAssertNotEqual(sentRequests[0].operationID, sentRequests[2].operationID,
                          "Q-04: Retry after a real user edit must mint a new operationID")

        // Part B (Q-16): Modal `.confirmedTrackingPending` opens report window in pending reply-tracking state with Retry Reply Tracking.
        ErrorFeedback.followRepliesEnabled = { true }
        let inc16 = ErrorIncident(kind: .usageSettings, source: .quicklook, stage: "usage-disable")
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in
            finish(.confirmedTrackingPending)
        }
        let draft16 = IncidentDraft(inc16)
        draft16.prepareDefaultContent()
        ErrorFeedback.report(
            draft16,
            onDeliveryFailure: { failedDraft, unconfirmed in
                ErrorFeedback.showDraft(failedDraft, failed: true, unconfirmed: unconfirmed)
            },
            onTrackingPending: { pendingDraft in
                ErrorFeedback.showDraft(pendingDraft, failed: false, trackingPending: true)
            }
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { ErrorFeedback.windowForTesting(incidentID: inc16.id) != nil })
        let pendingWin = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: inc16.id))
        openedWindows.append(pendingWin)
        XCTAssertTrue(
            pendingWin.statusTextForTesting.contains("reply tracking"),
            "Q-16: Modal confirmedTrackingPending must surface pending reply-tracking warning: \(pendingWin.statusTextForTesting)"
        )
        XCTAssertFalse(pendingWin.hostHandoffRetryButtonForTesting.isHidden)
        XCTAssertEqual(pendingWin.hostHandoffRetryButtonForTesting.title, ErrorFeedback.text("Retry Reply Tracking"))
    }

    // MARK: - Q-05 (P2): Follow suspension after 3 failed status probes pauses automatic refresh for small zero-offset files too

    func testQ30_05_FollowSuspensionByStatusProbeFailurePausesSmallZeroOffsetPolling() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q05-small.md")
        try "Line 1\nLine 2\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        vc.evalScriptRunnerForTesting = { script, completion in
            if script.contains("quickLookFollowStatus") {
                completion(nil, NSError(domain: "WKError", code: 4))
            } else {
                completion(true, nil)
            }
        }
        let prepDone = expectation(description: "prepare small doc")
        vc.preparePreviewOfFile(at: file) { err in
            XCTAssertNil(err)
            prepDone.fulfill()
        }
        wait(for: [prepDone], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.markCommittedVisibleRenderForTesting()
        XCTAssertEqual(vc.windowStartByteForTesting, 0, "Precondition: small file starts at byte 0")

        // Enable Follow and fail 3 consecutive status probes.
        vc.resumeFollowingForTesting()
        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
            _ = waitUntil(timeout: 1.0) { !vc.isFollowPollBusyForTesting }
        }
        XCTAssertFalse(vc.isFollowEnabledForTesting, "Follow should be suspended after 3 status probe failures")

        // Append a new line while the renderer is responsive again; automatic poll MUST stay paused!
        var reloadReads = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            reloadReads += 1
            return nil
        }
        try "Line 1\nLine 2\nLine 3\n".write(to: file, atomically: true, encoding: .utf8)
        vc.triggerPollForChangesForTesting()
        _ = waitUntil(timeout: 0.4) { reloadReads > 0 }
        XCTAssertEqual(reloadReads, 0,
                       "Q-05: Automatic poll must stay paused under 'Live updates stopped' even when windowStartByte == 0")
    }

    // MARK: - Q-06 (P2): Cancelled initial Find on renderer loss must not fire on later Reload

    func testQ30_06_CancelledInitialFindOnRendererLossDoesNotRunOnLaterReload() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q06-find.md")
        try "# Small Document\nFind me\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        var searchDispatches = 0
        vc.searchDocumentOutcomeOpener = { _, completion in
            searchDispatches += 1
            completion(.confirmed)
        }
        let blockMetadata = DispatchSemaphore(value: 0)
        let enteredMetadata = expectation(description: "entered metadata lookup")
        vc.metadataLookupForTesting = { url in
            enteredMetadata.fulfill()
            _ = blockMetadata.wait(timeout: .now() + 3.0)
            return (false, url.standardizedFileURL.path)
        }

        let prepDone = expectation(description: "prepare completed on renderer loss")
        vc.preparePreviewOfFile(at: file) { _ in
            prepDone.fulfill()
        }
        wait(for: [enteredMetadata], timeout: 3.0)

        // Press Command-F while initial preparation's metadata lookup is blocked.
        vc.triggerSearchRequestForTesting()

        // WebContent terminates before metadata lookup finishes -> cancels read and settles pending Find!
        let activeWV = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? WKWebView }.first)
        vc.webViewWebContentProcessDidTerminate(activeWV)
        wait(for: [prepDone], timeout: 3.0)
        blockMetadata.signal()

        // Storage recovers and user reloads the same file -> old cancelled Find MUST NOT fire!
        vc.metadataLookupForTesting = nil
        vc.asyncScriptRunnerForTesting = { _, done in
            DispatchQueue.main.async { done(.success(["status": ["status": "completed"]])) }
        }
        vc.deliverRendererReadyHandshakeForTesting()
        let reloadDone = expectation(description: "manual reload succeeds")
        vc.triggerManualReloadForTesting { _ in
            reloadDone.fulfill()
        }
        wait(for: [reloadDone], timeout: 5.0)
        _ = waitUntil(timeout: 0.3) { searchDispatches > 0 }
        XCTAssertEqual(searchDispatches, 0,
                       "Q-06: Cancelled initial Find during blocked metadata lookup must not unexpectedly run on a later Reload")
    }

    // MARK: - Q-07 (P2): LocalSchemeHandler binds ?v=<renderVersion> to staged generation so commit only retires old waiters

    func testQ30_07_LocalSchemeHandlerBindsStagedVersionAndOnlyRetiresOldGenerationWaiter() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q07-imgs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let img = dir.appendingPathComponent("chart.png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        try pngBytes.write(to: img)
        let canonicalDir = dir.resolvingSymlinksInPath()
        let canonicalImg = img.resolvingSymlinksInPath()
        var st = stat()
        XCTAssertEqual(lstat(canonicalImg.path, &st), 0)
        let auth = AuthorizedLocalResource(
            canonicalURL: canonicalImg,
            trustedRootURL: canonicalDir,
            relativeComponents: ["chart.png"],
            identity: FileIdentity(device: st.st_dev, inode: st.st_ino),
            size: UInt64(pngBytes.count),
            mimeType: "image/png",
            modifiedSec: st.st_mtimespec.tv_sec,
            modifiedNsec: st.st_mtimespec.tv_nsec
        )

        let handler = LocalSchemeHandler()
        _ = handler.setAuthorizedResources([auth], baseDirectory: canonicalDir, renderVersion: 1)
        let stagedGen = handler.stageAuthorizedResources([auth], baseDirectory: canonicalDir, renderVersion: 2)

        let readGate = DispatchSemaphore(value: 0)
        let bothReadsStarted = expectation(description: "both generation reads started")
        bothReadsStarted.expectedFulfillmentCount = 2
        handler.readResourceOverride = { _, _, isCancelled in
            bothReadsStarted.fulfill()
            _ = readGate.wait(timeout: .now() + 3.0)
            if isCancelled() { throw CocoaError(.userCancelled) }
            return pngBytes
        }

        let dummyWebView = WKWebView(frame: .zero)
        let oldTask = Round30FakeSchemeTask(url: URL(string: "local-md://\(canonicalImg.path)?v=1")!)
        let newTask = Round30FakeSchemeTask(url: URL(string: "local-md://\(canonicalImg.path)?v=2")!)

        handler.webView(dummyWebView, start: oldTask)
        handler.webView(dummyWebView, start: newTask)
        wait(for: [bothReadsStarted], timeout: 3.0)

        // Commit staged renderVersion 2 while both reads are in flight!
        _ = handler.commitStagedResources(generation: stagedGen)
        readGate.signal()
        readGate.signal()

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            oldTask.failureError != nil && newTask.finished
        }, "Q-07: Only old page waiter (?v=1) should be cancelled while staged candidate (?v=2) finishes cleanly")
        XCTAssertEqual((oldTask.failureError as? CocoaError)?.code, .userCancelled)
        XCTAssertNil(newTask.failureError)
        XCTAssertEqual(newTask.receivedData, pngBytes)
    }

    // MARK: - Q-08 (P2): Fast font-size reversal (14 -> 18 -> 14) invalidates stale 18 callback and restores 14

    func testQ30_08_FastFontSizeReversalInvalidatesInFlightUpdateAndRestoresOriginalSize() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q08-font-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("q08-font.md")
        try "# Font Size Reversal\n".write(to: file, atomically: true, encoding: .utf8)

        let prefsURL = dir.appendingPathComponent("q08-prefs.plist")
        try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": 14.0, "showCopyButtons": true],
            format: .xml,
            options: 0
        ).write(to: prefsURL, options: .atomic)
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: false)
        let prefs = AppearancePreference(sharedStore: store, localStore: makeIsolatedDefaults(), migrateFromAppGroup: false)

        let prev = PreviewViewController.defaultAppearancePreferencesProvider
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        let vc = PreviewViewController()
        PreviewViewController.defaultAppearancePreferencesProvider = prev
        vc.appearancePreferences = prefs
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
        vc.setWebViewLoadedForTesting(true)

        var renderCount = 0
        vc.asyncScriptRunnerForTesting = { _, done in
            renderCount += 1
            DispatchQueue.main.async { done(.success(["status": ["status": "completed"]])) }
        }
        var fontCallbacks: [(fontSize: Double, reply: (Any?, Error?) -> Void)] = []
        vc.evalScriptRunnerForTesting = { script, completion in
            if script.contains("setFontSize(18") {
                fontCallbacks.append((18.0, completion))
            } else if script.contains("setFontSize(14") {
                fontCallbacks.append((14.0, completion))
            } else {
                completion(true, nil)
            }
        }

        let prepDone = expectation(description: "prepare font doc")
        vc.preparePreviewOfFile(at: file) { err in
            XCTAssertNil(err)
            prepDone.fulfill()
        }
        wait(for: [prepDone], timeout: 5.0)
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderCount >= 1 })
        if let initialStaged = vc.stagedCommittedSnapshotInfoForTesting {
            vc.handleDOMCommittedForTesting(generation: initialStaged.generation, renderVersion: initialStaged.renderVersion)
        }
        XCTAssertEqual(vc.lastSubmittedRenderingPreferencesForTesting?.fontSize, 14.0)

        // Step 1: Preference changes to 18 (revision N) -> JS setFontSize(18) in flight.
        try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": 18.0, "showCopyButtons": true],
            format: .xml,
            options: 0
        ).write(to: prefsURL, options: .atomic)
        let r1 = expectation(description: "refresh 18")
        store.refreshAsyncWithRevision(timeout: 2.0) { _, _, _, _ in r1.fulfill() }
        wait(for: [r1], timeout: 3.0)
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { fontCallbacks.contains { $0.fontSize == 18.0 } },
                      "Expected in-flight setFontSize(18)")

        // Step 2: Before 18 replies, preference reverses back to 14 -> MUST invalidate 18 and send 14!
        try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": 14.0, "showCopyButtons": true],
            format: .xml,
            options: 0
        ).write(to: prefsURL, options: .atomic)
        let r2 = expectation(description: "refresh 14")
        store.refreshAsyncWithRevision(timeout: 2.0) { _, _, _, _ in r2.fulfill() }
        wait(for: [r2], timeout: 3.0)
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { fontCallbacks.contains { $0.fontSize == 14.0 } },
                      "Q-08: Fast 14 -> 18 -> 14 reversal must issue setFontSize(14) rather than short-circuiting")

        // Step 3: Late reply from stale 18 arrives FIRST, then 14 replies. Final submitted size MUST be 14!
        let reply18 = try XCTUnwrap(fontCallbacks.first { $0.fontSize == 18.0 }?.reply)
        let reply14 = try XCTUnwrap(fontCallbacks.first { $0.fontSize == 14.0 }?.reply)
        reply18(true, nil)
        reply14(true, nil)

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            vc.lastSubmittedRenderingPreferencesForTesting?.fontSize == 14.0
        }, "Q-08: Stale 18 reply must be ignored and submitted font size must remain 14")
    }

    // MARK: - Q-09 (P2): In-place toolbar theme toggle updates future incidents without mutating recorded ones

    func testQ30_09_InPlaceThemeToggleUpdatesFutureIncidentSettingsWithoutMutatingExisting() throws {
        let registry = RendererErrorRegistry()
        _ = registry.beginDocument()
        registry.captureSettingsOverrides = { ["preferredAppearanceMode": "system"] }

        let beforeIncident = registry.nativeFailure(.search, stage: "preflight-size")
        XCTAssertEqual(beforeIncident.settings["preferredAppearanceMode"], "system")

        // In-place Quick Look toolbar switch to Light updates future incidents without altering `beforeIncident`.
        registry.updateCurrentPreferredAppearanceMode(AppearanceMode.light.rawValue)
        let afterIncident = registry.nativeFailure(.search, stage: "preflight-size")
        XCTAssertEqual(beforeIncident.settings["preferredAppearanceMode"], "system",
                       "Q-09: Already-recorded incident must remain immutable")
        XCTAssertEqual(afterIncident.settings["preferredAppearanceMode"], "light",
                       "Q-09: New failure after in-place toolbar theme toggle must capture updated appearance")
        XCTAssertNotEqual(beforeIncident.id, afterIncident.id,
                          "Q-09: Deduplication key must reflect the new appearance mode")
    }

    // MARK: - Q-10 (P2): Switching to Source or compact refreshes truncation notice guidance in all 6 locales

    func testQ30_10_SwitchToSourceAndCompactRefreshesTruncationNoticeGuidanceAcrossAllSixLocales() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q10-large.md")
        try "# Truncated preview\n".write(to: file, atomically: true, encoding: .utf8)

        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        for locale in locales {
            LocalizationManager.apply(languageCode: locale)
            let vc = makeIsolatedPreviewController()
            vc.evalScriptRunnerForTesting = { _, completion in completion(true, nil) }
            let prepDone = expectation(description: "prepare \(locale)")
            vc.preparePreviewOfFile(at: file) { err in
                XCTAssertNil(err)
                prepDone.fulfill()
            }
            wait(for: [prepDone], timeout: 5.0)
            vc.setWebViewLoadedForTesting(true)
            vc.setPendingMarkdownForTesting("# Truncated\n", truncated: true, fileSize: 3 * 1024 * 1024)
            vc.markCommittedVisibleRenderForTesting()

            let initialNotice = try XCTUnwrap(vc.currentLimitNoticesForTesting().first)
            let initialIncidentID = initialNotice.incidentForTesting.id

            // Switch Preview -> Source: Follow becomes ineligible, guidance must update to openInAppGuidance!
            vc.toggleViewModeForTesting()
            let afterSourceNotice = try XCTUnwrap(vc.currentLimitNoticesForTesting().first)
            XCTAssertEqual(afterSourceNotice.incidentForTesting.id, initialIncidentID,
                           "Q-10 (\(locale)): Switching to Source must preserve the existing incident")
            XCTAssertEqual(afterSourceNotice.guidanceKeyForTesting, PreviewLimitNotice.openInAppGuidance,
                           "Q-10 (\(locale)): Switching to Source must update guidance key so hidden Follow button is not referenced")

            // Switch back to Preview and then expanded -> compact: compact also hides Follow!
            vc.toggleViewModeForTesting()
            vc.view.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
            vc.triggerUpdatePreviewModeForTesting()
            let afterCompactNotice = try XCTUnwrap(vc.currentLimitNoticesForTesting().first)
            XCTAssertEqual(afterCompactNotice.guidanceKeyForTesting, PreviewLimitNotice.openInAppGuidance,
                           "Q-10 (\(locale)): Switching expanded -> compact must refresh guidance key")
        }
    }

    // MARK: - Q-11 (P2) & Q-12 (P2): Coalesce duplicate Open launches, ignore dismissed timeouts, capture open-document incident

    func testQ30_11_And_Q30_12_OpenInFluxMarkdownCoalescesDuplicatesIgnoresDismissedTimeoutsAndCapturesOpenDocumentIncident() throws {
        let file = isolation.rootDirectory.appendingPathComponent("q11-open.md")
        try "# Truncated 3 MiB doc\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        var openCompletions: [(SearchLaunchOutcome) -> Void] = []
        vc.readingDocumentOutcomeOpener = { _, completion in
            openCompletions.append(completion)
        }
        let prepDone = expectation(description: "prepare q11")
        vc.preparePreviewOfFile(at: file) { err in
            XCTAssertNil(err)
            prepDone.fulfill()
        }
        wait(for: [prepDone], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.setPendingMarkdownForTesting("# Truncated\n", truncated: true, fileSize: 3 * 1024 * 1024)
        vc.markCommittedVisibleRenderForTesting()

        let limitNotice = try XCTUnwrap(vc.currentLimitNoticesForTesting().first)
        XCTAssertEqual(limitNotice.failureKind, .previewLimit)

        // Click Open in FluxMarkdown TWICE before first reply -> MUST coalesce into ONE broker request!
        limitNotice.performPrimaryRecoveryForTesting()
        limitNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(openCompletions.count, 1, "Q-11: Repeated Open activations while active must coalesce into one XPC request")

        // Let the first request time out -> Q-12: attaches a fresh open-document timeout incident (NOT .previewLimit!).
        openCompletions[0](.unconfirmedTimeout)
        let noticesAfterTimeout = vc.currentAllNoticesForTesting()
        let timeoutNotice = try XCTUnwrap(noticesAfterTimeout.first { $0.incidentForTesting.stage == "open-document" },
                                          "Q-12: Open timeout must create a fresh incident with stage 'open-document'")
        XCTAssertEqual(timeoutNotice.incidentForTesting.kind, .fileRead)
        XCTAssertEqual(timeoutNotice.incidentForTesting.phase, .timeout)
        XCTAssertNotEqual(timeoutNotice.incidentForTesting.id, limitNotice.incidentForTesting.id,
                          "Q-12: Timeout incident must not reuse the original truncation incident")
        XCTAssertTrue(noticesAfterTimeout.contains { $0.incidentForTesting.id == limitNotice.incidentForTesting.id },
                      "Q-12: Original truncation notice must remain accessible")

        // Now start a second launch, dismiss the limit notice before completion, and fire timeout -> MUST be ignored!
        limitNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(openCompletions.count, 2)
        if let closeBtn = findButton(in: limitNotice, titleContains: ErrorFeedback.text("Close")) {
            closeBtn.performClick(nil)
        }
        let countBeforeLateTimeout = vc.currentAllNoticesForTesting().count
        openCompletions[1](.unconfirmedTimeout)
        XCTAssertEqual(vc.currentAllNoticesForTesting().count, countBeforeLateTimeout,
                       "Q-11: Completion for a dismissed reading launch must be ignored")
    }

    // MARK: - Q-13 (P2): Superseded PDF export checks supersession before prompt and holds drain until cleanup

    func testQ30_13_SupersededPDFExportChecksSupersessionBeforePromptAndHoldsDrainUntilCleanup() throws {
        let queue = DestinationPublicationQueue()
        let target = isolation.rootDirectory.appendingPathComponent("q13-export.pdf")
        try Data("existing".utf8).write(to: target)

        let ticketA = queue.reserveTicket(for: target)
        let ticketB = queue.reserveTicket(for: target)

        // B finishes first, advancing high-water mark past A.
        let bDone = expectation(description: "B finishes")
        queue.enqueueConfirmedWriteWithExpectation(ticket: ticketB, to: target) { _, _, _, done in
            done(.succeeded, PrivateFileWriter.lstatRevision(at: target))
            bDone.fulfill()
        }
        wait(for: [bDone], timeout: 3.0)

        // Now A enqueues (already superseded). Drain MUST wait until A calls its `done` callback!
        let aEntered = expectation(description: "A entered")
        let allowACleanupFinish = DispatchSemaphore(value: 0)
        var aSawSuperseded = false
        var promptCalled = false
        queue.enqueueConfirmedWriteWithExpectation(ticket: ticketA, to: target) { isSuperseded, exp, selfPub, done in
            aSawSuperseded = isSuperseded()
            aEntered.fulfill()
            if !aSawSuperseded {
                _ = queue.resolveEffectiveExpectationOffMain(
                    targetURL: target,
                    expectation: exp,
                    selfPublishedRevision: selfPub,
                    hostWindow: nil,
                    confirmationProvider: { _, _ in
                        promptCalled = true
                        return false
                    }
                )
            }
            _ = allowACleanupFinish.wait(timeout: .now() + 3.0)
            done(.superseded, nil)
        }
        wait(for: [aEntered], timeout: 3.0)
        XCTAssertTrue(aSawSuperseded)
        XCTAssertFalse(promptCalled, "Q-13: Superseded export must not prompt for replacement confirmation")

        // Verify drain DOES NOT complete while A is still cleaning up!
        var earlyDrainResult: Bool?
        let earlyDrainExp = expectation(description: "early drain times out")
        queue.flushPendingWritesAsync(timeout: 0.15) { drained in
            earlyDrainResult = drained
            earlyDrainExp.fulfill()
        }
        wait(for: [earlyDrainExp], timeout: 2.0)
        XCTAssertEqual(earlyDrainResult, false,
                       "Q-13: Queue must NOT report drained while superseded ticket A is still cleaning up")

        allowACleanupFinish.signal()
        var finalDrainResult: Bool?
        let finalDrainExp = expectation(description: "final drain completes")
        queue.flushPendingWritesAsync(timeout: 3.0) { drained in
            finalDrainResult = drained
            finalDrainExp.fulfill()
        }
        wait(for: [finalDrainExp], timeout: 4.0)
        XCTAssertEqual(finalDrainResult, true,
                       "Q-13: Queue must drain cleanly once superseded ticket A signals completion")
    }

    // MARK: - Q-14 (P2): Receipt ID conflict durably blocks Continue across consecutive 200 responses until Delete

    func testQ30_14_ReceiptIDConflictDurablyBlocksContinueAcrossRepeated200ResponsesUntilDelete() async throws {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("q14-jobs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.notes = "Conflict test"
        draft.materialContext = FeedbackMaterialContext(document: "# Conflict\n", sample: nil, originalURL: nil, provenance: "captured", displayName: "c.md")
        draft.includeDocument = true
        let zip = try draft.prepareDocumentAttachment()
        let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)
        let zipBytes = try Data(contentsOf: zip)

        var job = try FeedbackAttachmentJob.prepare(draft, zip: zip, expectedZipSHA256: zipSHA)
        job.uploadState = .uploaded
        let idA = String(repeating: "a", count: 64)
        let tokA = String(repeating: "1", count: 64)
        let idB = String(repeating: "b", count: 64)
        let tokB = String(repeating: "2", count: 64)
        job.receipt = FeedbackAttachmentReceipt(
            id: idA,
            url: nil,
            size: zipBytes.count,
            sha256: zipSHA,
            delete_token: tokA,
            expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
            visibility: "private"
        )
        try job.save()

        // Server returns valid HTTP 200 for a DIFFERENT receipt ID `idB` on BOTH first and second calls.
        let client = makeMockClient()
        let expTs = Int(Date().addingTimeInterval(3600).timeIntervalSince1970)
        Round30MockUploadProtocol.lock.lock()
        Round30MockUploadProtocol.handler = { _ in
            let resp = """
            {"id":"\(idB)","size":\(zipBytes.count),"sha256":"\(zipSHA)","delete_token":"\(tokB)","expires_at":\(expTs),"visibility":"private","schema_version":2}
            """
            return (200, ["Content-Type": "application/json"], Data(resp.utf8))
        }
        Round30MockUploadProtocol.lock.unlock()

        // First upload call detects mismatch and sets durable `receiptIDConflictDetected = true`.
        do {
            _ = try await FeedbackAttachmentCoordinator.shared.upload(
                incident: incident.id,
                expectedKey: job.key,
                expectedSHA256: zipSHA,
                sharePublic: false,
                client: client
            )
            XCTFail("Expected existingReceiptMismatch on first 200 with att_B")
        } catch FeedbackAttachmentError.existingReceiptMismatch {
            // Expected
        }
        let persisted = try XCTUnwrap(try FeedbackAttachmentJob.load(incident.id))
        XCTAssertEqual(persisted.receiptIDConflictDetected, true)

        // Second consecutive upload call MUST STILL reject with existingReceiptMismatch (NOT return B as .matched!).
        do {
            _ = try await FeedbackAttachmentCoordinator.shared.upload(
                incident: incident.id,
                expectedKey: job.key,
                expectedSHA256: zipSHA,
                sharePublic: false,
                client: client
            )
            XCTFail("Q-14: Second consecutive retry after receipt ID conflict must remain durably blocked until Delete")
        } catch FeedbackAttachmentError.existingReceiptMismatch {
            // Expected
        }

        // Verify IncidentReportWindow also disables Continue for this persisted conflict job.
        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isPreparingForTesting && !win.isSubmitEnabledForTesting },
                      "Q-14: IncidentReportWindow must block Continue while receiptIDConflictDetected is true")
    }

    // MARK: - Q-15 (P2): Missing linked resource clears busy status and preserves source document

    func testQ30_15_MissingLinkedResourceClearsBusyStatusAndPreservesSourceDocument() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q15-res-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdFile = dir.appendingPathComponent("doc.md")
        let imgFile = dir.appendingPathComponent("diagram.png")
        try "![Diagram](diagram.png)\n".write(to: mdFile, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]).write(to: imgFile)

        let incident = ErrorIncident(kind: .images, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(
            document: "![Diagram](diagram.png)\n",
            sample: nil,
            originalURL: mdFile,
            provenance: "captured",
            displayName: "doc.md"
        )
        draft.attachmentResources = [imgFile]
        draft.includeDocument = true

        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        win.metadataInspectorForTesting = { _ in .absent }
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isPreparingForTesting && win.isRevealEnabledForTesting })

        // Move the linked image away BEFORE clicking Continue.
        try FileManager.default.removeItem(at: imgFile)
        win.clickSubmitForTesting()

        let expectedMsg = ErrorFeedback.text("A selected linked resource file could not be read. Reselect or remove unavailable resources, or uncheck the attachment to continue.")
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            win.statusTextForTesting == expectedMsg
        }, "Q-15: Missing linked resource must clear busy status with resource-specific guidance; got: \(win.statusTextForTesting)")
        XCTAssertFalse(win.statusTextForTesting.contains(ErrorFeedback.text("Preparing current document…")))
        XCTAssertFalse(win.attachmentInfoTextForTesting.contains(ErrorFeedback.text("Current document unavailable")),
                       "Q-15: Must NOT claim the intact source document is unavailable: \(win.attachmentInfoTextForTesting)")
        XCTAssertNotNil(draft.materialContext?.document, "Q-15: Source document must remain intact")
    }

    // MARK: - Q-17 (P2): Opening Quick Look fallback does not mutate cached draft's includeDocument for later host review

    func testQ30_17_QuickLookFallbackDoesNotMutateCachedDraftIncludeDocumentForLaterHostReview() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }

        let incident = ErrorIncident(kind: .mermaid, source: .quicklook)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(
            document: "```mermaid\ngraph TD\nA-->B\n```\n",
            sample: "graph TD\nA-->B\n",
            originalURL: nil,
            provenance: "captured",
            displayName: "chart.md"
        )
        XCTAssertTrue(draft.includeDocument, "Precondition: captured document starts included")

        // Open Quick Look fallback window (simulating host materials handoff failure) and close it unchanged.
        ErrorFeedback.showDraft(
            draft,
            failed: false,
            hostHandoffFailure: ErrorFeedback.QuickLookHostHandoffFailure(action: .hostMaterials, outcome: .failed)
        )
        let fallbackWin = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(fallbackWin)
        XCTAssertTrue(fallbackWin.isQuickLookFallback)
        XCTAssertFalse(fallbackWin.includeDocumentStateForTesting, "Fallback UI hides/disables attachment checkbox locally")
        XCTAssertTrue(draft.includeDocument, "Q-17: Creating Quick Look fallback must NOT mutate draft.includeDocument")
        XCTAssertFalse(draft.hasExplicitIncludeDocumentChoice,
                       "Q-17: Creating Quick Look fallback must NOT mark an explicit user exclusion")
        fallbackWin.close()

        // Now inspect the same error -> host review MUST still send document transfer (.hostDocumentReview)!
        var observedTransport: ErrorFeedback.QuickLookFeedbackTransport?
        var observedIncludeDoc: Bool?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            observedTransport = transport
            if let req = IncidentFeedbackRequest.decode(data) {
                observedIncludeDoc = req.includeDocument
            } else if let transfer = try? JSONDecoder().decode(IncidentDocumentTransfer.self, from: data) {
                observedIncludeDoc = transfer.request.includeDocument
            }
            finish(.confirmed)
        }
        let inspectDraft = IncidentDraft(incident)
        inspectDraft.materialContext = draft.materialContext
        ErrorFeedback.report(inspectDraft, review: true)
        XCTAssertTrue(waitUntil(timeout: 3.0) { observedTransport != nil })
        XCTAssertEqual(observedTransport, .hostDocumentReview,
                       "Q-17: Subsequent explicit inspection must still transfer captured document instead of dropping to metadata-only .hostReview")
        XCTAssertEqual(observedIncludeDoc, true)
    }

    // MARK: - Q-18 (P2): Evicted renderer excerpt carries `excerptExpired` reason to host window

    func testQ30_18_EvictedRendererExcerptCarriesExcerptExpiredReasonToHostWindow() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let registry = RendererErrorRegistry()
        _ = registry.beginDocument()
        registry.sourceContext = { ("# Doc\nline 2\n", nil) }
        let scope = registry.scope.uuidString

        // Record 101 distinct renderer errors so error "1" is evicted with contextExpired = true.
        for i in 1...101 {
            registry.handle([
                "action": "record",
                "kind": "mermaid",
                "generation": scope,
                "id": "\(i)",
                "lineStart": 1,
                "lineEnd": 2
            ])
        }

        // Inspect evicted error "1" from Quick Look -> verify request carries `materialUnavailableReason == "excerptExpired"`.
        var sentPayload: Data?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            XCTAssertEqual(transport, .hostReview)
            sentPayload = data
            finish(.confirmed)
        }
        registry.handle([
            "action": "inspect",
            "kind": "mermaid",
            "generation": scope,
            "id": "1"
        ])
        let payload = try XCTUnwrap(sentPayload, "Q-18: Inspecting evicted error must dispatch a review request")
        let decoded = try XCTUnwrap(IncidentFeedbackRequest.decode(payload))
        XCTAssertEqual(decoded.materialUnavailableReason, "excerptExpired",
                       "Q-18: Evicted excerpt must carry bounded materialUnavailableReason = 'excerptExpired'")

        // Deliver that handoff request to the host side and verify the host window receives the localized notice!
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        let handoffDir = isolation.rootDirectory.appendingPathComponent("q18-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: handoffDir, withIntermediateDirectories: true)
        let handoff = IncidentFeedbackHandoff(request: decoded, createdAt: Date())
        let token = try handoff.persist(in: handoffDir)
        let url = URL(string: "markdownpreview://report-error?handoff=\(token.uuidString)")!

        var receivedDraft: IncidentDraft?
        let handled = ErrorFeedback.receive(
            url,
            handoffDirectory: handoffDir,
            reportHandler: { d, _ in receivedDraft = d }
        )
        XCTAssertTrue(handled)
        XCTAssertTrue(waitUntil(timeout: 3.0) { receivedDraft != nil })
        let hostDraft = try XCTUnwrap(receivedDraft)
        XCTAssertEqual(hostDraft.handoffMaterialUnavailableReason, "excerptExpired")
        XCTAssertEqual(
            hostDraft.handoffMaterialUnavailableNotice,
            ErrorFeedback.text("The original document excerpt is no longer retained after many errors. The original error details were preserved."),
            "Q-18: Host must surface the localized excerpt-expired notice"
        )
    }

    // MARK: - Q-19 (P2): Repository link clipboard failure captures copy-link incident and offers Report This Problem

    func testQ30_19_CopyLinkAlertFallbackCapturesCopyLinkIncidentAndOffersReportAction() throws {
        var presentedAlerts: [(title: String, buttons: [String])] = []
        var reportedIncident: ErrorIncident?
        var attempts = 0

        let copied = SafePasteboard.copyLinkWithAlertFallback(
            "https://github.com/xykong/flux-markdown",
            writer: { _ in
                attempts += 1
                return false
            },
            presentAlert: { alert in
                let buttons = alert.buttons.map(\.title)
                presentedAlerts.append((alert.messageText, buttons))
                if presentedAlerts.count == 1 {
                    return .alertFirstButtonReturn // Try Again
                }
                return .alertFirstButtonReturn // Report This Problem
            },
            onReport: { incident in
                reportedIncident = incident
            }
        )

        XCTAssertFalse(copied)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(presentedAlerts.count, 2)
        XCTAssertTrue(presentedAlerts[0].buttons.contains(ErrorFeedback.text("Report This Problem")),
                      "Q-19: First clipboard failure alert must include Report This Problem")
        XCTAssertTrue(presentedAlerts[1].buttons.contains(ErrorFeedback.text("Report This Problem")),
                      "Q-19: Follow-up clipboard failure alert must keep Report This Problem")

        let incident = try XCTUnwrap(reportedIncident, "Q-19: Clicking Report This Problem must report the captured copy incident")
        XCTAssertEqual(incident.kind, .copy)
        XCTAssertEqual(incident.stage, "copy-link")
        XCTAssertTrue(incident.isValid, "Q-19: 'copy-link' stage must pass ErrorIncident.isValid allowlist")
    }

    // MARK: - Q-20 (P2): Delayed telemetry gap flush uses sample time for span and current clock for upload timestamp/interval

    func testQ30_20_DelayedTelemetryGapFlushUsesSampleDateForSpanAndCurrentClockForUploadInterval() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q20-telemetry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var uploadedPayloads: [Data] = []
        let uploadExp = expectation(description: "delayed flush upload")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Round30MockUploadProtocol.self]
        Round30MockUploadProtocol.lock.lock()
        Round30MockUploadProtocol.handler = { req in
            let body: Data
            if let stream = req.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&chunk, maxLength: chunk.count)
                    if n <= 0 { break }
                    buf.append(chunk, count: n)
                }
                body = buf
            } else {
                body = req.httpBody ?? Data()
            }
            uploadedPayloads.append(body)
            uploadExp.fulfill()
            return (200, ["Content-Type": "application/json"], Data("{\"ok\":true}".utf8))
        }
        Round30MockUploadProtocol.lock.unlock()

        let telemetry = UsageTelemetry(directory: dir, configuration: config)
        XCTAssertTrue(telemetry.setEnabled(true, wait: true))
        let installID = try XCTUnwrap(telemetry.readSnapshot()).installationID

        let tSample = Date(timeIntervalSince1970: 1_800_000_004)  // 12:00:04
        let tDelayed = Date(timeIntervalSince1970: 1_800_000_604) // 12:10:04 (+10 min delay)

        let session = UsageTelemetrySession(source: "app", telemetry: telemetry, clock: { tDelayed })
        telemetry.record(source: "app", seconds: 4, views: 1, installationID: installID, now: tSample, uploadNow: tDelayed)
        wait(for: [uploadExp], timeout: 4.0)
        telemetry.drainQueueForTesting()
        _ = session

        let rawPayload = try XCTUnwrap(uploadedPayloads.last)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawPayload) as? [String: Any])
        let uploadedTimestamp = try XCTUnwrap((json["timestamp"] as? NSNumber)?.int64Value)
        XCTAssertEqual(Double(uploadedTimestamp), tDelayed.timeIntervalSince1970, accuracy: 2.0,
                       "Q-20: Delayed upload timestamp must use current clock (12:10:04), not backdated sample time (12:00:04)")

        // Attempting another record 50 minutes after `tDelayed` (= 60 min after `tSample`!) MUST NOT upload yet!
        let countBeforeEarly = uploadedPayloads.count
        let tFiftyMinAfterDelayed = tDelayed.addingTimeInterval(50 * 60)
        telemetry.record(source: "app", seconds: 5, views: 0, installationID: installID, now: tFiftyMinAfterDelayed, uploadNow: tFiftyMinAfterDelayed)
        telemetry.drainQueueForTesting()
        _ = waitUntil(timeout: 0.4) { uploadedPayloads.count > countBeforeEarly }
        XCTAssertEqual(uploadedPayloads.count, countBeforeEarly,
                       "Q-20: Next upload attempt must honor full 1-hour interval from actual upload time (12:10:04), not 12:00:04")
    }

    // MARK: - Q-21 (P3): ShortcutProbe focus-read failure counts AX error instead of false focusChanged

    func testQ30_21_ShortcutProbeFocusReadFailureIncrementsAxErrorCountNotFocusChanged() throws {
        var checkCalls = 0
        let report = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            finderPID: 1234,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            checkFocus: {
                checkCalls += 1
                return .readFailure
            },
            inspectNode: { nodeID, _ in
                XCTAssertEqual(nodeID, 0)
                return QuickLookShortcutProbeScanner.NodeResult(role: "AXWindow")
            },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )
        XCTAssertEqual(checkCalls, 1)
        XCTAssertFalse(report.focusChanged,
                       "Q-21: Unreadable AX focus check must NOT set focusChanged = true")
        XCTAssertGreaterThan(report.axErrorCount, 0,
                             "Q-21: Unreadable AX focus check must increment axErrorCount")
        XCTAssertTrue(report.incompleteScan)

        // Contrast: confirmed focus mismatch DOES set focusChanged = true without incrementing axErrorCount.
        let changedReport = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            finderPID: 1234,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            checkFocus: { .changed },
            inspectNode: { _, _ in QuickLookShortcutProbeScanner.NodeResult(role: "AXWindow") },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )
        XCTAssertTrue(changedReport.focusChanged)
        XCTAssertEqual(changedReport.axErrorCount, 0)
    }

    // MARK: - Q-22 (P3): Standalone Mermaid (.mmd) comments must not produce phantom attachment references

    func testQ30_22_StandaloneMermaidCommentsDoNotCreatePhantomAttachmentReferences() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q22-mmd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mmdURL = dir.appendingPathComponent("flow.mmd")
        let source = "graph TD\n%% ![old](old.png)\nA --> B\n"

        // Standalone Mermaid input: MUST produce zero Markdown image references!
        let mmdRefs = FeedbackReproduction.references(source, sourceFormat: .mermaid)
        XCTAssertTrue(mmdRefs.isEmpty,
                      "Q-22: Standalone .mmd comments must not produce phantom attachment references; got: \(mmdRefs)")

        let mmdPkg = try FeedbackReproduction.prepare(
            source: source,
            mode: "document",
            diagnostics: "diag",
            incident: UUID(),
            originalURL: mmdURL,
            resources: [],
            provenance: "captured",
            sourceFormat: .mermaid
        )
        let manifestEntry = try XCTUnwrap(mmdPkg.entries.first { $0.name == "manifest.json" })
        let manifestObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: manifestEntry.data) as? [String: Any])
        let notIncluded = (manifestObj["notIncludedReferences"] as? [String]) ?? []
        XCTAssertTrue(notIncluded.isEmpty,
                      "Q-22: Manifest notIncludedReferences must be empty for standalone Mermaid comment; got: \(notIncluded)")

        // Contrast: identical line in Markdown IS recognized as a Markdown image reference!
        let mdRefs = FeedbackReproduction.references(source, sourceFormat: .markdown)
        XCTAssertEqual(mdRefs, ["old.png"],
                       "Q-22: Markdown files must still extract valid image references")
    }

    // MARK: - Q-23 (P3): Valid high line numbers (> 1,000,000) still extract the reproduction fragment

    func testQ30_23_HighLineNumberOverOneMillionStillExtractsReproductionFragment() throws {
        // 1,000,000 newlines (~1 MB, fits well inside 2 MiB preview) followed by failing line 1,000,001.
        let doc = String(repeating: "\n", count: 1_000_000) + "```mermaid\nA --> B\n```\n"
        let ctx = FeedbackMaterialContext.captured(
            document: doc,
            url: nil,
            first: 1_000_001,
            last: 1_000_003
        )
        let sample = try XCTUnwrap(ctx.sample,
                                   "Q-23: Valid line number 1,000,001 inside a 1 MB capture must extract the fragment instead of dropping it past 1,000,000")
        XCTAssertTrue(sample.contains("A --> B"))
    }

    // MARK: - Q-24 (P3): Unlinking a lower-numbered Issue at 64-cap preserves it and disables auto-discovery on overflow

    func testQ30_24_UnlinkingLowerNumberedIssueAtCapPreservesNewExclusionAndSetsOverflowGuard() throws {
        let incidentID = UUID()
        var state = FeedbackFollowUpState()
        state.register(incident: incidentID, date: Date())
        let issue1 = FeedbackIssue(
            number: 1,
            title: "Test report",
            body: "",
            author: "user",
            createdAt: Date()
        )
        // Seed 64 prior exclusions (2..65) by linking and unlinking 2..65, then manually linking Issue #1.
        for n in 2...65 {
            let issueN = FeedbackIssue(
                number: n,
                title: "Issue \(n)",
                body: "",
                author: "user",
                createdAt: Date()
            )
            try state.associate(incident: incidentID, candidates: [issueN], manual: true)
            XCTAssertTrue(state.unlinkIssue(incident: incidentID, expectedIssueNumber: n))
        }
        try state.associate(incident: incidentID, candidates: [issue1], manual: true)

        // Now unlink Issue #1 (lower than 2..65)!
        XCTAssertTrue(state.unlinkIssue(incident: incidentID, expectedIssueNumber: 1))
        let updated = try XCTUnwrap(state.reports.first { $0.incident == incidentID })
        XCTAssertNil(updated.issue)
        XCTAssertTrue(updated.effectiveExcludedIssueNumbers.contains(1),
                      "Q-24: Newly unlinked lower-numbered Issue #1 MUST be preserved when capping exclusions at 64")
        XCTAssertEqual(updated.effectiveExcludedIssueNumbers.count, 64)
        XCTAssertTrue(updated.isAutomaticDiscoveryDisabledByExclusionOverflow,
                      "Q-24: Overflowing the 64-exclusion cap must record excludedIssueOverflow = true")

        // Automatic association MUST reject Issue #1 (and any auto candidate) while overflow guard is set!
        let issueWithMarker = FeedbackIssue(
            number: 1,
            title: "Test report",
            body: "Incident: \(incidentID.uuidString)",
            author: "user",
            createdAt: Date()
        )
        XCTAssertThrowsError(try state.associate(incident: incidentID, candidates: [issueWithMarker], manual: false))
        let afterAuto = try XCTUnwrap(state.reports.first { $0.incident == incidentID })
        XCTAssertNil(afterAuto.issue,
                     "Q-24: Automatic discovery must stay disabled after exclusion-set overflow until manual relink")
    }

    // MARK: - Helpers

    private func findButton(in view: NSView, titleContains needle: String) -> NSButton? {
        if let btn = view as? NSButton, btn.title.contains(needle) { return btn }
        for sub in view.subviews {
            if let found = findButton(in: sub, titleContains: needle) { return found }
        }
        return nil
    }
}
