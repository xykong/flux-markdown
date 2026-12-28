import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R23MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class R23MockSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var responseCount = 0
    var dataChunks: [Data] = []
    var finishCount = 0
    var failedError: Error?
    var onFinished: (() -> Void)?
    var onFailed: ((Error) -> Void)?

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    func didReceive(_ response: URLResponse) {
        responseCount += 1
    }

    func didReceive(_ data: Data) {
        dataChunks.append(data)
    }

    func didFinish() {
        finishCount += 1
        onFinished?()
    }

    func didFailWithError(_ error: Error) {
        failedError = error
        onFailed?(error)
    }
}

final class Round23SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r23-shared")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        SafePasteboard.writerOverride = nil
        R23MockURLProtocol.handler = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        SafePasteboard.writerOverride = nil
        R23MockURLProtocol.handler = nil
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.tests.r23.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeIsolatedPreviewController(
        store: SharedPreferenceStore? = nil,
        defaults: UserDefaults? = nil
    ) -> PreviewViewController {
        let d = defaults ?? makeIsolatedDefaults()
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let shared = store ?? SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let prefs = AppearancePreference(sharedStore: shared, localStore: d, migrateFromAppGroup: false)
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        return vc
    }

    private func spinMainRunLoop(seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private func waitUntil(timeout: TimeInterval = 3.0, condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return condition()
    }

    // MARK: - Q23-01: Retry Reading Attachment never deletes a restored staged or uploaded job

    func testQ23_01_RetryReadingAttachmentNeverDeletesRestoredJob() throws {
        var deleteRequests = 0
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R23MockURLProtocol.self]
        let mockClient = FeedbackAttachmentClient(configuration: cfg)
        R23MockURLProtocol.handler = { req in
            if req.httpMethod == "DELETE" {
                deleteRequests += 1
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let key = String(repeating: "a", count: 64)
        let zipBytes = Data("PK\u{03}\u{04}r23-01-zip".utf8)
        let sha = FeedbackAttachmentClient.digest(zipBytes)
        var job = FeedbackAttachmentJob(
            incident: incident,
            notes: "restored",
            includeDiagnostics: true,
            document: "",
            displayName: "doc.md",
            fingerprint: String(repeating: "b", count: 64),
            key: key,
            sharePublic: false,
            uploadState: .uploaded
        )
        job.receipt = FeedbackAttachmentReceipt(
            id: String(repeating: "1", count: 64),
            url: nil,
            size: zipBytes.count,
            sha256: sha,
            delete_token: String(repeating: "c", count: 64),
            expires_at: Int(Date().addingTimeInterval(86400).timeIntervalSince1970),
            visibility: "private"
        )
        job.zipSHA256 = sha
        job.zipSize = zipBytes.count
        try FileManager.default.createDirectory(at: job.folder, withIntermediateDirectories: true)
        try PrivateFileWriter.writeAtomic(zipBytes, to: job.zip)
        try PrivateFileWriter.writeAtomic(try JSONEncoder().encode(job), to: job.metadataFile)
        defer { try? FileManager.default.removeItem(at: job.folder) }

        let draft = IncidentDraft(incident)
        draft.preparedAttachmentJobKey = key
        draft.restoredUpload = true
        draft.includeDocument = true

        // First metadata inspection fails transiently (e.g., timeout) -> button displays "Retry Reading Attachment"
        var failReads = true
        IncidentReportWindow.defaultMetadataInspectorForTesting = { id in
            if failReads {
                return .transientIOError(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            }
            return FeedbackAttachmentJob.inspectMetadata(id)
        }

        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        win.attachmentClient = { mockClient }
        XCTAssertTrue(waitUntil { win.deleteAttachmentTitleForTesting == ErrorFeedback.text("Retry Reading Attachment") })

        // Restore reads BEFORE clicking "Retry Reading Attachment"
        failReads = false
        win.clickDeleteForTesting()

        XCTAssertTrue(waitUntil { win.deleteAttachmentTitleForTesting == ErrorFeedback.text("Delete Uploaded Attachment") })
        XCTAssertEqual(deleteRequests, 0, "Clicking Retry Reading Attachment must NEVER issue remote DELETE")
        XCTAssertTrue(FileManager.default.fileExists(atPath: job.folder.path), "Clicking Retry Reading Attachment must preserve staged/uploaded job folder")

        // Explicit second click on "Delete Uploaded Attachment" now deletes as requested.
        win.clickDeleteForTesting()
        XCTAssertTrue(waitUntil { !win.isUploadingOrDeletingForTesting && deleteRequests == 1 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.folder.path))
    }

    // MARK: - Q23-02: Switching to source after failed candidate + undo shows disk revision A

    func testQ23_02_SwitchingToSourceAfterFailedCandidateAndUndoShowsRevisionA() throws {
        let vc = makeIsolatedPreviewController()
        let fileURL = isolation.rootDirectory.appendingPathComponent("q23-02.md")
        let revA = "# Revision A\n"
        let revB = "# Revision B (failed candidate)\n"
        try revA.write(to: fileURL, atomically: true, encoding: .utf8)

        let prepExp = expectation(description: "prepare A")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 3.0)

        var shouldFailPreview = false
        vc.asyncScriptRunnerForTesting = { _, cb in
            if shouldFailPreview {
                cb(.failure(NSError(domain: "WKErrorDomain", code: 4)))
            } else {
                cb(.success(["status": ["status": "completed"]]))
            }
        }
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedPreviewForTesting })

        // Edit to B and fail preview render before DOM commit.
        shouldFailPreview = true
        try revB.write(to: fileURL, atomically: true, encoding: .utf8)
        let failExp = expectation(description: "reload B fails")
        vc.triggerAutoPollReloadForTesting { outcome in
            XCTAssertEqual(outcome, .failed)
            failExp.fulfill()
        }
        wait(for: [failExp], timeout: 3.0)

        // Undo back to exact bytes of A with a fresh file revision (atomic rename guarantees new inode/mtime).
        let tmp = isolation.rootDirectory.appendingPathComponent("q23-02-undo.md")
        try revA.write(to: tmp, atomically: true, encoding: .utf8)
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
        shouldFailPreview = false

        let undoExp = expectation(description: "poll A hits no-render branch")
        vc.triggerAutoPollReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            undoExp.fulfill()
        }
        wait(for: [undoExp], timeout: 3.0)
        XCTAssertEqual(vc.pendingMarkdownForTesting, revA, "No-render branch must refresh pendingMarkdown to disk revision A")

        var capturedSourceScript: String?
        vc.asyncScriptRunnerForTesting = nil
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("renderSource") {
                capturedSourceScript = script
                cb(["ok": true, "status": "completed"], nil)
            } else {
                cb(nil, nil)
            }
        }
        vc.toggleViewModeForTesting()
        XCTAssertTrue(waitUntil { capturedSourceScript != nil })
        XCTAssertTrue(capturedSourceScript?.contains("Revision A") == true, "Source view must display revision A")
        XCTAssertFalse(capturedSourceScript?.contains("Revision B") == true, "Source view must NOT display abandoned revision B")
    }

    // MARK: - Q23-03: Second confirmed PNG save succeeds after first drains, but refuses external edit

    func testQ23_03_OverlappingConfirmedSavesRetainSelfPublishedRevisionAndRefuseExternalEdit() throws {
        let queue = DestinationPublicationQueue()
        let dest = isolation.rootDirectory.appendingPathComponent("diagram.png")

        // Reserve BOTH tickets while destination does not exist (`.mustNotExist`).
        let t1 = queue.reserveTicket(for: dest)
        let t2 = queue.reserveTicket(for: dest)

        let bytes1 = Data("PNG-1".utf8)
        let bytes2 = Data("PNG-2".utf8)

        let done1 = expectation(description: "ticket 1 drains first")
        var err1: Error?
        queue.enqueueConfirmedWriteWithExpectation(ticket: t1, to: dest) { isSuperseded, exp, selfPub, done in
            XCTAssertFalse(isSuperseded())
            do {
                let rev = try PrivateFileWriter.writeAtomicWithExpectation(bytes1, to: dest, expectation: exp, selfPublishedRevision: selfPub)
                done(.succeeded, rev)
            } catch {
                err1 = error
                done(.failed, nil)
            }
            done1.fulfill()
        }
        wait(for: [done1], timeout: 3.0)
        XCTAssertNil(err1)
        XCTAssertEqual(try Data(contentsOf: dest), bytes1)

        // Now enqueue ticket 2 AFTER ticket 1 completely drained (highWater 1 < oldestInFlight 2).
        let done2 = expectation(description: "ticket 2 publishes cleanly")
        var err2: Error?
        queue.enqueueConfirmedWriteWithExpectation(ticket: t2, to: dest) { isSuperseded, exp, selfPub, done in
            XCTAssertFalse(isSuperseded())
            XCTAssertNotNil(selfPub, "Overlapping ticket 2 must still receive ticket 1's self-published revision")
            do {
                let rev = try PrivateFileWriter.writeAtomicWithExpectation(bytes2, to: dest, expectation: exp, selfPublishedRevision: selfPub)
                done(.succeeded, rev)
            } catch {
                err2 = error
                done(.failed, nil)
            }
            done2.fulfill()
        }
        wait(for: [done2], timeout: 3.0)
        XCTAssertNil(err2)
        XCTAssertEqual(try Data(contentsOf: dest), bytes2)

        // Verify external independent modification IS still refused!
        let dest2 = isolation.rootDirectory.appendingPathComponent("diagram-external.png")
        let u1 = queue.reserveTicket(for: dest2)
        let u2 = queue.reserveTicket(for: dest2)
        let u1Done = expectation(description: "u1 writes")
        queue.enqueueConfirmedWriteWithExpectation(ticket: u1, to: dest2) { _, exp, selfPub, done in
            let rev = try? PrivateFileWriter.writeAtomicWithExpectation(bytes1, to: dest2, expectation: exp, selfPublishedRevision: selfPub)
            done(rev != nil ? .succeeded : .failed, rev)
            u1Done.fulfill()
        }
        wait(for: [u1Done], timeout: 3.0)

        // External process replaces the file with independent content.
        let externalBytes = Data("EXTERNAL-USER-FILE".utf8)
        let extTmp = isolation.rootDirectory.appendingPathComponent("ext.tmp")
        try externalBytes.write(to: extTmp)
        _ = try FileManager.default.replaceItemAt(dest2, withItemAt: extTmp)

        let u2Done = expectation(description: "u2 refuses external edit")
        var u2Err: Error?
        queue.enqueueConfirmedWriteWithExpectation(ticket: u2, to: dest2) { _, exp, selfPub, done in
            do {
                let rev = try PrivateFileWriter.writeAtomicWithExpectation(bytes2, to: dest2, expectation: exp, selfPublishedRevision: selfPub)
                done(.succeeded, rev)
            } catch {
                u2Err = error
                done(.failed, nil)
            }
            u2Done.fulfill()
        }
        wait(for: [u2Done], timeout: 3.0)
        XCTAssertNotNil(u2Err, "Independent external replacement must be refused")
        XCTAssertEqual(try Data(contentsOf: dest2), externalBytes)
    }

    // MARK: - Q23-04: Four controllers queued on a 1-slot prepare tracker all complete without stalling

    func testQ23_04_FourControllersOnOneSlotPrepareTrackerAllComplete() throws {
        let tracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 1, maxPerPathSlots: 1)
        let fileURL = isolation.rootDirectory.appendingPathComponent("q23-04.md")
        try "# Shared\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let gates = (0..<4).map { _ in DispatchSemaphore(value: 0) }
        defer { for g in gates { g.signal() } }
        let startLock = NSLock()
        var startedFlags = [Bool](repeating: false, count: 4)
        var readCount = 0
        let countLock = NSLock()
        var completions = [Error?](repeating: NSError(domain: "unset", code: -1), count: 4)
        var completionCounts = [Int](repeating: 0, count: 4)
        let allDone = expectation(description: "all 4 prepares complete")
        allDone.expectedFulfillmentCount = 4

        var controllers: [PreviewViewController] = []
        for idx in 0..<4 {
            let vc = makeIsolatedPreviewController()
            vc.physicalPrepareTracker = tracker
            vc.fileReadTimeoutIntervalForTesting = 5.0
            vc.prepareFileReaderForTesting = { url, limit, cancel in
                startLock.lock()
                startedFlags[idx] = true
                startLock.unlock()
                _ = gates[idx].wait(timeout: .now() + 5.0)
                countLock.lock()
                readCount += 1
                countLock.unlock()
                return try PreviewFileReader.read(url, limit: limit, shouldCancel: cancel)
            }
            controllers.append(vc)
            vc.preparePreviewOfFile(at: fileURL) { err in
                completions[idx] = err
                completionCounts[idx] += 1
                allDone.fulfill()
            }
        }

        // Pump RunLoop.main so all 4 preparePreviewOfFile main-async blocks run (1 active, 3 queued).
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            startLock.lock()
            defer { startLock.unlock() }
            return startedFlags.contains(true)
        })
        spinMainRunLoop(seconds: 0.08)
        for idx in 0..<4 {
            gates[idx].signal()
            spinMainRunLoop(seconds: 0.05)
        }

        wait(for: [allDone], timeout: 5.0)
        XCTAssertEqual(readCount, 4, "All 4 queued controllers must execute their prepare read")
        XCTAssertEqual(completionCounts, [1, 1, 1, 1])
        for err in completions {
            XCTAssertNil(err)
        }
        _ = controllers
    }

    // MARK: - Q23-05: Stalled preference reader never blocks preparePreviewOfFile before starting file read

    func testQ23_05_StalledPreferenceReaderDoesNotBlockPreparePreview() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q23-05-prefs.plist")
        try (["showCopyButtons": true, "uiLanguage": "en"] as NSDictionary).write(to: plistURL)
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        let vc = makeIsolatedPreviewController(store: store)

        // Mutate plist on disk so fingerprint changes, then block disk reads behind a gate.
        let tmpPlist = isolation.rootDirectory.appendingPathComponent("q23-05-next.plist")
        try (["showCopyButtons": false, "uiLanguage": "de"] as NSDictionary).write(to: tmpPlist)
        _ = try FileManager.default.replaceItemAt(plistURL, withItemAt: tmpPlist)

        let prefGate = DispatchSemaphore(value: 0)
        defer { prefGate.signal() }
        store.diskDataReaderForTesting = { url in
            _ = prefGate.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }

        let docURL = isolation.rootDirectory.appendingPathComponent("q23-05.md")
        try "# Fast doc\n".write(to: docURL, atomically: true, encoding: .utf8)

        let docReadStarted = expectation(description: "document read starts while pref reader is still blocked")
        let prepFinished = expectation(description: "prepare finishes before pref reader unblocks")
        vc.prepareFileReaderForTesting = { url, limit, cancel in
            docReadStarted.fulfill()
            return try PreviewFileReader.read(url, limit: limit, shouldCancel: cancel)
        }

        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepFinished.fulfill()
        }

        // Must complete BEFORE prefGate is released!
        wait(for: [docReadStarted, prepFinished], timeout: 2.0)
        prefGate.signal()
    }

    // MARK: - Q23-06: Appends beyond preview limit preserve displayedEndByte and skip unchanged re-render

    func testQ23_06_AppendsBeyondPreviewLimitKeepDisplayedEndConstant() throws {
        let limit = 32
        let asciiURL = isolation.rootDirectory.appendingPathComponent("q23-06-ascii.md")
        let prefix = String(repeating: "a", count: 40)
        try prefix.write(to: asciiURL, atomically: true, encoding: .utf8)
        let snap1 = try PreviewFileReader.read(asciiURL, limit: limit)
        XCTAssertTrue(snap1.isTruncated)
        XCTAssertEqual(snap1.displayedEndByte, UInt64(limit))
        XCTAssertEqual(snap1.size, 40)

        // Append beyond the preview limit: displayedEndByte MUST stay 32 while total size grows.
        let grown = prefix + String(repeating: "b", count: 50)
        try grown.write(to: asciiURL, atomically: true, encoding: .utf8)
        let snap2 = try PreviewFileReader.read(asciiURL, limit: limit)
        XCTAssertTrue(snap2.isTruncated)
        XCTAssertEqual(snap2.displayedEndByte, UInt64(limit))
        XCTAssertEqual(snap2.size, 90)

        // Multibyte UTF-8 split at limit: 30 ASCII bytes + 3-byte '中' (0xE4 0xB8 0xAD) split after byte 2 -> trims 2 bytes -> displayedEndByte == 30.
        let utf8URL = isolation.rootDirectory.appendingPathComponent("q23-06-utf8.md")
        let utf8Head = String(repeating: "x", count: 30) + "中" + String(repeating: "y", count: 20)
        try utf8Head.write(to: utf8URL, atomically: true, encoding: .utf8)
        let utf8Snap1 = try PreviewFileReader.read(utf8URL, limit: limit)
        XCTAssertTrue(utf8Snap1.isTruncated)
        XCTAssertEqual(utf8Snap1.trimmedTrailingBytes, 2)
        XCTAssertEqual(utf8Snap1.displayedEndByte, 30)

        try (utf8Head + "zzzzzzzz").write(to: utf8URL, atomically: true, encoding: .utf8)
        let utf8Snap2 = try PreviewFileReader.read(utf8URL, limit: limit)
        XCTAssertEqual(utf8Snap2.displayedEndByte, 30)
        XCTAssertGreaterThan(utf8Snap2.size, utf8Snap1.size)
    }

    // MARK: - Q23-07: Follow does not suspend before rendererReady; suspends after 3 bad replies once ready

    func testQ23_07_FollowWaitsForRendererReadyBeforeCountingStatusFailures() throws {
        let vc = makeIsolatedPreviewController()
        let fileURL = isolation.rootDirectory.appendingPathComponent("q23-07.md")
        try "# Follow test\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 3.0)

        // Renderer is NOT ready yet (handshake pending).
        var statusPolls = 0
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                statusPolls += 1
                cb(nil, nil)
            } else {
                cb(nil, nil)
            }
        }
        vc.startFollowingForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        for _ in 0..<4 {
            vc.triggerFollowPollTickForTesting()
            spinMainRunLoop(seconds: 0.02)
        }
        XCTAssertEqual(statusPolls, 0, "Status polling must not run before rendererReady handshake")
        XCTAssertTrue(vc.isFollowEnabledForTesting, "Follow must stay enabled while waiting for rendererReady")
        XCTAssertTrue(vc.currentAllNoticesForTesting().isEmpty)

        // Now deliver rendererReady and deliver 3 bad status replies -> Follow MUST suspend cleanly.
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedPreviewForTesting })

        for expected in 1...3 {
            vc.triggerFollowPollTickForTesting()
            XCTAssertTrue(waitUntil(timeout: 2.0) { statusPolls >= expected },
                          "Follow status poll #\(expected) should complete before firing next tick")
        }
        XCTAssertEqual(statusPolls, 3)
        XCTAssertFalse(vc.isFollowEnabledForTesting, "Three consecutive bad replies after readiness must suspend Follow")
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "follow-status" })
    }

    // MARK: - Q23-08: Stale size check cannot overwrite newer size or launch oversized host

    func testQ23_08_StalePausedSearchSizeCheckDoesNotLaunchOversizedHost() throws {
        let vc = makeIsolatedPreviewController()
        let fileURL = isolation.rootDirectory.appendingPathComponent("q23-08.md")
        try "# Small\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 3.0)

        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedPreviewForTesting })

        // Enable Follow and mark it paused via status poll.
        vc.startFollowingForTesting()
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb(["paused": true, "selected": false, "copying": false], nil)
            } else {
                cb(nil, nil)
            }
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { vc.isFollowPausedForTesting })

        var searchLaunchCalls = 0
        vc.searchDocumentOutcomeOpener = { _, reply in
            searchLaunchCalls += 1
            reply(.confirmed)
        }

        // Gate paused-Follow Search size recheck so a newer reload finishes above 32 MiB first!
        let probeStarted = DispatchSemaphore(value: 0)
        let probeRelease = DispatchSemaphore(value: 0)
        let oversized = UInt64(BoundedFileReader.documentLimit) + 1024
        vc.searchSizeRecheckForTesting = { _ in
            probeStarted.signal()
            _ = probeRelease.wait(timeout: .now() + 5.0)
            return 1024 // stale small size!
        }

        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(probeStarted.wait(timeout: .now() + 2.0), .success)

        // While the stale probe is blocked, simulate a fresh reload observing oversized > 32 MiB.
        vc.userStopsFollowingForTesting()
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            let rev = PreviewFileRevision.syntheticForTesting(size: oversized, modifiedSec: 10, inode: 999)
            return PreviewFileReader.Snapshot(content: "# Oversized\n", isTruncated: true, revision: rev, sampledByteCount: 12)
        }
        let reloadExp = expectation(description: "oversized reload")
        vc.triggerManualReloadForTesting { _ in reloadExp.fulfill() }
        wait(for: [reloadExp], timeout: 3.0)
        XCTAssertEqual(vc.previewFileSizeForTesting, oversized)

        // Now release the stale small probe reply: it MUST NOT overwrite size or launch host Search!
        probeRelease.signal()
        spinMainRunLoop(seconds: 0.1)
        XCTAssertEqual(vc.previewFileSizeForTesting, oversized, "Stale probe must not overwrite newer oversized measurement")
        XCTAssertEqual(searchLaunchCalls, 0, "Stale probe must not launch host Search for an oversized document")
    }

    // MARK: - Q23-09: Preview & Source growing past limit present recovery and respect dismissal

    func testQ23_09_CompactPreviewAndSourceGrowingPastLimitPresentRecoveryAndRespectDismissal() throws {
        let vc = makeIsolatedPreviewController()
        vc.setPreviewModeForTesting(.compact)
        let fileURL = isolation.rootDirectory.appendingPathComponent("q23-09.md")
        try "# Small\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let prepExp = expectation(description: "prepare small")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 3.0)

        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedPreviewForTesting })
        XCTAssertTrue(vc.currentLimitNoticesForTesting().isEmpty)

        // Grow to 3 MiB (truncated, within 32 MiB host limit).
        let size3MB: UInt64 = 3 * 1024 * 1024
        var simulatedSize = size3MB
        var simulatedTruncated = true
        var simulatedInode: ino_t = 100
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            simulatedInode += 1
            let rev = PreviewFileRevision.syntheticForTesting(size: simulatedSize, modifiedSec: Int(simulatedInode), inode: simulatedInode)
            return PreviewFileReader.Snapshot(content: "# Head \(simulatedInode)\n", isTruncated: simulatedTruncated, revision: rev, sampledByteCount: 16)
        }

        let grow1 = expectation(description: "grow to 3MB")
        vc.triggerAutoPollReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            grow1.fulfill()
        }
        wait(for: [grow1], timeout: 3.0)

        let notices3MB = vc.currentLimitNoticesForTesting()
        XCTAssertEqual(notices3MB.count, 1, "Growing past preview limit must present a limit notice on commit")
        XCTAssertEqual(notices3MB.first?.failureKind, .previewLimit)
        XCTAssertEqual(notices3MB.first?.primaryRecoveryTitleForTesting, ErrorFeedback.text("Open in FluxMarkdown"))

        // Dismiss the notice, then grow to 3.5 MiB (same `.previewLimit` class): dismissal MUST be respected.
        notices3MB.first?.triggerCloseForTesting()
        XCTAssertTrue(vc.currentLimitNoticesForTesting().isEmpty)
        simulatedSize = 3_500_000
        let growSameClass = expectation(description: "grow same class")
        vc.triggerAutoPollReloadForTesting { _ in growSameClass.fulfill() }
        wait(for: [growSameClass], timeout: 3.0)
        XCTAssertTrue(vc.currentLimitNoticesForTesting().isEmpty, "Unchanged limit class must respect user dismissal")

        // Cross into > 32 MiB (`.previewLimitBeyondApp`): MUST present the new limit class!
        simulatedSize = UInt64(BoundedFileReader.documentLimit) + 4096
        let growBeyond = expectation(description: "grow beyond 32MB")
        vc.triggerAutoPollReloadForTesting { _ in growBeyond.fulfill() }
        wait(for: [growBeyond], timeout: 3.0)
        XCTAssertEqual(vc.currentLimitNoticesForTesting().first?.failureKind, .previewLimitBeyondApp)
        XCTAssertEqual(vc.currentLimitNoticesForTesting().first?.primaryRecoveryTitleForTesting, ErrorFeedback.text("Reveal in Finder"))

        // Shrink back to whole (< 2 MiB): MUST clear limit notices!
        simulatedSize = 512
        simulatedTruncated = false
        let shrinkWhole = expectation(description: "shrink to whole")
        vc.triggerAutoPollReloadForTesting { _ in shrinkWhole.fulfill() }
        wait(for: [shrinkWhole], timeout: 3.0)
        XCTAssertTrue(vc.currentLimitNoticesForTesting().isEmpty)

        // Switch to Source view and cross into truncation again -> MUST present limit recovery in Source view too!
        vc.evalScriptRunnerForTesting = { _, cb in cb(["ok": true, "status": "completed"], nil) }
        vc.toggleViewModeForTesting()
        spinMainRunLoop(seconds: 0.05)

        simulatedSize = size3MB
        simulatedTruncated = true
        let growSource = expectation(description: "source view grows past limit")
        vc.triggerAutoPollReloadForTesting { _ in growSource.fulfill() }
        wait(for: [growSource], timeout: 3.0)
        XCTAssertEqual(vc.currentLimitNoticesForTesting().first?.failureKind, .previewLimit)
        XCTAssertEqual(vc.currentLimitNoticesForTesting().first?.primaryRecoveryTitleForTesting, ErrorFeedback.text("Open in FluxMarkdown"))
    }

    // MARK: - Q23-10: Retained truncation notice keeps Open in FluxMarkdown active until replacement commits

    func testQ23_10_RetainedTruncationNoticeKeepsOpenButtonActiveUntilCommit() throws {
        let vc = makeIsolatedPreviewController()
        vc.setPreviewModeForTesting(.compact)
        let fileURL = isolation.rootDirectory.appendingPathComponent("q23-10.md")
        try "# Big\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let size3MB: UInt64 = 3 * 1024 * 1024
        vc.prepareFileReaderForTesting = { _, _, _ in
            let rev = PreviewFileRevision.syntheticForTesting(size: size3MB, modifiedSec: 1, inode: 10)
            return PreviewFileReader.Snapshot(content: "# Truncated\n", isTruncated: true, revision: rev, sampledByteCount: 12)
        }
        let prepExp = expectation(description: "prepare truncated")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        var failRender = false
        vc.asyncScriptRunnerForTesting = { _, cb in
            if failRender {
                cb(.failure(NSError(domain: "WKErrorDomain", code: 4)))
            } else {
                cb(.success(["status": ["status": "completed"]]))
            }
        }
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedPreviewForTesting })

        let limitNotice = try XCTUnwrap(vc.currentLimitNoticesForTesting().first)

        // File shrinks below preview limit, but replacement render FAILS before commit!
        failRender = true
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            let rev = PreviewFileRevision.syntheticForTesting(size: 512, modifiedSec: 2, inode: 11)
            return PreviewFileReader.Snapshot(content: "# Small\n", isTruncated: false, revision: rev, sampledByteCount: 8)
        }
        let failReload = expectation(description: "smaller replacement fails")
        vc.triggerAutoPollReloadForTesting { outcome in
            XCTAssertEqual(outcome, .failed)
            failReload.fulfill()
        }
        wait(for: [failReload], timeout: 3.0)

        // Old limit notice stays mounted and its Open in FluxMarkdown button MUST still launch!
        var openedURLs: [URL] = []
        vc.readingDocumentOutcomeOpener = { url, reply in
            openedURLs.append(url)
            reply(.confirmed)
        }
        limitNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(openedURLs, [fileURL], "Retained truncation notice must still open host before replacement commits")

        // Once full-document replacement succeeds and commits, old limit notice must be retired.
        failRender = false
        let commitExp = expectation(description: "full replacement commits")
        vc.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            commitExp.fulfill()
        }
        wait(for: [commitExp], timeout: 3.0)
        XCTAssertTrue(vc.currentLimitNoticesForTesting().isEmpty)
    }

    // MARK: - Q23-11: Commit promotes staged image reads; discard cancels staged while keeping committed

    func testQ23_11_StagedAndCommittedImageReadsRetireIndependently() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q23-11-imgs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let imgA = dir.appendingPathComponent("a.png")
        let imgB = dir.appendingPathComponent("b.png")
        let dataA = Data("IMG-A-BYTES".utf8)
        let dataB = Data("IMG-B-BYTES".utf8)
        try dataA.write(to: imgA)
        try dataB.write(to: imgB)

        func makeResource(_ url: URL) throws -> AuthorizedLocalResource {
            let canonical = url.resolvingSymlinksInPath().standardizedFileURL
            let parent = canonical.deletingLastPathComponent()
            let st = try BoundedFileReader.statSecureNoFollow(relativeTo: parent, relativeComponents: [canonical.lastPathComponent])
            return AuthorizedLocalResource(
                canonicalURL: canonical,
                trustedRootURL: parent,
                relativeComponents: [canonical.lastPathComponent],
                identity: st.identity,
                rootIdentity: st.rootIdentity,
                size: st.size,
                mimeType: "image/png",
                modifiedSec: st.stat.st_mtimespec.tv_sec,
                modifiedNsec: st.stat.st_mtimespec.tv_nsec,
                changedSec: st.stat.st_ctimespec.tv_sec,
                changedNsec: st.stat.st_ctimespec.tv_nsec
            )
        }

        let resA = try makeResource(imgA)
        let resB = try makeResource(imgB)
        let webView = WKWebView(frame: .zero)

        // Scenario 1: Commit B cancels A-only task and finishes B-only task cleanly.
        let handler1 = LocalSchemeHandler()
        let gate1 = DispatchSemaphore(value: 0)
        let startedA1 = DispatchSemaphore(value: 0)
        let startedB1 = DispatchSemaphore(value: 0)
        handler1.readResourceOverride = { res, _, _ in
            if res.canonicalPath == resA.canonicalPath {
                startedA1.signal()
                _ = gate1.wait(timeout: .now() + 5.0)
                return dataA
            } else {
                startedB1.signal()
                _ = gate1.wait(timeout: .now() + 5.0)
                return dataB
            }
        }
        _ = handler1.setAuthorizedResources([resA], baseDirectory: dir)
        let stagedGen1 = handler1.stageAuthorizedResources([resB], baseDirectory: dir)

        let taskA1 = R23MockSchemeTask(url: URL(string: "local-md://\(resA.canonicalPath)")!)
        let taskB1 = R23MockSchemeTask(url: URL(string: "local-md://\(resB.canonicalPath)")!)
        let b1Finished = expectation(description: "B finishes after commit")
        taskB1.onFinished = { b1Finished.fulfill() }

        handler1.webView(webView, start: taskA1)
        handler1.webView(webView, start: taskB1)
        XCTAssertEqual(startedA1.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(startedB1.wait(timeout: .now() + 2.0), .success)

        XCTAssertTrue(handler1.commitStagedResources(generation: stagedGen1))
        gate1.signal(); gate1.signal()
        wait(for: [b1Finished], timeout: 3.0)
        XCTAssertEqual(taskB1.finishCount, 1)
        XCTAssertNil(taskB1.failedError)
        XCTAssertEqual(taskB1.dataChunks.first, dataB)
        XCTAssertEqual((taskA1.failedError as? CocoaError)?.code, .userCancelled)

        // Scenario 2: Discard B cancels B-only task and finishes A-only task cleanly.
        let handler2 = LocalSchemeHandler()
        let gate2 = DispatchSemaphore(value: 0)
        let startedA2 = DispatchSemaphore(value: 0)
        let startedB2 = DispatchSemaphore(value: 0)
        handler2.readResourceOverride = { res, _, _ in
            if res.canonicalPath == resA.canonicalPath {
                startedA2.signal()
                _ = gate2.wait(timeout: .now() + 5.0)
                return dataA
            } else {
                startedB2.signal()
                _ = gate2.wait(timeout: .now() + 5.0)
                return dataB
            }
        }
        _ = handler2.setAuthorizedResources([resA], baseDirectory: dir)
        let stagedGen2 = handler2.stageAuthorizedResources([resB], baseDirectory: dir)

        let taskA2 = R23MockSchemeTask(url: URL(string: "local-md://\(resA.canonicalPath)")!)
        let taskB2 = R23MockSchemeTask(url: URL(string: "local-md://\(resB.canonicalPath)")!)
        let a2Finished = expectation(description: "A finishes after B discard")
        taskA2.onFinished = { a2Finished.fulfill() }

        handler2.webView(webView, start: taskA2)
        handler2.webView(webView, start: taskB2)
        XCTAssertEqual(startedA2.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(startedB2.wait(timeout: .now() + 2.0), .success)

        handler2.discardStagedResources(generation: stagedGen2)
        gate2.signal(); gate2.signal()
        wait(for: [a2Finished], timeout: 3.0)
        XCTAssertEqual(taskA2.finishCount, 1)
        XCTAssertNil(taskA2.failedError)
        XCTAssertEqual(taskA2.dataChunks.first, dataA)
        XCTAssertEqual((taskB2.failedError as? CocoaError)?.code, .userCancelled)
    }

    // MARK: - Q23-12: Renderer loss during image analysis fails manual reload promptly once

    func testQ23_12_RendererLossDuringImageAnalysisFailsManualReloadPromptlyOnce() throws {
        let vc = makeIsolatedPreviewController()
        let fileURL = isolation.rootDirectory.appendingPathComponent("q23-12.md")
        try "# Initial\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedPreviewForTesting })

        // Block image analysis on next manual reload, then simulate WebContent process termination.
        let enteredLock = NSLock()
        var analysisEntered = false
        let releaseAnalysis = DispatchSemaphore(value: 0)
        defer { releaseAnalysis.signal() }
        vc.beforeImageAnalysisCompleteForTesting = {
            enteredLock.lock()
            analysisEntered = true
            enteredLock.unlock()
            _ = releaseAnalysis.wait(timeout: .now() + 5.0)
        }

        var outcomes: [QuickLookReloadOutcome] = []
        let failedImmediately = expectation(description: "manual reload fails immediately on renderer loss")
        vc.triggerManualReloadForTesting { outcome in
            outcomes.append(outcome)
            failedImmediately.fulfill()
        }

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            enteredLock.lock()
            defer { enteredLock.unlock() }
            return analysisEntered
        })
        let activeWebView = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? WKWebView }.first)
        vc.webViewWebContentProcessDidTerminate(activeWebView)

        // Must fail BEFORE releasing the blocked analysis worker!
        wait(for: [failedImmediately], timeout: 1.5)
        XCTAssertEqual(outcomes, [.failed])

        // Releasing the worker must produce ZERO duplicate callbacks.
        releaseAnalysis.signal()
        spinMainRunLoop(seconds: 0.1)
        XCTAssertEqual(outcomes, [.failed])
    }

    // MARK: - Q23-13 & Q23-14: Preference store instability and transient I/O errors

    func testQ23_13_TwoConsecutivePreferenceReplacementsNeverPinStaleValue() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q23-13.plist")
        let writer = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        writer.set("A", forKey: "codeHighlightTheme")
        XCTAssertTrue(writer.synchronize())

        let reader = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        XCTAssertEqual(reader.string(forKey: "codeHighlightTheme"), "A")

        // Publish B externally, then inject two consecutive replacements (B->C1 on attempt 0, C1->C2 on attempt 1)
        writer.set("B", forKey: "codeHighlightTheme")
        XCTAssertTrue(writer.synchronize())

        var hookCount = 0
        reader.afterDiskReadBeforeFingerprintCapture = {
            hookCount += 1
            if hookCount == 1 {
                writer.set("C1", forKey: "codeHighlightTheme")
                XCTAssertTrue(writer.synchronize())
            } else if hookCount == 2 {
                writer.set("C2", forKey: "codeHighlightTheme")
                XCTAssertTrue(writer.synchronize())
            }
        }

        // Unstable read keeps last coherent snapshot ("A") without pinning "C1" under "C2"'s fingerprint.
        XCTAssertEqual(reader.string(forKey: "codeHighlightTheme"), "A")
        XCTAssertEqual(hookCount, 2)

        // Leave C2 untouched on disk: the very next refresh MUST observe "C2"!
        XCTAssertEqual(reader.string(forKey: "codeHighlightTheme"), "C2")
    }

    func testQ23_14_TransientPreferenceReadErrorRecoversWhileMalformedBytesParseOnce() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q23-14.plist")
        try (["codeHighlightTheme": "nord"] as NSDictionary).write(to: plistURL)

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        XCTAssertEqual(store.string(forKey: "codeHighlightTheme"), "nord")

        // Write a new valid plist to advance fingerprint, then fail the first open/read transiently.
        let tmp = isolation.rootDirectory.appendingPathComponent("q23-14-next.plist")
        try (["codeHighlightTheme": "dracula"] as NSDictionary).write(to: tmp)
        _ = try FileManager.default.replaceItemAt(plistURL, withItemAt: tmp)

        var shouldThrow = true
        store.diskDataReaderForTesting = { url in
            if shouldThrow {
                shouldThrow = false
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try Data(contentsOf: url)
        }
        // First read sees transient EIO and keeps coherent cache "nord".
        XCTAssertEqual(store.string(forKey: "codeHighlightTheme"), "nord")
        // Second read at the EXACT same fingerprint recovers to "dracula"!
        XCTAssertEqual(store.string(forKey: "codeHighlightTheme"), "dracula")

        // Truly malformed bytes still suppress repeated parsing for the same fingerprint.
        store.diskDataReaderForTesting = nil
        let badTmp = isolation.rootDirectory.appendingPathComponent("q23-14-bad.plist")
        try Data("not-a-plist-at-all".utf8).write(to: badTmp)
        _ = try FileManager.default.replaceItemAt(plistURL, withItemAt: badTmp)
        store.resetDiskReloadCountForTesting()
        XCTAssertEqual(store.string(forKey: "codeHighlightTheme"), "dracula")
        XCTAssertEqual(store.string(forKey: "codeHighlightTheme"), "dracula")
        XCTAssertEqual(store.diskReloadCountForTesting, 1, "Malformed plist bytes must parse at most once per fingerprint")
    }

    // MARK: - Q23-15: Failed path copy shows selectable path immediately and retries with real writer

    func testQ23_15_FailedPathCopyRevealsSelectableImmediatelyAndRetriesWithRealWriter() throws {
        let missingURL = isolation.rootDirectory.appendingPathComponent("missing-parent/q23-15.md")
        var writeAttempts = 0
        var allowWrite = false

        // 1. IncidentNotice.attachDocumentHandoffFailure flow
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 320))
        IncidentNotice.setDocumentToken(UUID(), for: host)
        IncidentNotice.revealInspectorForTesting = { _ in
            .missingFile(parentDirectory: nil, error: NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoSuchFile.rawValue))
        }
        IncidentNotice.revealCopyTextWriterForTesting = { path in
            writeAttempts += 1
            XCTAssertEqual(path, missingURL.path)
            return allowWrite
        }

        let inc = ErrorIncident(kind: .fileRead, source: .quicklook)
        let handoffNotice = IncidentNotice.attachDocumentHandoffFailure(to: host, incident: inc, fileURL: missingURL)
        handoffNotice.performPrimaryRecoveryForTesting() // triggers Reveal in Finder -> missingFile -> Copy Document Path notice

        XCTAssertTrue(waitUntil {
            host.subviews.compactMap { $0 as? IncidentNotice }
                .contains { $0.primaryRecoveryTitleForTesting == ErrorFeedback.text("Copy Document Path") }
        })
        let copyPrompt = try XCTUnwrap(host.subviews.compactMap { $0 as? IncidentNotice }.last)
        copyPrompt.performPrimaryRecoveryForTesting() // 1st copy attempt fails -> must reveal selectable path IMMEDIATELY!

        XCTAssertEqual(writeAttempts, 1)
        let copyFailureNotice = try XCTUnwrap(host.subviews.compactMap { $0 as? IncidentNotice }.last)
        XCTAssertEqual(copyFailureNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Copy Document Path"))
        XCTAssertTrue(copyFailureNotice.allTextFieldStringsForTesting.contains(missingURL.path), "Selectable path must be visible immediately after first copy failure")

        // Pasteboard recovers -> clicking retry MUST perform a real second write and dismiss!
        allowWrite = true
        copyFailureNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(writeAttempts, 2)
        XCTAssertNil(copyFailureNotice.superview)
    }

    // MARK: - Q23-16: Quick Look fallback window hides Save Report while host mode permits it

    func testQ23_16_QuickLookFallbackWindowHidesSaveReportAndHostModeAllowsIt() throws {
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }

        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let qlDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .quicklook))
        let qlWin = IncidentReportWindow(draft: qlDraft)
        openedWindows.append(qlWin)
        qlWin.updateStatus(failed: nil, hostHandoffFailure: .init(action: .hostMaterials, outcome: .failed))
        XCTAssertFalse(qlWin.isFailureActionsHiddenForTesting)
        XCTAssertTrue(qlWin.isSaveReportHiddenForTesting, "Quick Look fallback must NOT offer Save Report")

        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        let hostDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        let hostWin = IncidentReportWindow(draft: hostDraft)
        openedWindows.append(hostWin)
        hostWin.updateStatus(failed: true)
        XCTAssertFalse(hostWin.isFailureActionsHiddenForTesting)
        XCTAssertFalse(hostWin.isSaveReportHiddenForTesting, "Host mode must still offer Save Report")
    }

    // MARK: - Q23-17: Tracking persistence failure surfaces inline warning and retries without second tab

    func testQ23_17_DirectFeedbackTrackingFailureSurfacesInlineWarningAndRetriesWithoutSecondTab() throws {
        // 1. Launcher level: prompt failure returns `.confirmedTrackingPending` and coalesced retry persists without opening a 2nd tab
        let launcher = DirectFeedbackIssueLauncher(coordinator: FeedbackHandoffBrokerCoordinator(), maxPendingRegistrations: 4)
        launcher.markerWaitTimeoutForTesting = 0.2
        launcher.maxAutoRetryAttempts = 2
        launcher.autoRetryDelayForTesting = 5.0 // keep manual coalesced retry deterministic first
        let inc = ErrorIncident(kind: .renderer, source: .quicklook)
        let opID = UUID()
        let req = IncidentFeedbackRequest(incident: inc, includeDiagnostics: true, notes: "track", review: false, operationID: opID, trackReplies: true)
        let reqData = try JSONEncoder().encode(req)

        var browserOpens = 0
        var allowPersist = false
        let firstExp = expectation(description: "first launch reports tracking pending")
        var firstStatus: BrokerLaunchStatus?
        launcher.launchWithStatus(
            requestData: reqData,
            opener: { _ in browserOpens += 1; return true },
            persistMarker: { _ in allowPersist },
            reply: { status in
                firstStatus = status
                firstExp.fulfill()
            }
        )
        wait(for: [firstExp], timeout: 3.0)
        XCTAssertEqual(browserOpens, 1)
        XCTAssertEqual(firstStatus, .confirmedTrackingPending)

        // Coalesced retry with same opID while persistence now succeeds -> returns `.confirmed` with ZERO second browser open!
        allowPersist = true
        let secondExp = expectation(description: "coalesced retry resolves tracking")
        var secondStatus: BrokerLaunchStatus?
        launcher.launchWithStatus(
            requestData: reqData,
            opener: { _ in browserOpens += 1; return true },
            persistMarker: { _ in allowPersist },
            reply: { status in
                secondStatus = status
                secondExp.fulfill()
            }
        )
        wait(for: [secondExp], timeout: 3.0)
        XCTAssertEqual(secondStatus, .confirmed)
        XCTAssertEqual(browserOpens, 1, "Retry must NOT open a second GitHub tab")

        // 2. Inline IncidentNotice level: `.confirmedTrackingPending` surfaces inline warning without a report window
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 320))
        IncidentNotice.setDocumentToken(UUID(), for: host)
        let inlineInc = ErrorIncident(kind: .renderer, source: .quicklook)
        var sentOpIDs: [UUID?] = []
        var nextOutcome: SearchLaunchOutcome = .confirmedTrackingPending
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, _, finish in
            sentOpIDs.append(IncidentFeedbackRequest.decode(data)?.operationID)
            finish(nextOutcome)
        }
        let origNotice = IncidentNotice.attach(to: host, incident: inlineInc)
        origNotice.triggerReportForTesting()
        let dTrack = Date().addingTimeInterval(2.0)
        while sentOpIDs.isEmpty && Date() < dTrack {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        let warningNotice = try XCTUnwrap(host.subviews.compactMap { $0 as? IncidentNotice }.last)
        XCTAssertTrue(warningNotice.isFallbackOverlay)
        XCTAssertTrue(
            warningNotice.allTextFieldStringsForTesting.contains { $0.contains("automatic reply tracking") },
            "Inline notice must display reply-tracking warning when no report window exists"
        )
        XCTAssertNil(ErrorFeedback.windowForTesting(incidentID: inlineInc.id))

        // Clicking Try Again routes through marker-only reply-tracking registration (Q24-12),
        // never re-invoking openPrefilledFeedbackIssue, and dismisses the warning on `.confirmed`.
        var retriedIncidentIDs: [UUID?] = []
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = { data, finish in
            retriedIncidentIDs.append(PendingDirectFeedbackRegistration.decode(data)?.incidentID)
            finish(.confirmed)
        }
        defer { ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil }
        warningNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(sentOpIDs.count, 1, "Tracking retry must NOT re-invoke browser open")
        XCTAssertEqual(retriedIncidentIDs, [inlineInc.id], "Tracking retry must use marker-only registration for this incident")
        XCTAssertNil(warningNotice.superview)
    }

    // MARK: - Q23-18: Export resolver handles file://localhost/ identically to file:///

    func testQ23_18_ExportResolverHandlesLocalhostFileURLs() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q23-18")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pngURL = dir.appendingPathComponent("figure.png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        try pngBytes.write(to: pngURL)

        let canonical = pngURL.resolvingSymlinksInPath().standardizedFileURL
        let parent = canonical.deletingLastPathComponent()
        let st = try BoundedFileReader.statSecureNoFollow(relativeTo: parent, relativeComponents: [canonical.lastPathComponent])
        let resource = AuthorizedLocalResource(
            canonicalURL: canonical,
            trustedRootURL: parent,
            relativeComponents: [canonical.lastPathComponent],
            identity: st.identity,
            rootIdentity: st.rootIdentity,
            size: st.size,
            mimeType: "image/png",
            modifiedSec: st.stat.st_mtimespec.tv_sec,
            modifiedNsec: st.stat.st_mtimespec.tv_nsec,
            changedSec: st.stat.st_ctimespec.tv_sec,
            changedNsec: st.stat.st_ctimespec.tv_nsec
        )
        let snapshot = LocalSchemeHandler.AuthorizedResourcesSnapshot(
            generation: 1,
            resources: [resource.canonicalPath: resource],
            prefixAliases: [],
            limits: .default
        )

        let pkgTriple = HTMLExportPackage(
            html: "<img src=\"__SLOT_0__\">",
            slots: [ExportImageSlot(token: "__SLOT_0__", attribute: "src", required: true, candidates: [
                ExportImageCandidate(url: "file://\(canonical.path)", descriptor: nil, isLocal: true, fragment: nil, selected: true)
            ], groupId: nil)]
        )
        let pkgLocalhost = HTMLExportPackage(
            html: "<img src=\"__SLOT_0__\">",
            slots: [ExportImageSlot(token: "__SLOT_0__", attribute: "src", required: true, candidates: [
                ExportImageCandidate(url: "file://localhost\(canonical.path)", descriptor: nil, isLocal: true, fragment: nil, selected: true)
            ], groupId: nil)]
        )
        let pkgRemote = HTMLExportPackage(
            html: "<img src=\"__SLOT_0__\">",
            slots: [ExportImageSlot(token: "__SLOT_0__", attribute: "src", required: true, candidates: [
                ExportImageCandidate(url: "file://remote-host.example\(canonical.path)", descriptor: nil, isLocal: true, fragment: nil, selected: true)
            ], groupId: nil)]
        )

        let resTriple = HTMLExportAssembler.assemble(package: pkgTriple, snapshot: snapshot)
        let resLocalhost = HTMLExportAssembler.assemble(package: pkgLocalhost, snapshot: snapshot)
        let resRemote = HTMLExportAssembler.assemble(package: pkgRemote, snapshot: snapshot)

        guard case .success(let htmlTriple) = resTriple,
              case .success(let htmlLocalhost) = resLocalhost else {
            XCTFail("Both file:/// and file://localhost/ must assemble cleanly")
            return
        }
        XCTAssertEqual(htmlTriple, htmlLocalhost)
        XCTAssertTrue(htmlLocalhost.contains(pngBytes.base64EncodedString()))
        if case .failure(.missingResource) = resRemote {
            // Expected rejection for non-localhost remote host
        } else {
            XCTFail("Non-localhost remote file:// host must be rejected with .missingResource")
        }
    }

    // MARK: - Q23-19: ShortcutProbe rejects certification when deadline expires on last leaf or final focus check

    func testQ23_19_ShortcutProbeRejectsCertificationAfterDeadlineOnLastLeafOrFocusCheck() {
        let validID = QuickLookShortcutIdentity.identifier(for: UUID())

        // Case 1: Clock flips during the last leaf inspection
        var exceeded1 = false
        let report1 = QuickLookShortcutProbeScanner.scan(
            rootID: 1,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { exceeded1 },
            isFocusUnchanged: { true },
            inspectNode: { _ in
                exceeded1 = true
                return .init(role: "AXButton", identifier: validID, hasPressAction: true, pid: 200, children: [])
            },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )
        XCTAssertTrue(report1.truncatedByDeadline)
        XCTAssertEqual(report1.status, "inconclusive-scan")
        XCTAssertEqual(report1.exitCode, 5)

        // Case 2: Clock flips during final focus check after the loop finishes
        var focusChecks = 0
        var exceeded2 = false
        let report2 = QuickLookShortcutProbeScanner.scan(
            rootID: 1,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { exceeded2 },
            isFocusUnchanged: {
                focusChecks += 1
                if focusChecks >= 2 { exceeded2 = true }
                return true
            },
            inspectNode: { _ in
                .init(role: "AXButton", identifier: validID, hasPressAction: true, pid: 200, children: [])
            },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )
        XCTAssertTrue(report2.truncatedByDeadline)
        XCTAssertEqual(report2.status, "inconclusive-scan")
        XCTAssertEqual(report2.exitCode, 5)
    }

    // MARK: - Q23-20: Missed full-screen exit notification on Window A does not break size saving in Window B

    func testQ23_20_MissedFullScreenExitOnWindowADoesNotDisableSizeSavingInWindowB() {
        let defaults = makeIsolatedDefaults()
        let vc = makeIsolatedPreviewController(defaults: defaults)
        vc.enableResizeTrackingForTesting()

        let winA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 640), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        winA.contentView = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 820, height: 640)

        // Window A begins exiting full screen, then controller detaches BEFORE didExitFullScreen arrives.
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: winA)
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: winA)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: winA)
        XCTAssertNil(vc.appearancePreferences.quickLookSize, "Window A's full-screen transition must NOT persist a size")

        vc.viewWillDisappear()
        winA.contentView = nil

        // Reuse controller in ordinary Window B.
        let winB = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 710), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        winB.contentView = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 920, height: 710)
        vc.enableResizeTrackingForTesting()

        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: winB)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: winB)

        let saved = vc.appearancePreferences.quickLookSize
        XCTAssertEqual(saved?.width ?? 0, 920, accuracy: 1.0, "Window B must save its matched live resize")
        XCTAssertEqual(saved?.height ?? 0, 710, accuracy: 1.0)
        winB.contentView = nil
    }

    // MARK: - Q23-21: Size-preflight timeout uses dedicated incident & guidance, not unconfirmed app launch

    func testQ23_21_SizePreflightTimeoutUsesDedicatedGuidanceWhilePostDispatchTimeoutKeepsUnconfirmed() throws {
        let vc = makeIsolatedPreviewController()
        vc.setPreviewModeForTesting(.compact)
        let fileURL = isolation.rootDirectory.appendingPathComponent("q23-21.md")
        try "# Preflight\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let size3MB: UInt64 = 3 * 1024 * 1024
        vc.prepareFileReaderForTesting = { _, _, _ in
            let rev = PreviewFileRevision.syntheticForTesting(size: size3MB, modifiedSec: 1, inode: 21)
            return PreviewFileReader.Snapshot(
                content: "# Head\n",
                isTruncated: true,
                revision: rev,
                sampledByteCount: 7,
                changedDuringRead: false,
                observedPostReadSize: size3MB + 1024
            )
        }
        let prepExp = expectation(description: "prepare unstable")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        var openerCalls = 0
        vc.readingDocumentOutcomeOpener = { _, reply in
            openerCalls += 1
            reply(.unconfirmedTimeout)
        }

        // Case 1: Preflight size lookup times out -> zero opener calls, `preflight-size` stage, NO launch-confirmation wording!
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        vc.fileReadTimeoutIntervalForTesting = 0.08
        vc.readingLimitRecheckForTesting = { _ in
            _ = gate.wait(timeout: .now() + 5.0)
            return size3MB
        }
        let limitNotice = try XCTUnwrap(vc.currentLimitNoticesForTesting().first)
        limitNotice.performPrimaryRecoveryForTesting()

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "preflight-size" }
        })
        XCTAssertEqual(openerCalls, 0, "Timed-out size preflight must NOT call host opener")
        let preflightNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.incidentForTesting.stage == "preflight-size" })
        let preflightTexts = preflightNotice.allTextFieldStringsForTesting.joined(separator: " ")
        XCTAssertFalse(preflightTexts.contains("did not confirm opening this document in time"))
        XCTAssertTrue(preflightTexts.contains("check the file size in time"))
        gate.signal()

        // Case 2: Preflight succeeds, post-dispatch opener times out -> STILL uses unconfirmed launch wording!
        vc.fileReadTimeoutIntervalForTesting = 2.0
        vc.readingLimitRecheckForTesting = { _ in size3MB }
        preflightNotice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            openerCalls == 1 && vc.currentAllNoticesForTesting().contains {
                $0.allTextFieldStringsForTesting.joined(separator: " ")
                    .contains("did not confirm opening this document in time")
            }
        })
    }

    // MARK: - Q23-22: All 6 Quick Look catalogs include the recovery and preflight strings

    func testQ23_22_AllSixQuickLookCatalogsIncludeRecoveryAndPreflightStrings() {
        let requiredKeys = [
            "Open Containing Folder",
            "Copy Document Path",
            "Preview update paused while text is selected. Reload when ready to apply the latest changes.",
            "Could not check the file size in time before opening FluxMarkdown. Try again, or reveal the file in Finder.",
            "Could not check the file size before opening FluxMarkdown. Try again, or reveal the file in Finder.",
        ]
        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            for key in requiredKeys {
                let localized = ErrorFeedback.text(key)
                XCTAssertFalse(localized.isEmpty, "Missing Quick Look localization in \(lang) for \(key)")
                if lang != "en" {
                    XCTAssertNotEqual(localized, key, "Expected non-English translation in \(lang) for \(key)")
                }
            }
        }
    }

    // MARK: - Q23-23: Dynamically added fallback action updates title and direction after locale switch

    func testQ23_23_FallbackActionLocalizesAndUpdatesDirectionAfterLocaleSwitch() throws {
        IncidentNotice.copyReportWriter = { _ in false }

        // 1. Quick Look variant ("Review Feedback…")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        IncidentNotice.saveReportDestinationProvider = nil
        let qlHost = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 320))
        IncidentNotice.fallback(in: qlHost, draft: IncidentDraft(ErrorIncident(kind: .renderer, source: .quicklook)))
        let qlNotice = try XCTUnwrap(qlHost.subviews.compactMap { $0 as? IncidentNotice }.last)
        qlNotice.performPrimaryRecoveryForTesting() // fails Copy Report -> creates Review Feedback… button

        func allButtons(in view: NSView) -> [NSButton] {
            var res: [NSButton] = []
            if let b = view as? NSButton { res.append(b) }
            for sub in view.subviews { res.append(contentsOf: allButtons(in: sub)) }
            return res
        }

        LocalizationManager.apply(languageCode: "ar")
        qlNotice.refreshLocalization(applyLayoutDirection: true)
        let arReviewTitle = ErrorFeedback.text("Review Feedback…")
        let qlActionAr = try XCTUnwrap(allButtons(in: qlNotice).first { $0.title == arReviewTitle })
        XCTAssertEqual(qlActionAr.userInterfaceLayoutDirection, .rightToLeft)

        LocalizationManager.apply(languageCode: "en")
        qlNotice.refreshLocalization(applyLayoutDirection: true)
        XCTAssertEqual(qlActionAr.title, "Review Feedback…")
        XCTAssertEqual(qlActionAr.userInterfaceLayoutDirection, .leftToRight)

        // 2. Host save-capable variant ("Save Report…")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        let hostHost = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 320))
        IncidentNotice.fallback(in: hostHost, draft: IncidentDraft(ErrorIncident(kind: .renderer, source: .app)))
        let hostNotice = try XCTUnwrap(hostHost.subviews.compactMap { $0 as? IncidentNotice }.last)
        hostNotice.performPrimaryRecoveryForTesting() // fails Copy Report -> creates Save Report… button

        LocalizationManager.apply(languageCode: "ar")
        hostNotice.refreshLocalization(applyLayoutDirection: true)
        let arSaveTitle = ErrorFeedback.text("Save Report…")
        let hostActionAr = try XCTUnwrap(allButtons(in: hostNotice).first { $0.title == arSaveTitle })
        XCTAssertEqual(hostActionAr.userInterfaceLayoutDirection, .rightToLeft)

        LocalizationManager.apply(languageCode: "en")
        hostNotice.refreshLocalization(applyLayoutDirection: true)
        XCTAssertEqual(hostActionAr.title, "Save Report…")
        XCTAssertEqual(hostActionAr.userInterfaceLayoutDirection, .leftToRight)
    }

    // MARK: - Q23-24: Feedback preserves reveal-finder, selection-deferred, and preflight-size stages

    func testQ23_24_ErrorIncidentPreservesRevealFinderSelectionDeferredAndPreflightSizeStages() throws {
        for stage in ["reveal-finder", "selection-deferred", "preflight-size"] {
            let inc = ErrorIncident(kind: .fileRead, source: .quicklook, stage: stage)
            XCTAssertEqual(inc.stage, stage)
            XCTAssertTrue(inc.isValid)
            let data = try inc.encoded()
            let decoded = try XCTUnwrap(ErrorIncident.decode(data))
            XCTAssertEqual(decoded.stage, stage)
            XCTAssertTrue(decoded.report.contains("Stage: \(stage)"))
        }

        let unknown = ErrorIncident(kind: .fileRead, source: .quicklook, stage: "unknown-r23-stage")
        XCTAssertNil(unknown.stage, "Unknown stages must remain excluded")
        XCTAssertFalse(unknown.report.contains("unknown-r23-stage"))
    }
}
