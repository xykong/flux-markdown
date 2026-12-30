import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class QS39AttachmentURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> Result<(Int, Data), Error>)?

    static func setHandler(_ handler: ((URLRequest) -> Result<(Int, Data), Error>)?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> Result<(Int, Data), Error>)? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let result = handler?(request) ?? .success((404, Data()))
        switch result {
        case .success(let (code, data)):
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: code,
                httpVersion: nil,
                headerFields: [:]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 39 Wave R39-2 (Quick Look Extension, XPC Broker,
/// ShortcutProbe & Shared Core: F-01..F-11).
final class Round39SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r39-shared")
        QS39AttachmentURLProtocol.setHandler(nil)
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.isRestoredAttachmentStillValid = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        QS39AttachmentURLProtocol.setHandler(nil)
        for win in openedWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.isRestoredAttachmentStillValid = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeMockClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [QS39AttachmentURLProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func makeIsolatedController(sharedStore: SharedPreferenceStore? = nil) -> (PreviewViewController, AppearancePreference, SharedPreferenceStore) {
        let suite = "com.xykong.Markdown.test.r39.\(UUID().uuidString)"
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

    // MARK: - F-01 (P1): Replacing a > 32 MiB regular file still catches concurrent mtime-preserved in-place edits

    func testF01_ReplaceOver32MiBRegularFileDetectsConcurrentInPlaceEditWithPreservedMtime() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f01", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Test BOTH exactly 32 MiB AND 32 MiB + 1 byte!
        for size in [32 * 1024 * 1024, 32 * 1024 * 1024 + 1] {
            let target = dir.appendingPathComponent("large-\(size).pdf")
            var original = Data(repeating: 0x41, count: size)
            original[0] = 0x25 // '%'
            try original.write(to: target)

            var origStat = stat()
            XCTAssertEqual(Darwin.lstat(target.path, &origStat), 0)
            let approvedRev = BoundedFileReader.FileRevisionSnapshot(origStat)

            var hookFired = false
            PrivateFileWriter.beforeReplaceExchangeHookForTesting = { url in
                guard url == target, !hookFired else { return }
                hookFired = true
                // Mutate byte 0 in place while keeping identical size AND restoring exact nanosecond mtime!
                let fd = Darwin.open(target.path, O_RDWR | O_NOFOLLOW)
                if fd >= 0 {
                    var byte: UInt8 = 0x5A // 'Z'
                    _ = Darwin.pwrite(fd, &byte, 1, 0)
                    var times = [origStat.st_atimespec, origStat.st_mtimespec]
                    _ = Darwin.futimens(fd, &times)
                    Darwin.close(fd)
                }
            }

            XCTAssertThrowsError(
                try PrivateFileWriter.writeAtomicWithExpectation(
                    Data("NEW_PDF_BYTES".utf8),
                    to: target,
                    expectation: .replaceExisting(approvedRev)
                )
            ) { err in
                XCTAssertEqual(err as? DestinationPublicationError, .destinationChanged,
                               "F-01 (\(size)B): in-place mtime-preserved edit must be detected and rejected")
            }
            XCTAssertTrue(hookFired)

            // Independent edit byte 0x5A MUST survive intact at target!
            let fdCheck = Darwin.open(target.path, O_RDONLY)
            XCTAssertGreaterThanOrEqual(fdCheck, 0)
            var firstByte: UInt8 = 0
            XCTAssertEqual(Darwin.pread(fdCheck, &firstByte, 1, 0), 1)
            Darwin.close(fdCheck)
            XCTAssertEqual(firstByte, 0x5A, "F-01 (\(size)B): concurrent independent edit must remain intact")
            try? FileManager.default.removeItem(at: target)
        }
    }

    // MARK: - F-02 (P1): Durable pending association protects live deletion credential from expiry pruning

    func testF02_PendingAssociationProtectsDeletionCredentialAcrossDisconnectAndExpiryPruning() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f02-uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = dir
        IncidentDraft.attachmentDirectoryOverride = isolation.rootDirectory.appendingPathComponent("f02-tmp", isDirectory: true)

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "load-renderer")
        let draft = IncidentDraft(inc)
        draft.materialContext = FeedbackMaterialContext(
            document: "# Sample\n",
            sample: "# Sample\n",
            originalURL: nil,
            provenance: "test",
            displayName: "sample.md"
        )
        let zipURL = try draft.prepareDocumentAttachment(in: IncidentDraft.attachmentDirectory)
        let staged = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: draft.attachmentZipSHA256)
        let receiptID = String(repeating: "a", count: 64)
        let receipt = FeedbackAttachmentReceipt(
            id: receiptID,
            url: URL(string: "https://t.xykong.cc/feedback/files/\(receiptID).zip"),
            size: staged.zipSize ?? 128,
            sha256: staged.zipSHA256 ?? String(repeating: "b", count: 64),
            delete_token: String(repeating: "c", count: 64),
            expires_at: Int(Date().addingTimeInterval(7 * 86400).timeIntervalSince1970),
            visibility: "public",
            schema_version: 2
        )
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: staged.incident.id, expectedKey: staged.key) { job in
            job.uploadState = .uploaded
            job.receipt = receipt
            job.sharePublic = true
            return true
        }

        // Server accepts POST /objects/<id>/issue, then connection drops before client receives response!
        var associateCalls = 0
        var revokeCalls = 0
        QS39AttachmentURLProtocol.setHandler { req in
            if req.httpMethod == "POST", req.url?.path.hasSuffix("/issue") == true {
                associateCalls += 1
                return .failure(URLError(.networkConnectionLost))
            }
            if req.httpMethod == "DELETE" {
                revokeCalls += 1
                return .success((204, Data()))
            }
            return .success((404, Data()))
        }

        let client = makeMockClient()
        await FeedbackAttachmentCoordinator.shared.associate(incident: staged.incident.id, issue: 42, client: client)
        XCTAssertEqual(associateCalls, 1)

        // Verify pending association intent was durably persisted before POST!
        let afterDrop = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(staged.incident.id))
        XCTAssertFalse(afterDrop.linked)
        XCTAssertEqual(afterDrop.associationPendingIssueNumber, 42)
        XCTAssertEqual(afterDrop.associationPendingReceiptID, receiptID)

        // Advance clock to Day 9 (past original 7-day expiry + 1h buffer) and run offline expiry prune!
        let day9 = Date().addingTimeInterval(9 * 86400)
        FeedbackAttachmentJob.pruneExpired(now: day9)

        // Deletion credential MUST still exist and be revocable!
        let surviving = try FeedbackAttachmentJob.loadMetadataIfPresent(staged.incident.id)
        XCTAssertNotNil(surviving, "F-02: Expiry pruning must NOT discard pending-association deletion credential")
        XCTAssertEqual(surviving?.receipt?.delete_token, receipt.delete_token)

        let revokeResult = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: staged.incident.id,
            expectedKey: staged.key,
            client: client
        )
        XCTAssertEqual(revokeResult, .serverRevoked)
        XCTAssertEqual(revokeCalls, 1)
    }

    // MARK: - F-03 (P2): Timed-out PDF export cancels open Replace prompt and releases destination queue

    func testF03_PDFExportCancellationDismissesReplacePromptAndReleasesDestinationQueue() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f03", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("report.pdf")
        let staging1 = dir.appendingPathComponent(".staging-1.pdf")
        try Data("STAGED_EXPORT_1".utf8).write(to: staging1)

        let queue = DestinationPublicationQueue()
        let promptLock = NSLock()
        var promptOpened = false
        var dismissedCount = 0
        var capturedReply: ((Bool) -> Void)?
        var promptCalls = 0
        queue.replaceExistingConfirmationAsyncProviderForTesting = { _, _, reply in
            promptLock.lock()
            promptCalls += 1
            let callNum = promptCalls
            promptLock.unlock()
            if callNum == 1 {
                promptLock.lock()
                capturedReply = reply
                promptOpened = true
                promptLock.unlock()
                return {
                    promptLock.lock()
                    dismissedCount += 1
                    promptLock.unlock()
                }
            }
            // Second export approves replacement immediately!
            reply(true)
            return nil
        }

        // Create dest BEFORE reserveTicket (with no confirmedExistingRevision) so ticket1
        // captures `.unconfirmedExisting` and opens the revision-bound Replace confirmation prompt!
        try Data("ORIGINAL_PDF".utf8).write(to: dest)
        let ticket1 = queue.reserveTicket(for: dest)
        XCTAssertTrue(waitUntil(timeout: 3.0) { queue.activePhysicalExpectationProbeCountForTesting == 0 })

        let arbiter1 = PDFPublicationArbiter()
        let runner1 = PDFPrintOperationRunner(
            stagingURL: staging1,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "test.f03.io", qos: .userInitiated),
            arbiter: arbiter1,
            destinationTicket: ticket1,
            publicationQueue: queue,
            beginCommit: nil,
            completion: { _ in }
        )
        runner1.printOperationDidRun(NSPrintOperation(), success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            promptLock.lock(); defer { promptLock.unlock() }
            return promptOpened
        }, "F-03: Replace confirmation prompt should open for changed destination")

        // Watchdog cancels runner1 while Replace prompt is still open!
        runner1.cancelAndCleanup(ticketOutcome: .failed)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !queue.hasPendingConfirmedWrites },
                      "F-03: Cancelling timed-out PDF runner must unblock Replace prompt and drain queue")
        promptLock.lock()
        let dismissed = dismissedCount
        let lateReply = capturedReply
        promptLock.unlock()
        XCTAssertEqual(dismissed, 1, "F-03: Open Replace prompt must be dismissed on cancellation")

        // Late user approval of abandoned prompt must NOT overwrite dest!
        lateReply?(true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(try Data(contentsOf: dest), Data("ORIGINAL_PDF".utf8))

        // Subsequent export to the SAME path MUST proceed without waiting for the abandoned prompt!
        let ticket2 = queue.reserveTicket(for: dest)
        var secondCommitted = false
        let exp2 = expectation(description: "second export completes")
        queue.enqueueConfirmedWriteWithExpectation(ticket: ticket2, to: dest) { _, exp, selfRev, done in
            let res = queue.resolveEffectiveExpectationOffMain(
                targetURL: dest,
                expectation: exp,
                selfPublishedRevision: selfRev
            )
            if case .success(let effective) = res,
               let rev = try? PrivateFileWriter.writeAtomicWithExpectation(Data("EXPORT_2".utf8), to: dest, expectation: effective, selfPublishedRevision: selfRev) {
                secondCommitted = true
                done(.succeeded, rev)
            } else {
                done(.failed, nil)
            }
            exp2.fulfill()
        }
        wait(for: [exp2], timeout: 3.0)
        XCTAssertTrue(secondCommitted, "F-03: Next same-path export must proceed after first prompt cancelled")
        XCTAssertEqual(try Data(contentsOf: dest), Data("EXPORT_2".utf8))
    }

    // MARK: - F-04 (P2): Bounded physical expectation probes & single deadline from reservation

    func testF04_BoundedPhysicalExpectationProbesAndReservationDeadline() throws {
        let queue = DestinationPublicationQueue()
        let dest = isolation.rootDirectory.appendingPathComponent("f04.pdf")
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<10 { gate.signal() } }

        let countLock = NSLock()
        var startedCount = 0
        queue.maxPhysicalExpectationProbesForTesting = 2
        queue.expectationCaptureTimeoutForTesting = 0.15
        queue.destinationExpectationProviderForTesting = { _ in
            countLock.lock()
            startedCount += 1
            countLock.unlock()
            _ = gate.wait(timeout: .now() + 2.0)
            return .mustNotExist
        }

        // Reserve & immediately cancel 6 tickets exceeding the 2-slot cap!
        var tickets: [DestinationPublicationQueue.Ticket] = []
        for _ in 0..<6 {
            tickets.append(queue.reserveTicket(for: dest))
        }
        for t in tickets {
            queue.cancelTicket(t)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        countLock.lock()
        let started = startedCount
        countLock.unlock()
        XCTAssertLessThanOrEqual(started, 2, "F-04: Physical expectation probes must stay bounded by cap (got \(started))")

        // Release blocked workers and confirm healthy recovery!
        for _ in 0..<10 { gate.signal() }
        XCTAssertTrue(waitUntil(timeout: 3.0) { queue.activePhysicalExpectationProbeCountForTesting == 0 })

        // Verify reservation-started deadline covers stalled probe during slow export prep!
        let prepGate = DispatchSemaphore(value: 0)
        defer { prepGate.signal() }
        queue.expectationCaptureTimeoutForTesting = 0.12
        queue.destinationExpectationProviderForTesting = { _ in
            _ = prepGate.wait(timeout: .now() + 2.0)
            return .mustNotExist
        }
        let slowTicket = queue.reserveTicket(for: dest)
        // Simulate export preparation taking 0.16s (already exceeding 0.12s reservation deadline).
        Thread.sleep(forTimeInterval: 0.16)
        let t0 = CFAbsoluteTimeGetCurrent()
        let exp = expectation(description: "already-expired reservation settles fast")
        var observed: DestinationExpectation?
        queue.enqueueConfirmedWriteWithExpectation(ticket: slowTicket, to: dest) { _, e, _, done in
            observed = e
            done(.failed, nil)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        XCTAssertEqual(observed, .captureTimedOut)
        XCTAssertLessThan(elapsed, 0.10, "F-04: Expired reservation deadline must settle immediately without a fresh full timeout")
    }

    // MARK: - F-05 (P2): Older background preference read never overwrites newer synchronous snapshot

    func testF05_BackgroundPreferenceRefreshDoesNotOverwriteNewerSynchronousSnapshot() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("f05-prefs.plist")
        let writePlist: ([String: Any], TimeInterval) throws -> Void = { dict, dt in
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
            try data.write(to: plistURL, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(dt)], ofItemAtPath: plistURL.path)
        }

        try writePlist(["uiLanguage": "en"], 0)
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        XCTAssertEqual(store.string(forKey: "uiLanguage"), "en")

        // Process 2 writes B ("fr"), and we pause background refresh of B right before commit!
        try writePlist(["uiLanguage": "fr"], 2)
        let enteredHook = DispatchSemaphore(value: 0)
        let releaseHook = DispatchSemaphore(value: 0)
        defer { releaseHook.signal() }
        var heldOnce = false
        let hookLock = NSLock()
        store.afterFinalFingerprintBeforeCommitForTesting = {
            hookLock.lock()
            let shouldHold = !heldOnce
            heldOnce = true
            hookLock.unlock()
            if shouldHold {
                enteredHook.signal()
                _ = releaseHook.wait(timeout: .now() + 5.0)
            }
        }

        var deliveredLang: String?
        store.refreshAsyncWithRevision(timeout: 3.0) { _, snap, _, _ in
            deliveredLang = snap["uiLanguage"] as? String
        }
        XCTAssertEqual(enteredHook.wait(timeout: .now() + 3.0), .success)

        // While B is paused before commit, process 2 writes C ("de") and synchronous snapshot() loads C!
        try writePlist(["uiLanguage": "de"], 4)
        XCTAssertEqual(store.snapshot()["uiLanguage"] as? String, "de")

        // Resume paused B refresh -> MUST discard B and end on C ("de")!
        releaseHook.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { deliveredLang != nil })
        XCTAssertEqual(deliveredLang, "de", "F-05: Stale background B must NOT regress newer synchronous C")
        XCTAssertEqual(store.cachedSnapshot()["uiLanguage"] as? String, "de")
    }

    // MARK: - F-06 (P2): Queued refresh callback never reverses newer local uiLanguage choice

    func testF06_QueuedRefreshCallbackDoesNotReverseNewerLocalLanguageSelection() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("f06-prefs.plist")
        let initialData = try PropertyListSerialization.data(fromPropertyList: ["uiLanguage": "en"], format: .binary, options: 0)
        try initialData.write(to: plistURL, options: .atomic)

        let suite = "com.xykong.Markdown.test.r39.f06.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let prefs = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)

        var observedLanguages: [String] = []
        prefs.applyLocalLanguage = { observedLanguages.append("local:\($0)") }
        prefs.applyObservedLanguage = { observedLanguages.append("obs:\($0)") }

        // T-F18: Pause deterministically AFTER SharedPreferenceStore has committed the old "en"
        // snapshot and captured its revision for waiter delivery, BEFORE delivering onto main!
        let committedOldSnapshot = DispatchSemaphore(value: 0)
        let releaseDelivery = DispatchSemaphore(value: 0)
        defer { releaseDelivery.signal() }
        var heldOnce = false
        var committedOldRev: UInt64?
        let lock = NSLock()
        store.beforeDeliverAsyncRefreshWaitersForTesting = { rev in
            lock.lock()
            let hold = !heldOnce
            if hold {
                heldOnce = true
                committedOldRev = rev
            }
            lock.unlock()
            if hold {
                committedOldSnapshot.signal()
                _ = releaseDelivery.wait(timeout: .now() + 5.0)
            }
        }

        var evaluatedEvents: [(refreshedRev: UInt64, latestRev: UInt64, superseded: Bool)] = []
        prefs.onAsyncRefreshRevisionEvaluatedForTesting = { refreshedRev, latestRev, superseded in
            evaluatedEvents.append((refreshedRev, latestRev, superseded))
        }

        // Bump mtime with same "en" so refresh reads disk and commits cleanly.
        try initialData.write(to: plistURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: plistURL.path)

        var refreshedCalls = 0
        _ = prefs.observePreferenceChangesNonBlockingWithRevision(timeout: 3.0) { _, _ in
            refreshedCalls += 1
        }
        XCTAssertEqual(committedOldSnapshot.wait(timeout: .now() + 3.0), .success,
                       "T-F18: Background refresh must commit the old English snapshot before local mutation")
        let oldRev = try XCTUnwrap(committedOldRev)

        // Commit local German selection while the old committed English snapshot is held right
        // before delivery, guaranteeing refreshedRev < latest.revision on the main-thread callback!
        prefs.uiLanguage = "de"
        let newRevAfterLocalWrite = store.cachedSnapshotWithRevision().revision
        XCTAssertLessThan(oldRev, newRevAfterLocalWrite,
                          "T-F18: Local German write must strictly advance store revision past old committed revision")

        // Release waiter delivery and deterministically wait until AppearancePreference evaluates
        // the superseded revision comparison on main!
        releaseDelivery.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            evaluatedEvents.contains(where: { $0.refreshedRev == oldRev })
        }, "T-F18: Queued stale English refresh callback must execute its main-thread revision comparison")

        let staleEval = try XCTUnwrap(evaluatedEvents.first(where: { $0.refreshedRev == oldRev }))
        XCTAssertLessThan(staleEval.refreshedRev, staleEval.latestRev)
        XCTAssertGreaterThanOrEqual(staleEval.latestRev, newRevAfterLocalWrite)
        XCTAssertTrue(staleEval.superseded, "T-F18: Stale queued English callback must be detected as superseded")
        XCTAssertEqual(refreshedCalls, 0, "T-F18: Superseded stale English refresh must not fire public refresh callback")
        XCTAssertEqual(prefs.uiLanguage, "de")
        XCTAssertFalse(observedLanguages.contains("obs:en"), "F-06: Queued stale English callback must NOT roll back German: \(observedLanguages)")
        XCTAssertEqual(observedLanguages.last, "local:de")
    }

    // MARK: - F-07 (P2): Turning off diagnostics after staged restore or cross-locale handoff removes auto-inserted app version

    func testF07_DiagnosticsOptOutStripsAutoInsertedVersionAcrossStagedRestoreAndLocaleSwitch() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = dir
        IncidentDraft.attachmentDirectoryOverride = isolation.rootDirectory.appendingPathComponent("f07-tmp", isDirectory: true)

        // 1. Staged job round-trip preserves auto-generated notes marker!
        let inc = ErrorIncident(
            kind: .renderer,
            source: .app,
            environment: ["appVersion": "1.66.973"],
            stage: "load-renderer"
        )
        let draft = IncidentDraft(inc)
        draft.includeDiagnostics = true
        draft.prepareDefaultContent()
        XCTAssertTrue(draft.notes.contains("1.66.973"))
        XCTAssertTrue(draft.isUsingAutoGeneratedDefaultNotes)

        draft.materialContext = FeedbackMaterialContext(
            document: "# Test\n",
            sample: "# Test\n",
            originalURL: nil,
            provenance: "test",
            displayName: "test.md"
        )
        let zipURL = try draft.prepareDocumentAttachment(in: IncidentDraft.attachmentDirectory)
        let staged = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: draft.attachmentZipSHA256)

        // Restore staged job -> toggle diagnostics OFF -> version line MUST disappear!
        let restored = try FeedbackAttachmentJob.load(staged.incident.id).draft()
        XCTAssertTrue(restored.isUsingAutoGeneratedDefaultNotes)
        restored.includeDiagnostics = false
        XCTAssertFalse(restored.notes.contains("1.66.973"), "F-07: Opting out after staged restore must remove auto-inserted app version")
        XCTAssertFalse(restored.finalReportText.contains("1.66.973"))

        // 2. Cross-locale Quick Look handoff (English summary received by German host)!
        let enNotes = draft.notes
        LocalizationManager.bootstrapInProcess(initialPreference: "de")
        let hostDraft = IncidentDraft(inc)
        hostDraft.includeDiagnostics = true
        hostDraft.adoptTransferredNotes(enNotes, isAutoGeneratedDefault: true)
        XCTAssertTrue(hostDraft.isUsingAutoGeneratedDefaultNotes, "F-07: Cross-locale English->German handoff must retain auto-generated marker")
        hostDraft.includeDiagnostics = false
        XCTAssertFalse(hostDraft.notes.contains("1.66.973"), "F-07: Opting out on German host must strip version from English handoff summary")

        // Positive control: genuinely user-authored version text survives opt-out!
        let customDraft = IncidentDraft(inc)
        customDraft.includeDiagnostics = true
        customDraft.adoptTransferredNotes("My custom report about 1.66.973", isAutoGeneratedDefault: true)
        XCTAssertFalse(customDraft.isUsingAutoGeneratedDefaultNotes)
        customDraft.includeDiagnostics = false
        XCTAssertTrue(customDraft.notes.contains("1.66.973"))
    }

    // MARK: - F-08 (P2): Delayed GitHub prefill omits attachment revoked during async supplement collection

    func testF08_DelayedGitHubPrefillOmitsAttachmentDeletedDuringSupplementCollection() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f08-uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = dir
        IncidentDraft.attachmentDirectoryOverride = isolation.rootDirectory.appendingPathComponent("f08-tmp", isDirectory: true)
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false

        let inc = ErrorIncident(kind: .quickLook, source: .quicklook, stage: "load-renderer")
        let draft = IncidentDraft(inc)
        draft.includeDiagnostics = true
        draft.materialContext = FeedbackMaterialContext(
            document: "# Doc\n",
            sample: "# Doc\n",
            originalURL: nil,
            provenance: "test",
            displayName: "doc.md"
        )
        let zipURL = try draft.prepareDocumentAttachment(in: IncidentDraft.attachmentDirectory)
        let staged = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: draft.attachmentZipSHA256)
        let receiptID = String(repeating: "d", count: 64)
        let pubURL = URL(string: "https://t.xykong.cc/feedback/files/\(receiptID).zip")!
        let receipt = FeedbackAttachmentReceipt(
            id: receiptID,
            url: pubURL,
            size: staged.zipSize ?? 128,
            sha256: staged.zipSHA256 ?? String(repeating: "e", count: 64),
            delete_token: String(repeating: "f", count: 64),
            expires_at: Int(Date().addingTimeInterval(7 * 86400).timeIntervalSince1970),
            visibility: "public",
            schema_version: 2
        )
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: staged.incident.id, expectedKey: staged.key) { job in
            job.uploadState = .uploaded
            job.receipt = receipt
            job.sharePublic = true
            return true
        }

        draft.includeDocument = true
        draft.shareAttachment = true
        draft.preparedAttachmentJobKey = staged.key
        draft.uploadedAttachment = pubURL
        draft.uploadedAttachmentRevocationGeneration = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: inc.id)

        // Hold Quick Look supplement provider while user revokes the uploaded attachment!
        var releaseSupplement: ((ErrorIncident) -> Void)?
        ErrorFeedback.supplementProvider = { incoming, done in
            releaseSupplement = done
        }

        var openedURL: URL?
        ErrorFeedback.report(
            draft,
            review: false,
            openURL: { url in openedURL = url; return true },
            collectSupplement: true,
            bringForward: false
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { releaseSupplement != nil })

        // Revoke attachment cleanly while supplement is still in flight!
        QS39AttachmentURLProtocol.setHandler { _ in .success((204, Data())) }
        let revokeOutcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: inc.id,
            expectedKey: staged.key,
            client: makeMockClient()
        )
        XCTAssertEqual(revokeOutcome, .serverRevoked)

        // Now complete supplement -> opened GitHub URL MUST NOT contain the revoked attachment link!
        var enriched = inc
        enriched.quickLookCheck = IncidentQuickLookCheck(date: Date(), fields: ["registeredCopies": "1"])
        releaseSupplement?(enriched)
        XCTAssertTrue(waitUntil(timeout: 3.0) { openedURL != nil })
        let decodedURL = openedURL?.absoluteString.removingPercentEncoding ?? ""
        XCTAssertFalse(decodedURL.contains(receiptID), "F-08: Delayed GitHub prefill must omit revoked attachment URL: \(decodedURL)")
    }

    // MARK: - F-09 (P2): Concurrent same-page issue scans reconcile distinct matches symmetrically and mark ambiguous

    func testF09_ConcurrentSamePageIssueScansReconcileDistinctMatchesAndMarkAmbiguous() throws {
        let incID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let issue41 = FeedbackIssue(number: 41, title: "Match 41", body: "m1", author: "u", createdAt: baseDate)
        let issue42 = FeedbackIssue(number: 42, title: "Match 42", body: "m2", author: "u", createdAt: baseDate)

        let makeProgress: (FeedbackIssue) -> FeedbackDiscoveryProgress = { match in
            FeedbackDiscoveryProgress(
                sinceISO: "2026-12-01T00:00:00Z",
                nextPage: 2,
                matchedIssues: [match],
                ambiguous: false,
                overLimit: false,
                firstIssueNumber: 50,
                firstIssueUpdatedAt: "2026-12-20T00:00:00Z",
                lastPageLastIssueNumber: 10,
                lastPageLastIssueUpdatedAt: "2026-12-10T00:00:00Z",
                scanGeneration: 1,
                perPage: 100
            )
        }

        var baseline = FeedbackFollowUpState()
        baseline.register(incident: incID, date: baseDate)

        var stateA = baseline
        stateA.updateDiscoveryProgress(incident: incID, progress: makeProgress(issue41))
        var stateB = baseline
        stateB.updateDiscoveryProgress(incident: incID, progress: makeProgress(issue42))

        // Test BOTH merge orders (A on disk + B local, AND B on disk + A local) -> must be identical & ambiguous!
        var mergedAB = stateA
        try mergedAB.mergeAtomicDelta(from: stateB, loadedFromDisk: [incID], untracked: [])
        var mergedBA = stateB
        try mergedBA.mergeAtomicDelta(from: stateA, loadedFromDisk: [incID], untracked: [])

        let progAB = try XCTUnwrap(mergedAB.reports.first(where: { $0.incident == incID })?.discoveryProgress)
        let progBA = try XCTUnwrap(mergedBA.reports.first(where: { $0.incident == incID })?.discoveryProgress)

        XCTAssertTrue(progAB.ambiguous, "F-09 (A+B): Distinct same-page matches must set ambiguous=true")
        XCTAssertTrue(progBA.ambiguous, "F-09 (B+A): Distinct same-page matches must set ambiguous=true")
        XCTAssertEqual(progAB.matchedIssues.map(\.number), [41, 42])
        XCTAssertEqual(progBA.matchedIssues.map(\.number), [41, 42])
    }

    // MARK: - F-10 (P3): Protocol-relative remote image URLs do not classify as local image candidates

    func testF10_ProtocolRelativeRemoteImageNotClassifiedAsLocalCandidate() {
        let remoteOnly = "# Chart\n\n![plot](//cdn.example.org/plot.png)\n"
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: remoteOnly),
            .none,
            "F-10: Protocol-relative //cdn.example.org image must not classify as .confirmedLocal"
        )
        let mixed = "# Chart\n\n![plot](//cdn.example.org/plot.png)\n![local](./local.png)\n"
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: mixed),
            .confirmedLocal,
            "F-10: Document with an actual relative local image must still classify as .confirmedLocal"
        )
    }

    // MARK: - F-11 (P3): Dismissing reload error preserves exhausted failedContentRevision without extra reads

    func testF11_DismissingReloadNoticePreservesExhaustedFailedRevisionBudget() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc = dir.appendingPathComponent("invalid.md")
        try "# Valid A\n".write(to: doc, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        _ = vc.view
        defer { vc.viewWillDisappear() }

        let prepExp = expectation(description: "prepare initial valid A")
        vc.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.markCommittedVisibleRenderForTesting()
        vc.setWebViewLoadedForTesting(true)

        let lock = NSLock()
        var productionContentReads = 0
        vc.onProductionContentReadAttemptForTesting = {
            lock.lock()
            productionContentReads += 1
            lock.unlock()
        }
        func readCount() -> Int {
            lock.lock(); defer { lock.unlock() }
            return productionContentReads
        }

        // Replace with invalid UTF-8 bytes B (UTF-8 BOM + invalid continuation byte)!
        let invalidBytes = Data([0xEF, 0xBB, 0xBF, 0xFF, 0xFE, 0x80, 0x81])
        try invalidBytes.write(to: doc, options: .atomic)

        // Poll 1 reads B and fails -> grants 1 automatic retry.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            readCount() == 1 && vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload })
        })

        // Poll 2 executes the single automatic recovery retry on B and fails.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { readCount() == 2 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        // Poll 3 stays metadata-only (readCount still 2 because failedContentRevision == B).
        vc.triggerFollowPollTickForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(readCount(), 2)

        // Dismiss the reload failure notice!
        let reloadNotice = try XCTUnwrap(vc.view.subviews.compactMap({ $0 as? IncidentNotice }).first { $0.failureKind == .reload })
        reloadNotice.triggerCloseForTesting()
        XCTAssertFalse(vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload }))

        // Subsequent polls on unchanged invalid B MUST stay metadata-only (ZERO extra reads)!
        for _ in 0..<4 {
            vc.triggerFollowPollTickForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        XCTAssertEqual(readCount(), 2, "F-11: Dismissing reload error must not reopen read budget for unchanged invalid B")

        // New valid revision C immediately reloads!
        try "# Valid C\n\nBody text.\n".write(to: doc, atomically: true, encoding: .utf8)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { readCount() == 3 })
    }
}
