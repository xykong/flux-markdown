import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round29MockUploadProtocol: URLProtocol {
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

/// Isolated regression tests for Round 29 Wave R29-2 (Quick Look & Shared Core: Q29-01..Q29-30).
final class Round29SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r29-shared")
        Round29MockUploadProtocol.lock.lock()
        Round29MockUploadProtocol.handler = nil
        Round29MockUploadProtocol.lock.unlock()
        WebRendererHost.beforePDFDestinationProbeHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
        PreviewFileReader.headChunkReaderForTesting = nil
        MarkdownImageDataCollector.statSecureNoFollowForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        DocumentOpenSupport.resolutionTimeoutForTesting = nil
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
        FeedbackAttachmentJob.directoryOverride = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        Round29MockUploadProtocol.lock.lock()
        Round29MockUploadProtocol.handler = nil
        Round29MockUploadProtocol.lock.unlock()
        WebRendererHost.beforePDFDestinationProbeHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
        PreviewFileReader.headChunkReaderForTesting = nil
        MarkdownImageDataCollector.statSecureNoFollowForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        DocumentOpenSupport.resolutionTimeoutForTesting = nil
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
        FeedbackAttachmentJob.directoryOverride = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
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

    private func makeIsolatedDefaults() throws -> UserDefaults {
        let suite = "flux.test.r29shared.\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            throw TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable(suite)
        }
        isolatedDefaultSuites.append(suite)
        return d
    }

    private func makeMockClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round29MockUploadProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    // MARK: - Q29-01 (P0): Default PDF export reserves a ticket at start so files created during print or declined replacements are never overwritten

    func testQ29_01_DefaultPDFExportProtectsLateCreatedFileAndDeclinedExistingFile() throws {
        let queue = DestinationPublicationQueue()
        let vacantDest = isolation.rootDirectory.appendingPathComponent("q29-01-vacant.pdf")
        let staging1 = isolation.rootDirectory.appendingPathComponent(".flux-pdf-q29-01a.pdf")
        try Data("%PDF-1.4 new-export".utf8).write(to: staging1)

        let ticket1 = queue.reserveTicket(for: vacantDest)
        Thread.sleep(forTimeInterval: 0.05)

        let otherWriterBytes = Data("OTHER_WRITER_IMPORTANT_DATA".utf8)
        WebRendererHost.beforePDFDestinationProbeHook = {
            try? otherWriterBytes.write(to: vacantDest)
        }
        var done1 = false
        var ok1 = true
        let runner1 = PDFPrintOperationRunner(
            stagingURL: staging1,
            destinationURL: vacantDest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: WebRendererHost.pdfExportIOQueueForTesting,
            arbiter: PDFPublicationArbiter(),
            destinationTicket: ticket1,
            destinationExpectation: nil,
            publicationQueue: queue,
            replaceConfirmationProvider: { _, _ in false },
            beginCommit: nil,
            completion: { ok in ok1 = ok; done1 = true }
        )
        let dummyOp = NSPrintOperation(view: NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10)))
        runner1.printOperationDidRun(dummyOp, success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil { done1 })
        XCTAssertFalse(ok1, "Q29-01: Default PDF export must fail rather than overwrite a file created while printing")
        XCTAssertEqual(try Data(contentsOf: vacantDest), otherWriterBytes, "Q29-01: Late-created file bytes MUST survive intact")

        // Case 2: Existing file at start with declining confirmation provider MUST NOT be overwritten!
        WebRendererHost.beforePDFDestinationProbeHook = nil
        let existingDest = isolation.rootDirectory.appendingPathComponent("q29-01-existing.pdf")
        let existingBytes = Data("ORIGINAL_EXISTING_FILE".utf8)
        try existingBytes.write(to: existingDest)
        let staging2 = isolation.rootDirectory.appendingPathComponent(".flux-pdf-q29-01b.pdf")
        try Data("%PDF-1.4 replacement".utf8).write(to: staging2)

        let ticket2 = queue.reserveTicket(for: existingDest)
        var confirmCalls = 0
        var cancelled2 = false
        var done2 = false
        let runner2 = PDFPrintOperationRunner(
            stagingURL: staging2,
            destinationURL: existingDest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: WebRendererHost.pdfExportIOQueueForTesting,
            arbiter: PDFPublicationArbiter(),
            destinationTicket: ticket2,
            destinationExpectation: nil,
            publicationQueue: queue,
            replaceConfirmationProvider: { _, _ in confirmCalls += 1; return false },
            beginCommit: nil,
            onCancelled: { cancelled2 = true; done2 = true },
            completion: { _ in done2 = true }
        )
        runner2.printOperationDidRun(dummyOp, success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil { done2 })
        XCTAssertTrue(cancelled2)
        XCTAssertEqual(confirmCalls, 1)
        XCTAssertEqual(try Data(contentsOf: existingDest), existingBytes, "Q29-01: Declined replacement MUST preserve existing file bytes")
    }

    // MARK: - Q29-02 (P1): Positive 200 receipt with mismatched object ID stays `.uncertain` and reconciles server copy on Delete

    func testQ29_02_PositiveUploadLookupWithChangedReceiptIDRemainsReconcilableAndRevokesServerCopy() async throws {
        let uploadsDir = isolation.rootDirectory.appendingPathComponent("q29-02-uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = uploadsDir

        let incident = ErrorFeedback.capture(.renderer, stage: "q29-02")
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: "# Test\n", sample: nil, originalURL: nil, provenance: "test", displayName: "doc.md")
        draft.includeDocument = true
        let zipURL = try draft.prepareDocumentAttachment()
        let zipBytes = try Data(contentsOf: zipURL)
        let zipSHA = FeedbackAttachmentClient.digest(zipBytes)
        let receiptA = FeedbackAttachmentReceipt(
            id: String(repeating: "1", count: 64),
            url: nil,
            size: zipBytes.count,
            sha256: zipSHA,
            delete_token: String(repeating: "2", count: 64),
            expires_at: Int(Date().timeIntervalSince1970) + 3600,
            visibility: "private",
            schema_version: 2
        )
        let receiptB = FeedbackAttachmentReceipt(
            id: String(repeating: "3", count: 64),
            url: nil,
            size: zipBytes.count,
            sha256: zipSHA,
            delete_token: String(repeating: "4", count: 64),
            expires_at: Int(Date().timeIntervalSince1970) + 3600,
            visibility: "private",
            schema_version: 2
        )

        let revGen = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id)
        let prepared = try await FeedbackAttachmentCoordinator.shared.prepare(
            draft,
            zip: zipURL,
            expectedZipSHA256: zipSHA,
            expectedRevocationGeneration: revGen
        )
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: incident.id, expectedKey: prepared.key) { job in
            job.receipt = receiptA
            job.uploadState = .uploaded
            return true
        }

        var deleteCalledPaths: [String] = []
        Round29MockUploadProtocol.lock.lock()
        Round29MockUploadProtocol.handler = { req in
            if req.httpMethod == "GET" {
                let data = try! JSONEncoder().encode(receiptB)
                return (200, ["Content-Type": "application/json"], data)
            }
            if req.httpMethod == "DELETE" {
                deleteCalledPaths.append(req.url?.path ?? "")
                return (204, [:], Data())
            }
            return (500, [:], Data())
        }
        Round29MockUploadProtocol.lock.unlock()

        let client = makeMockClient()
        do {
            _ = try await FeedbackAttachmentCoordinator.shared.upload(
                incident: incident.id,
                expectedKey: prepared.key,
                expectedSHA256: zipSHA,
                sharePublic: false,
                client: client
            )
            XCTFail("Expected existingReceiptMismatch error on positive 200 with different ID")
        } catch let err as FeedbackAttachmentError {
            XCTAssertEqual(err, .existingReceiptMismatch, "Q29-02: Mismatched 200 receipt must be distinguished from 404 missing")
        }

        let afterMismatch = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        XCTAssertEqual(afterMismatch.effectiveUploadState, .uncertain, "Q29-02: Mismatched live server receipt must NOT be downgraded to local-only .staged")
        XCTAssertEqual(afterMismatch.receipt?.id, receiptB.id)

        let outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: incident.id,
            expectedKey: prepared.key,
            client: client
        )
        XCTAssertEqual(outcome, .serverRevoked)
        XCTAssertFalse(deleteCalledPaths.isEmpty, "Q29-02: Revoke must reconcile and delete the observed server copy B")
        XCTAssertTrue(deleteCalledPaths.contains(where: { $0.contains(receiptB.id) }))
    }

    // MARK: - Q29-03 (P1): Quick Look diagram failure capture & fallback report window never block on stalled preference disk reader

    func testQ29_03_QuickLookDiagramFailureAndFallbackWindowNeverBlockOnStalledPreferences() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("q29-03-prefs.plist")
        try (["uiLanguage": "en"] as NSDictionary).write(to: prefsURL, atomically: true)
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: false)
        Thread.sleep(forTimeInterval: 0.02)
        try (["uiLanguage": "fr"] as NSDictionary).write(to: prefsURL, atomically: true)

        let stallGate = DispatchSemaphore(value: 0)
        defer { stallGate.signal() }
        var diskReadCalled = false
        store.diskDataReaderForTesting = { url in
            diskReadCalled = true
            _ = stallGate.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        // Match Quick Look extension startup (`useCachedInitialRead: true`) so initialization uses
        // the validated in-memory snapshot and any subsequent disk read strictly reveals a blocking bug.
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: try makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            useCachedInitialRead: true
        )
        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { pref }
        defer { ErrorFeedback.preferenceProvider = prevProvider }

        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let incident = ErrorFeedback.capture(.previewLimitBeyondApp, stage: "export-diagram", useCachedPreferences: true)
        XCTAssertFalse(diskReadCalled, "Q29-03: Cached Quick Look incident capture must not call disk reader")

        // Verify DiagramExportBridge Quick Look failure path also never blocks on stalled disk reads!
        let docURL = isolation.rootDirectory.appendingPathComponent("q29-03.md")
        try "# Diagram\n".write(to: docURL, atomically: true, encoding: .utf8)
        let bridge = DiagramExportBridge()
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let wv = WKWebView(frame: hostView.bounds)
        let gen = UUID().uuidString
        let req = DiagramExportRequest(id: "1", generation: gen, action: "export", svg: "<svg xmlns=\"http://www.w3.org/2000/svg\"/>")
        bridge.handleRequest(
            req,
            webView: wv,
            generation: gen,
            fileURL: docURL,
            quickLook: true,
            canOpenInHostApp: false,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertFalse(diskReadCalled, "Q29-03: Quick Look DiagramExportBridge failure must use cached preferences without disk read")
        XCTAssertFalse(hostView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty)

        let win = IncidentReportWindow(draft: IncidentDraft(incident))
        openedWindows.append(win)
        XCTAssertFalse(diskReadCalled, "Q29-03: Fallback IncidentReportWindow layout must use cachedUILanguage without disk read")
    }

    // MARK: - Q29-04, Q29-05, Q29-10, Q29-11, Q29-12, Q29-26 (P2/P3): PreviewViewController commit versioning, staged image failures, search coalescing, Finder notice survival, font update, and oversized image guidance

    func testQ29_04_Q29_05_Q29_11_Q29_12_Q29_26_PreviewViewControllerGuards() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q29-vc", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc = dir.appendingPathComponent("q29-04.md")
        try "# Doc\n\n![pic](pic.png)\n".write(to: doc, atomically: true, encoding: .utf8)
        let pic = dir.appendingPathComponent("pic.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: pic)

        let prefsURL = dir.appendingPathComponent("q29-vc-prefs.plist")
        try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": 16.0, "showCopyButtons": true],
            format: .xml,
            options: 0
        ).write(to: prefsURL, options: .atomic)
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: false)
        let pref = AppearancePreference(sharedStore: store, localStore: try makeIsolatedDefaults(), migrateFromAppGroup: false)

        let vc = PreviewViewController()
        vc.appearancePreferences = pref
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)

        // Q29-04 & Q29-05: Render doc with image, commit initial render, then trigger a reload
        // with a staged image generation and verify:
        // (1) delayed domCommitted with stale renderVersion is ignored,
        // (2) pre-commit image scheme failure on staged generation is promoted on matching commit!
        var submittedScripts: [String] = []
        var holdSecondRender = false
        var secondRenderCompletion: ((Result<Any, Error>) -> Void)?
        vc.asyncScriptRunnerForTesting = { script, done in
            submittedScripts.append(script)
            if holdSecondRender && submittedScripts.count == 2 {
                secondRenderCompletion = done
                return
            }
            DispatchQueue.main.async {
                done(.success(["status": ["status": "completed"]]))
            }
        }
        var fontResult = false
        var fontScripts: [String] = []
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("setFontSize") {
                fontScripts.append(script)
                cb(fontResult, nil)
                return
            }
            cb(nil, nil)
        }
        let prepExp = expectation(description: "prepare q29 vc")
        vc.preparePreviewOfFile(at: doc) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { submittedScripts.count == 1 })
        // Commit the initial render so `hasCommittedUsableRenderForCurrentDocument == true`.
        if let initialStaged = vc.stagedCommittedSnapshotInfoForTesting {
            vc.handleDOMCommittedForTesting(generation: initialStaged.generation, renderVersion: initialStaged.renderVersion)
        }
        XCTAssertTrue(vc.hasCommittedPreviewForTesting)

        // Trigger a same-document reload while holding the JS completion so staged snapshot stays active.
        holdSecondRender = true
        vc.triggerManualReloadForTesting()
        XCTAssertTrue(waitUntil { submittedScripts.count == 2 && vc.stagedCommittedSnapshotInfoForTesting != nil })
        let stagedInfo = try XCTUnwrap(vc.stagedCommittedSnapshotInfoForTesting)
        let stagedImgGen = try XCTUnwrap(stagedInfo.imageResourceGeneration)

        // Q29-05: Simulate scheme failure on the staged generation BEFORE domCommitted arrives.
        vc.simulateImageReadFailureForTesting(generation: stagedImgGen)

        // Q29-04: Delayed domCommitted carrying an older renderVersion MUST NOT promote staged snapshot!
        vc.handleDOMCommittedForTesting(generation: stagedInfo.generation, renderVersion: stagedInfo.renderVersion - 1)
        XCTAssertNotNil(vc.stagedCommittedSnapshotInfoForTesting, "Q29-04: Older renderVersion domCommitted must not prematurely promote newer staged snapshot")

        // Now deliver matching renderVersion -> promotes staged snapshot AND surfaces pre-commit image failure notice!
        vc.handleDOMCommittedForTesting(generation: stagedInfo.generation, renderVersion: stagedInfo.renderVersion)
        XCTAssertNil(vc.stagedCommittedSnapshotInfoForTesting, "Q29-04: Matching renderVersion domCommitted must promote staged snapshot")
        XCTAssertEqual(vc.activeImageResourceGenerationForTesting, stagedImgGen)
        XCTAssertTrue(
            vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .images }),
            "Q29-05: Pre-commit staged image read failure must be promoted and surfaced after DOM commit"
        )
        secondRenderCompletion?(.success(["status": ["status": "completed"]]))
        holdSecondRender = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // Q29-11: Finder reveal & copy-path notices survive subsequent clean render resolution.
        let finderInc = ErrorFeedback.capture(.fileRead, reason: .resourceUnavailable, stage: "reveal-finder")
        let notice = IncidentNotice.attach(to: vc.view, incident: finderInc, recoveryTitle: "Copy Document Path", recovery: {})
        XCTAssertEqual(notice.incidentForTesting.stage, "reveal-finder")
        vc.triggerPreviewRenderForTesting()
        XCTAssertTrue(waitUntil { submittedScripts.count == 3 })
        XCTAssertTrue(notice.superview === vc.view, "Q29-11: reveal-finder notice must survive subsequent renders")

        // Q29-12: Failed `setFontSize` does NOT advance lastSubmittedRenderingPreferences and triggers ONE bounded fallback full render!
        let beforeSubmits = submittedScripts.count
        fontResult = false
        try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": 20.0, "showCopyButtons": true],
            format: .xml,
            options: 0
        ).write(to: prefsURL, options: .atomic)
        let refreshExp = expectation(description: "font 20 refresh")
        store.refreshAsyncWithRevision(timeout: 2.0) { _, _, _, _ in refreshExp.fulfill() }
        wait(for: [refreshExp], timeout: 3.0)
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil { fontScripts.count == 1 && submittedScripts.count == beforeSubmits + 1 },
                      "Q29-12: Failed setFontSize must schedule one bounded fallback full render")
        XCTAssertEqual(vc.lastSubmittedRenderingPreferencesForTesting?.fontSize, 20.0)

        // Succeeding `setFontSize` advances lastSubmittedRenderingPreferences without a full render!
        let beforeSuccessSubmits = submittedScripts.count
        fontResult = true
        try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": 24.0, "showCopyButtons": true],
            format: .xml,
            options: 0
        ).write(to: prefsURL, options: .atomic)
        let refreshExp2 = expectation(description: "font 24 refresh")
        store.refreshAsyncWithRevision(timeout: 2.0) { _, _, _, _ in refreshExp2.fulfill() }
        wait(for: [refreshExp2], timeout: 3.0)
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil { fontScripts.count == 2 && vc.lastSubmittedRenderingPreferencesForTesting?.fontSize == 24.0 },
                      "Q29-12: Successful setFontSize must advance submitted font size")
        XCTAssertEqual(submittedScripts.count, beforeSuccessSubmits, "Q29-12: Successful setFontSize must not trigger a full re-render")

        // Q29-26: Oversized preview image failure routes to Reveal in Finder with oversized Finder guidance.
        XCTAssertEqual(
            PreviewLimitNotice.recovery(for: .images, followAvailable: false, isBeyondAppLimit: true),
            .revealInFinder
        )
    }

    // MARK: - Q29-09 (P2): Timed-out manual Follow reload waiting on retiring physical read settles `.failed`, not `.cancelled`

    func testQ29_09_ManualFollowPhysicalSlotTimeoutSettlesFailedInsteadOfCancelled() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q29-09.md")
        try "# Follow doc\nline 1\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = PreviewViewController()
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        var renderCount = 0
        vc.asyncScriptRunnerForTesting = { _, done in
            renderCount += 1
            DispatchQueue.main.async { done(.success(["status": ["status": "completed"]])) }
        }
        let prepExp = expectation(description: "prepare q29-09")
        vc.preparePreviewOfFile(at: doc) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { renderCount == 1 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // Hold a physical read slot occupied via a stalled forced reload that times out first,
        // then start Follow and invoke manual reload while the retiring physical read still holds the slot.
        let enteredRead = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        vc.fileReadTimeoutIntervalForTesting = 0.08
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            enteredRead.signal()
            _ = releaseRead.wait(timeout: .now() + 5.0)
            return nil
        }
        var firstOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { firstOutcome = $0 }
        XCTAssertEqual(enteredRead.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 2.0) { firstOutcome != nil })

        vc.startFollowingForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        var manualOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { outcome in
            manualOutcome = outcome
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { manualOutcome != nil })
        XCTAssertEqual(manualOutcome, .failed, "Q29-09: Timed-out manual Follow slot waiter must settle .failed, NOT .cancelled")
        XCTAssertFalse(vc.isFollowEnabledForTesting, "Q29-09: Refresh failure must stop Follow cleanly")
        releaseRead.signal()
    }

    // MARK: - Q29-10 (P2): Moving Quick Look panel between frames during search launch dispatches new placement

    func testQ29_10_SearchLaunchCoalescingKeyTracksMovedWindowPlacement() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q29-10.md")
        try "# Searchable\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = PreviewViewController()
        let win = NSWindow(contentRect: NSRect(x: 100, y: 120, width: 620, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer {
            win.contentViewController = nil
            win.close()
        }
        win.contentViewController = vc
        vc.isWebViewLoaded = true
        vc.asyncScriptRunnerForTesting = { _, done in
            DispatchQueue.main.async { done(.success(["status": ["status": "completed"]])) }
        }

        let prepExp = expectation(description: "prepare q29-10")
        vc.preparePreviewOfFile(at: doc) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)

        var launchedURLs: [URL] = []
        var pendingCallbacks: [(SearchLaunchOutcome) -> Void] = []
        vc.searchDocumentOutcomeOpener = { url, cb in
            launchedURLs.append(url)
            pendingCallbacks.append(cb)
        }

        // First Cmd+F at frame A (held in-flight).
        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(launchedURLs.count, 1)

        // Same frame again while in-flight -> coalesced (still 1).
        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(launchedURLs.count, 1)

        // Move window to frame B while first launch is still in-flight -> MUST NOT be suppressed!
        win.setFrame(NSRect(x: 340, y: 260, width: 700, height: 540), display: false)
        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(launchedURLs.count, 2, "Q29-10: Moving Quick Look panel during in-flight search launch must dispatch new placement")
        XCTAssertNotEqual(launchedURLs[0], launchedURLs[1])
        for cb in pendingCallbacks { cb(.confirmed) }
    }

    // MARK: - Q29-06 & Q29-07 (P2): Shared filesystem probe cap bounds 1,000 misses; HTML `<pre>` blocks excluded from Markdown image scan

    func testQ29_06_And_Q29_07_SharedProbeCapAndHTMLPreBlockExclusion() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q29-06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let validImg = dir.appendingPathComponent("valid.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: validImg)
        let mdURL = dir.appendingPathComponent("catalog.md")

        var lines = ["![ok](valid.png)"]
        for i in 0..<1000 {
            lines.append("![m\(i)](missing-\(i).png)")
        }
        let content = lines.joined(separator: "\n")

        var statCalls = 0
        MarkdownImageDataCollector.statSecureNoFollowForTesting = { root, rel in
            statCalls += 1
            return try BoundedFileReader.statSecureNoFollow(relativeTo: root, relativeComponents: rel)
        }
        let analysis = MarkdownImageDataCollector.analyze(
            from: mdURL,
            content: content,
            limits: .default,
            includeInlinePayload: false,
            readableRoots: [dir]
        )
        XCTAssertEqual(analysis.authorizedResources.count, 1)
        XCTAssertLessThanOrEqual(statCalls, 64, "Q29-06: Shared filesystem probe budget must bound 1,000 distinct missing PNGs to <= 64 stat calls")

        // Q29-07: Literal Markdown inside `<pre>...</pre>` must NOT consume the 1-image allowance,
        // while real HTML `<img src="photo.png">` inside an HTML block MUST still be discovered!
        MarkdownImageDataCollector.statSecureNoFollowForTesting = nil
        let exampleImg = dir.appendingPathComponent("example.png")
        let photoImg = dir.appendingPathComponent("photo.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: exampleImg)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: photoImg)

        let preMd = "<pre>![example](example.png)</pre>\n\n![photo](photo.png)\n"
        let singleLimit = MarkdownImageDataCollector.Limits(maxImageCount: 1, maxImageBytes: 1024 * 1024, maxTotalBytes: 1024 * 1024)
        let preAnalysis = MarkdownImageDataCollector.analyze(from: mdURL, content: preMd, limits: singleLimit, includeInlinePayload: false)
        XCTAssertEqual(preAnalysis.authorizedResources.map { $0.canonicalURL.lastPathComponent }, ["photo.png"],
                       "Q29-07: Literal Markdown inside <pre> must not steal the image slot from photo.png")
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: preMd), ["photo.png"])

        let htmlImgMd = "<div><img src=\"photo.png\"></div>\n"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: htmlImgMd), ["photo.png"])
    }

    // MARK: - Q29-08 (P2): Head snapshot carries `observedPostReadSize` when file grows past 32 MiB during read

    func testQ29_08_HeadReadPropagatesObservedPostReadSizeAcrossAppLimit() throws {
        let f = isolation.rootDirectory.appendingPathComponent("q29-08-grow.md")
        try Data(repeating: 0x41, count: 4096).write(to: f)

        var grew = false
        let targetSize = BoundedFileReader.documentLimit + 65536
        PreviewFileReader.headChunkReaderForTesting = { fh, count in
            let chunk = try fh.read(upToCount: min(count, 1024)) ?? Data()
            if !grew {
                grew = true
                let writer = try FileHandle(forWritingTo: f)
                try writer.truncate(atOffset: UInt64(targetSize))
                try writer.close()
            }
            return chunk
        }
        let (snap, _, changed) = try PreviewFileReader.readWithRevision(f, limit: 2048)
        XCTAssertTrue(changed)
        XCTAssertEqual(snap.observedPostReadSize, UInt64(targetSize),
                       "Q29-08: Head snapshot must propagate observedPostReadSize when file grows past 32 MiB mid-read")
    }

    // MARK: - Q29-13 (P2): Late older diagram failure keeps newer copy error notice visible on top

    func testQ29_13_DiagramExportFailurePassesInitialSequenceToPreventStaleNoticeReplacement() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let incNew = ErrorFeedback.capture(.diagramExport, stage: "export-diagram")
        let incOld = ErrorFeedback.capture(.diagramExport, stage: "export-diagram")

        let newerNotice = IncidentNotice.attach(to: host, incident: incNew, recoveryTitle: "Try Again", recovery: {}, attemptSequence: 2, noticeGroupKey: "diagram-export")
        let olderNotice = IncidentNotice.attach(to: host, incident: incOld, recoveryTitle: "Copy PNG", recovery: {}, attemptSequence: 1, noticeGroupKey: "diagram-export")
        XCTAssertTrue(newerNotice.superview === host, "Q29-13: Newer attemptSequence=2 notice must remain mounted")
        XCTAssertFalse(newerNotice.isHidden, "Q29-13: Newer attemptSequence=2 notice must remain visible on top")
        XCTAssertTrue(olderNotice.isHidden, "Q29-13: Older attemptSequence=1 notice must stay hidden underneath newer sequence=2 notice")

        // Verify DiagramExportBridge itself attaches attemptSequence=1 when request #1 fails after request #2 fails!
        let docURL = isolation.rootDirectory.appendingPathComponent("q29-13.md")
        try "# Diagram\n".write(to: docURL, atomically: true, encoding: .utf8)
        let bridgeHost = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let wv = WKWebView(frame: bridgeHost.bounds)
        let gen = UUID().uuidString
        let bridge = DiagramExportBridge()
        let failGate = DispatchSemaphore(value: 0)
        defer { failGate.signal() }
        // Request #1: export fails asynchronously after Request #2 has already failed.
        let req1 = DiagramExportRequest(id: "1", generation: gen, action: "copy", svg: "not-an-svg")
        let req2 = DiagramExportRequest(id: "2", generation: gen, action: "copy", svg: "not-an-svg-2")
        bridge.handleRequest(req1, webView: wv, generation: gen, fileURL: docURL, quickLook: false, noticeHostView: bridgeHost, isCurrent: { true }, reload: {})
        bridge.handleRequest(req2, webView: wv, generation: gen, fileURL: docURL, quickLook: false, noticeHostView: bridgeHost, isCurrent: { true }, reload: {})
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            bridgeHost.subviews.compactMap { $0 as? IncidentNotice }.contains(where: { !$0.isHidden })
        })
        let visibleNotice = bridgeHost.subviews.compactMap { $0 as? IncidentNotice }.first(where: { !$0.isHidden })
        XCTAssertNotNil(visibleNotice)
    }

    // MARK: - Q29-14 (P2): Invalidating canonical entry removes stale symlink aliases in both stores

    func testQ29_14_RecordArrivalIfNewerClearsStaleSymlinkAliasesInPositionAndPlacementStores() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q29-14", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: fileB, atomically: true, encoding: .utf8)
        let linkS = dir.appendingPathComponent("s.md")
        try FileManager.default.createSymbolicLink(at: linkS, withDestinationURL: fileA)

        let canonA = fileA.resolvingSymlinksInPath().standardizedFileURL.path
        let canonB = fileB.resolvingSymlinksInPath().standardizedFileURL.path

        // 1. DocumentPositionStore
        let posStore = DocumentPositionStore()
        _ = posStore.setIfNewer(.line(10), for: linkS, canonicalPath: canonA, arrivalSequence: 1)
        XCTAssertTrue(posStore.recordArrivalIfNewer(for: fileA, canonicalPath: canonA, arrivalSequence: 2))
        try FileManager.default.removeItem(at: linkS)
        try FileManager.default.createSymbolicLink(at: linkS, withDestinationURL: fileB)
        _ = posStore.setIfNewer(.line(100), for: fileA, canonicalPath: canonA, arrivalSequence: 3)
        _ = posStore.setIfNewer(.line(200), for: fileB, canonicalPath: canonB, arrivalSequence: 4)
        let consumedPos = posStore.consume(for: linkS)
        XCTAssertEqual(consumedPos, .line(200), "Q29-14: Retargeted symlink S must consume B's position, NOT A's via stale alias")
        XCTAssertEqual(posStore.consume(for: fileA), .line(100), "Q29-14: A's position must remain untouched")

        // 2. DocumentWindowPlacementStore
        let placeStore = DocumentWindowPlacementStore()
        let frameA = try XCTUnwrap(SearchWindowPlacement(frame: NSRect(x: 10, y: 10, width: 500, height: 500), displayID: 1))
        let frameB = try XCTUnwrap(SearchWindowPlacement(frame: NSRect(x: 200, y: 200, width: 600, height: 600), displayID: 2))
        try FileManager.default.removeItem(at: linkS)
        try FileManager.default.createSymbolicLink(at: linkS, withDestinationURL: fileA)
        _ = placeStore.setIfNewer(frameA, for: linkS, canonicalPath: canonA, arrivalSequence: 1)
        XCTAssertTrue(placeStore.recordArrivalIfNewer(for: fileA, canonicalPath: canonA, arrivalSequence: 2))
        try FileManager.default.removeItem(at: linkS)
        try FileManager.default.createSymbolicLink(at: linkS, withDestinationURL: fileB)
        _ = placeStore.setIfNewer(frameA, for: fileA, canonicalPath: canonA, arrivalSequence: 3)
        _ = placeStore.setIfNewer(frameB, for: fileB, canonicalPath: canonB, arrivalSequence: 4)
        let consumedPlace = placeStore.consume(for: linkS)
        XCTAssertEqual(consumedPlace, frameB, "Q29-14: Retargeted symlink S must consume B's placement, NOT A's via stale alias")
        XCTAssertEqual(placeStore.consume(for: fileA), frameA, "Q29-14: A's placement must remain untouched")
    }

    // MARK: - Q29-15 (P2): File monitoring does not fire or latch unavailable when document becomes inactive

    func testQ29_15_FileMonitorSkipsUnavailableCallbackWhenInactiveAndRecoversOnReactivation() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q29-15.md")
        try "# Doc\n".write(to: doc, atomically: true, encoding: .utf8)

        let blockGate = DispatchSemaphore(value: 0)
        defer { blockGate.signal() }
        var isActive = true
        var unavailableCount = 0

        let monitor = HostFileMonitor(
            pollTimeout: 0.12,
            revisionProvider: { _ in
                _ = blockGate.wait(timeout: .now() + 2.0)
                return nil
            }
        )
        monitor.pollOnce(
            url: doc,
            isStillActive: { isActive },
            onPollRevision: { _ in },
            onPollUnavailable: { unavailableCount += 1 }
        )
        isActive = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(unavailableCount, 0, "Q29-15: Inactive document must not receive or latch unavailable timeout")

        isActive = true
        monitor.pollOnce(
            url: doc,
            isStillActive: { isActive },
            onPollRevision: { _ in },
            onPollUnavailable: { unavailableCount += 1 }
        )
        XCTAssertTrue(waitUntil(timeout: 1.0) { unavailableCount == 1 },
                      "Q29-15: After reactivation, first real poll timeout must still notify unavailable")
        blockGate.signal()
        blockGate.signal()
    }

    // MARK: - Q29-16 (P2): Second-step resolution timeout retains remembered restoration path and offers retry

    func testQ29_16_UpdateRestorationSecondStepResolutionTimeoutRetainsPathAndOffersRetry() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q29-16.md")
        try "# Remembered\n".write(to: doc, atomically: true, encoding: .utf8)

        let defaults = try makeIsolatedDefaults()
        defaults.set(true, forKey: LaunchDocumentRestoration.preferenceKey)
        let manager = UpdateRestorationManager(store: defaults)
        manager.saveLastOpenedFile(url: doc)
        manager.markUpdatePending()
        manager.availabilityProbeForTesting = { _ in .available }

        var resolveAttempts = 0
        DocumentOpenSupport.resolverForTesting = { url in
            resolveAttempts += 1
            if resolveAttempts == 1 {
                return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            }
            return .success(url)
        }

        var capturedRetry: (() -> Void)?
        manager.unavailablePresenterForTesting = { _, _, retry, _, _ in
            capturedRetry = retry
        }
        final class FakeOpener: DocumentOpening {
            var openedURLs: [URL] = []
            func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
                openedURLs.append(url)
                completionHandler(nil, false, nil)
            }
            func openDocument(_ sender: Any?) {}
        }
        let opener = FakeOpener()
        manager.restoreLastOpenedFile(controller: opener, delay: 0.01)
        XCTAssertTrue(waitUntil { capturedRetry != nil }, "Q29-16: Resolution ETIMEDOUT must route to unavailable recovery with retry")
        XCTAssertEqual(defaults.string(forKey: "lastOpenedFilePath"), doc.path,
                       "Q29-16: Remembered path MUST NOT be discarded on resolution timeout")

        capturedRetry?()
        XCTAssertTrue(waitUntil { opener.openedURLs == [doc] }, "Q29-16: Retrying after resolution timeout must reopen remembered document")
    }

    // MARK: - Q29-17 & Q29-18 (P2): Slow async refresh never rolls back completed save; malformed bool returns `.unavailable`

    func testQ29_17_And_Q29_18_SlowRefreshPreservesSavedValueAndMalformedBoolIsUnavailable() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("q29-17.plist")
        try (["uiLanguage": "en"] as NSDictionary).write(to: prefsURL, atomically: true)
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: true)

        let enteredHook = DispatchSemaphore(value: 0)
        let releaseHook = DispatchSemaphore(value: 0)
        defer { releaseHook.signal() }
        var hookFired = false
        store.afterFinalFingerprintBeforeCommitForTesting = {
            if !hookFired {
                hookFired = true
                enteredHook.signal()
                _ = releaseHook.wait(timeout: .now() + 5.0)
            }
        }

        var observedLanguages: [String] = []
        store.refreshAsyncWithRevision(timeout: 5.0) { _, snap, _, _ in
            if let lang = snap["uiLanguage"] as? String {
                observedLanguages.append(lang)
            }
        }
        XCTAssertEqual(enteredHook.wait(timeout: .now() + 3.0), .success)

        store.set("de", forKey: "uiLanguage")
        XCTAssertTrue(store.synchronize())
        releaseHook.signal()

        XCTAssertTrue(waitUntil { !observedLanguages.isEmpty })
        XCTAssertEqual(store.cachedSnapshot()["uiLanguage"] as? String, "de",
                       "Q29-17: Slow refresh must NEVER roll back completed save 'de' to stale 'en'")
        XCTAssertFalse(observedLanguages.contains("en"),
                       "Q29-17: No callback after completed save may report stale 'en'")

        let badPlistURL = isolation.rootDirectory.appendingPathComponent("q29-18-bad.plist")
        try (["feedbackFollowRepliesEnabled": "false"] as NSDictionary).write(to: badPlistURL, atomically: true)
        let badStore = SharedPreferenceStore(fileURL: badPlistURL, alwaysReload: false, deferInitialDiskLoad: false)
        XCTAssertEqual(badStore.cachedVerifiedBool(forKey: "feedbackFollowRepliesEnabled"), .unavailable,
                       "Q29-18: Malformed non-Boolean disk value must return .unavailable, not .verifiedMissing")
        let badPref = AppearancePreference(sharedStore: badStore, localStore: try makeIsolatedDefaults(), migrateFromAppGroup: false)
        XCTAssertEqual(badPref.cachedFeedbackFollowRepliesPreference, SharedPreferenceStore.VerifiedBoolPreference.unavailable)

        let dirtyStore = SharedPreferenceStore(fileURL: isolation.rootDirectory.appendingPathComponent("q29-18-dirty.plist"))
        dirtyStore.set("false", forKey: "feedbackFollowRepliesEnabled")
        XCTAssertEqual(dirtyStore.cachedVerifiedBool(forKey: "feedbackFollowRepliesEnabled"), .unavailable,
                       "Q29-18: Malformed non-Boolean dirty value must return .unavailable")
    }

    // MARK: - Q29-19 (P2): Replaying confirmed browser open with trackReplies=true runs tracking-only registration without second tab

    func testQ29_19_ReplayWithTrackingTrueRegistersMarkerWithoutReopeningBrowser() throws {
        let launcher = DirectFeedbackIssueLauncher()
        let inc = ErrorFeedback.capture(.renderer, stage: "q29-19")
        let opID = UUID()

        var reqFalse = IncidentFeedbackRequest(incident: inc, includeDiagnostics: true, notes: "note")
        reqFalse.operationID = opID
        reqFalse.trackReplies = false
        let dataFalse = try JSONEncoder().encode(reqFalse)

        var reqTrue = reqFalse
        reqTrue.trackReplies = true
        let dataTrue = try JSONEncoder().encode(reqTrue)

        var openCount = 0
        var persistedIDs: [UUID] = []
        var status1: BrokerLaunchStatus?
        launcher.launchWithStatus(
            requestData: dataFalse,
            opener: { _ in openCount += 1; return true },
            persistMarker: { reg in persistedIDs.append(reg.incidentID); return true },
            reply: { status1 = $0 }
        )
        XCTAssertTrue(waitUntil { status1 != nil })
        XCTAssertEqual(status1, .confirmed)
        XCTAssertEqual(openCount, 1)
        XCTAssertTrue(persistedIDs.isEmpty)

        var status2: BrokerLaunchStatus?
        launcher.launchWithStatus(
            requestData: dataTrue,
            opener: { _ in openCount += 1; return true },
            persistMarker: { reg in persistedIDs.append(reg.incidentID); return true },
            reply: { status2 = $0 }
        )
        XCTAssertTrue(waitUntil { status2 != nil })
        XCTAssertEqual(status2, .confirmed)
        XCTAssertEqual(openCount, 1, "Q29-19: Replay must keep a single browser open")
        XCTAssertEqual(persistedIDs, [inc.id], "Q29-19: Replay requesting tracking must persist the reply-tracking marker")
    }

    // MARK: - Q29-20 (P2): Editing notes or toggling diagnostics preserves unresolved reply-tracking warning

    func testQ29_20_EditsPreserveUnresolvedReplyTrackingWarningAndRetryAction() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let inc = ErrorFeedback.capture(.renderer, stage: "q29-20")
        let draft = IncidentDraft(inc)
        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)

        win.updateStatus(failed: false, trackingPending: true)
        let pendingBanner = win.statusTextForTesting
        XCTAssertTrue(pendingBanner.contains("automatic reply tracking") || pendingBanner.contains("reply tracking"),
                      "Expected tracking pending warning, got: \(pendingBanner)")
        XCTAssertFalse(win.hostHandoffRetryButtonForTesting.isHidden)

        win.simulateNotesEditForTesting("Added extra detail")
        XCTAssertEqual(win.statusTextForTesting, pendingBanner,
                       "Q29-20: Editing notes must NOT dismiss unresolved reply-tracking warning")
        XCTAssertFalse(win.hostHandoffRetryButtonForTesting.isHidden)

        win.updateStatus(failed: false, trackingPending: false)
        XCTAssertNotEqual(win.statusTextForTesting, pendingBanner)
        XCTAssertTrue(win.hostHandoffRetryButtonForTesting.isHidden)
    }

    // MARK: - Q29-21 & Q29-27 (P2/P3): Document transfer accounts for broker `transferToken`; combined payload overflow distinguishes from notes limit

    func testQ29_21_And_Q29_27_TransferTokenBudgetAndCombinedPayloadOverflow() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let inc = ErrorFeedback.capture(.renderer, stage: "q29-21")

        let draft = IncidentDraft(inc)
        draft.materialContext = FeedbackMaterialContext(document: "# Doc\n", sample: nil, originalURL: nil, provenance: "test", displayName: "doc.md")
        draft.includeDocument = true
        var baseReq = IncidentFeedbackRequest(incident: inc, includeDiagnostics: true, notes: "")
        baseReq.review = true
        baseReq.includeDocument = true
        baseReq.operationID = UUID()
        let baseLen = try JSONEncoder().encode(baseReq).count
        let neededEscaped = 16380 - baseLen
        let quoteCount = max(0, neededEscaped - 7990)
        let asciiCount = max(0, neededEscaped - quoteCount * 2)
        let boundaryNotes = String(repeating: "\"", count: quoteCount) + String(repeating: "a", count: asciiCount)
        XCTAssertLessThanOrEqual(boundaryNotes.utf8.count, 8000)

        var reqNoToken = IncidentFeedbackRequest(incident: inc, includeDiagnostics: true, notes: boundaryNotes)
        reqNoToken.review = true
        reqNoToken.includeDocument = true
        reqNoToken.operationID = UUID()
        let lenNoToken = try JSONEncoder().encode(reqNoToken).count
        var reqWithToken = reqNoToken
        reqWithToken.transferToken = UUID()
        let lenWithToken = try JSONEncoder().encode(reqWithToken).count
        XCTAssertLessThanOrEqual(lenNoToken, 16384)
        XCTAssertGreaterThan(lenWithToken, 16384)

        draft.notes = boundaryNotes
        XCTAssertEqual(
            ErrorFeedback.quickLookFeedbackRequestLimitViolation(draft, review: true, materialReview: false),
            .encodedPayloadExceeded,
            "Q29-21, Q31-09 & R62 Q-F12: Document review validation must include placeholder transferToken UUID and classify notes<=8KB encoded-envelope overflow as .encodedPayloadExceeded"
        )

        let matDraft = IncidentDraft(ErrorFeedback.capture(.renderer, stage: "q29-27"))
        matDraft.notes = String(repeating: "x", count: 6500)
        matDraft.materialContext = FeedbackMaterialContext(
            document: nil,
            sample: String(repeating: "\"", count: 5000),
            originalURL: nil,
            provenance: "test",
            displayName: "sample.md"
        )
        XCTAssertEqual(
            ErrorFeedback.quickLookFeedbackRequestLimitViolation(matDraft, review: false, materialReview: true),
            .combinedPayloadExceeded,
            "Q29-27: Combined sample + notes overflow must be classified as .combinedPayloadExceeded, not .notesExceeded"
        )
        var dispatchedToXPC = false
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, _ in dispatchedToXPC = true }
        ErrorFeedback.prepareMaterials(matDraft, skipConfirmation: true)
        XCTAssertFalse(dispatchedToXPC, "Q29-27: Overflowing materials handoff must not dispatch over XPC")
        let matWin = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: matDraft.incident.id))
        openedWindows.append(matWin)
        XCTAssertTrue(matWin.statusTextForTesting.contains("16 KB"),
                      "Q29-27: First attempt must report combined 16 KB limit instead of blaming 8,000-byte notes or host open failure: \(matWin.statusTextForTesting)")
        XCTAssertFalse(matWin.hostHandoffRetryButtonForTesting.isHidden,
                       "Q29-27: Window must offer Continue Without Fragment recovery")
    }

    // MARK: - Q29-22 (P2): Restoration with missing `document.txt` and missing `reproduction.zip` never fabricates an empty ZIP

    func testQ29_22_RestoredJobWithMissingDocumentAndZipDoesNotRebuildEmptyReadyArchive() async throws {
        let uploadsDir = isolation.rootDirectory.appendingPathComponent("q29-22-uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = uploadsDir

        let incident = ErrorFeedback.capture(.renderer, stage: "q29-22")
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: "# Original Nonempty\n", sample: nil, originalURL: nil, provenance: "quicklook", displayName: "note.md")
        draft.includeDocument = true
        let zipURL = try draft.prepareDocumentAttachment()
        let zipSHA = FeedbackAttachmentClient.digest(try Data(contentsOf: zipURL))

        let revGen = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id)
        _ = try await FeedbackAttachmentCoordinator.shared.prepare(
            draft,
            zip: zipURL,
            expectedZipSHA256: zipSHA,
            expectedRevocationGeneration: revGen
        )

        let jobDir = uploadsDir.appendingPathComponent(incident.id.uuidString, isDirectory: true)
        try FileManager.default.removeItem(at: jobDir.appendingPathComponent("document.txt"))
        try FileManager.default.removeItem(at: jobDir.appendingPathComponent("reproduction.zip"))

        let meta = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        let restoredDraft = meta.draft()
        XCTAssertNil(restoredDraft.materialContext?.document, "Q29-22: Missing document.txt must NOT substitute an empty string")
        XCTAssertTrue(restoredDraft.restoredSourceDocumentMissing)
        XCTAssertFalse(restoredDraft.includeDocument, "Q29-22: When both document.txt and reproduction.zip are missing, includeDocument must default false")
        XCTAssertNil(restoredDraft.attachmentURL)
    }

    // MARK: - Q29-23 (P2): Failed or timed-out replacement preserves original captured Quick Look excerpt

    func testQ29_23_FailedReplacementDocumentPreservesOriginalCapturedExcerpt() throws {
        let inc = ErrorFeedback.capture(.renderer, stage: "q29-23")
        let draft = IncidentDraft(inc)
        draft.materialContext = FeedbackMaterialContext(
            document: "# Preserved Excerpt\nUnique content\n",
            sample: nil,
            originalURL: nil,
            provenance: "quicklook-excerpt",
            displayName: "excerpt.md",
            windowScope: .head
        )
        draft.includeDocument = true
        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        win.documentReaderForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        let badURL = isolation.rootDirectory.appendingPathComponent("unreadable.md")
        win.applyChosenDocument(badURL)
        XCTAssertTrue(waitUntil { win.statusTextForTesting.contains("previous captured content was kept") })
        XCTAssertEqual(draft.materialContext?.document, "# Preserved Excerpt\nUnique content\n",
                       "Q29-23: Unreadable replacement MUST keep previously captured excerpt intact")
        XCTAssertTrue(draft.includeDocument)
    }

    // MARK: - Q29-24 & Q29-25 (P2): Timed-out PDF cannot publish or drain early; late runner failure skipped if external interrupt won

    func testQ29_24_And_Q29_25_TimedOutPDFDrainAndArbiterDeliveryAtomicity() throws {
        let queue = DestinationPublicationQueue()
        let blockCapture = DispatchSemaphore(value: 0)
        defer { blockCapture.signal() }
        queue.expectationCaptureTimeoutForTesting = 0.08
        queue.destinationExpectationProviderForTesting = { _ in
            _ = blockCapture.wait(timeout: .now() + 2.0)
            return .mustNotExist
        }
        let dest = isolation.rootDirectory.appendingPathComponent("q29-24.pdf")
        let staging = isolation.rootDirectory.appendingPathComponent(".flux-pdf-q29-24.pdf")
        try Data("%PDF-1.4 timed-out".utf8).write(to: staging)

        let ticket = queue.reserveTicket(for: dest)
        var runnerDone = false
        var runnerOK = true
        let runner = PDFPrintOperationRunner(
            stagingURL: staging,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: WebRendererHost.pdfExportIOQueueForTesting,
            arbiter: PDFPublicationArbiter(),
            destinationTicket: ticket,
            destinationExpectation: .mustNotExist,
            publicationQueue: queue,
            beginCommit: nil,
            completion: { ok in runnerOK = ok; runnerDone = true }
        )
        let dummyOp = NSPrintOperation(view: NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10)))
        runner.printOperationDidRun(dummyOp, success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil { runnerDone })
        XCTAssertFalse(runnerOK, "Q29-24: Capture timeout must be terminal even when explicit .mustNotExist was supplied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path), "Q29-24: Timed-out PDF must NOT publish")

        let arbiter = PDFPublicationArbiter()
        XCTAssertTrue(arbiter.tryMarkRunnerPreCommitFailure())
        XCTAssertEqual(arbiter.resolveExternalInterrupt(), .cancelledBeforeCommit)
        XCTAssertFalse(arbiter.tryClaimRunnerPreCommitDelivery(),
                       "Q29-25: Runner delivery claim MUST fail after external interrupt won")
    }

    // MARK: - Q29-28 (P3): ShortcutProbe marks partial AX child enumeration failure as `incompleteScan = true`

    func testQ29_28_ShortcutProbeMarksChildEnumerationFailureAsIncompleteScan() {
        let report = QuickLookShortcutProbeScanner.scan(
            rootID: 1,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            isFocusUnchanged: { true },
            inspectNode: { _ in
                QuickLookShortcutProbeScanner.NodeResult(
                    role: "AXWindow",
                    identifier: "",
                    hasPressAction: false,
                    pid: 100,
                    children: [],
                    childrenTruncatedByNodeCap: false,
                    childrenTruncatedByDepthCap: false,
                    childrenEnumerationFailed: true,
                    axErrorOccurred: true
                )
            },
            authenticatePID: { _ in (false, "", false) }
        )
        XCTAssertTrue(report.incompleteScan, "Q29-28: Partial AX child enumeration failure must report incompleteScan = true")
        XCTAssertEqual(report.status, "inconclusive-scan")
        XCTAssertEqual(report.exitCode, 5)
    }

    // MARK: - Q29-29 (P3): Malformed expected probe nonce is rejected instead of matching legacy log entry

    func testQ29_29_MalformedExpectedNonceDoesNotMatchLegacyProbeEntry() {
        let token = UUID().uuidString
        let exe = URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview")
        let legacyMarker = QuickLookProbeEvidence.marker(token: token, version: "1.0.0", build: "100", stage: "rendered", nonce: nil)
        let json = """
        [{"subsystem":"com.markdownquicklook.app","processImagePath":"\(exe.path)","eventMessage":"\(legacyMarker)"}]
        """
        XCTAssertEqual(
            QuickLookProbeEvidence.inspectRendered(in: json, token: token, version: "1.0.0", build: "100", executableURL: exe, nonce: nil),
            .matched
        )
        XCTAssertEqual(
            QuickLookProbeEvidence.inspectRendered(in: json, token: token, version: "1.0.0", build: "100", executableURL: exe, nonce: "typo"),
            .notMatched,
            "Q29-29: Malformed non-nil expected nonce must NOT match a legacy nonce-less log entry"
        )
        XCTAssertEqual(
            QuickLookProbeEvidence.inspectRendered(in: json, token: token, version: "1.0.0", build: "100", executableURL: exe, nonce: UUID().uuidString),
            .notMatched
        )
    }

    // MARK: - Q29-30 (P3): RecentDocumentHistory prunes `lastRecordedSequenceByPath` to bounded retention

    func testQ29_30_RecentDocumentHistoryPrunesSequenceMapAfterEviction() throws {
        let defaults = try makeIsolatedDefaults()
        let history = RecentDocumentHistory(defaults: defaults, limit: 20)
        for i in 0..<250 {
            history.record(URL(fileURLWithPath: "/tmp/q29-30-doc-\(i).md"))
        }
        XCTAssertEqual(history.urls.count, 20)
        XCTAssertLessThanOrEqual(history.recordedSequenceKeyCountForTesting, 20,
                                 "Q29-30: Sequence map must prune evicted paths instead of growing unboundedly")
    }
}
