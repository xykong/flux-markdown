import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R16FollowUpMockProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class Round16SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r16-shared")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        LinkNavigation.localFileExistsForTesting = nil
        LinkNavigation.localProbeTimeoutForTesting = nil
        R16FollowUpMockProtocol.handler = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        LinkNavigation.localFileExistsForTesting = nil
        LinkNavigation.localProbeTimeoutForTesting = nil
        R16FollowUpMockProtocol.handler = nil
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
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.markdownquicklook.r16.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedController(storeURL: URL? = nil) -> PreviewViewController {
        let url = storeURL ?? isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: url, alwaysReload: false),
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        _ = vc.view
        return vc
    }

    // MARK: - Q16-01

    func testQ16_01_UnchangedDecodingFailureStopsRepeatedContentReadsUntilRevisionChangesOrManualReload() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-01.md")
        try "# Revision A\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        let loadExp = expectation(description: "initial prepare A")
        vc.preparePreviewOfFile(at: fileURL) { _ in loadExp.fulfill() }
        wait(for: [loadExp], timeout: 5.0)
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

        // Write revision B: UTF-8 BOM followed by invalid UTF-8 bytes so decoding fails promptly.
        let invalidUTF8WithBOM = Data([0xEF, 0xBB, 0xBF, 0xFF, 0xFE, 0x80, 0x81])
        try invalidUTF8WithBOM.write(to: fileURL, options: .atomic)

        // Poll 1 reads B and fails -> grants 1 automatic retry.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { readCount() == 1 && vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload }) })

        // Poll 2 executes the single automatic recovery retry on B and fails.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { readCount() == 2 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        // Four more ordinary poll ticks on unchanged revision B must perform ZERO additional content reads.
        for _ in 0..<4 {
            vc.triggerFollowPollTickForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        XCTAssertEqual(readCount(), 2, "Unchanged failed revision B must not trigger repeated content reads")
        XCTAssertTrue(vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload }))

        // Manual Reload must still be able to read B explicitly.
        let manualExp = expectation(description: "manual reload on B")
        vc.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .failed)
            manualExp.fulfill()
        }
        wait(for: [manualExp], timeout: 5.0)
        XCTAssertEqual(readCount(), 3, "Manual Reload must bypass failed-revision metadata skip")

        // Writing readable revision C must proceed on an ordinary poll and clear the reload notice.
        try "# Revision C Readable\n\nBody text.\n".write(to: fileURL, atomically: true, encoding: .utf8)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil {
            readCount() >= 4 &&
            !vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload })
        })
    }

    // MARK: - Q16-02

    func testQ16_02_HeadPollDoesNotClearUnresolvedFollowTailErrorUntilTailRecovered() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-02-large.md")
        // Build a large (>2 MiB) file with UTF-8 BOM + valid ASCII head and a NUL byte in the tail.
        var data = Data([0xEF, 0xBB, 0xBF])
        let headBytes = Data(repeating: 0x61, count: 3 * 1024 * 1024)
        data.append(headBytes)
        data.append(0x00)
        try data.write(to: fileURL, options: .atomic)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let loadExp = expectation(description: "prepare large head")
        vc.preparePreviewOfFile(at: fileURL) { _ in loadExp.fulfill() }
        wait(for: [loadExp], timeout: 5.0)
        vc.markCommittedVisibleRenderForTesting()
        vc.setWebViewLoadedForTesting(true)

        // Start Follow -> forced tail read fails on undecodable tail -> Follow stops and reload notice appears.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil {
            !vc.isFollowEnabledForTesting &&
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload })
        })

        // Drive multiple normal poll ticks while Follow is off.
        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        XCTAssertTrue(
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload }),
            "Automatic head polls must NOT clear an unresolved Follow tail failure notice"
        )
        XCTAssertFalse(vc.isWebViewHiddenForTesting, "Usable head preview must remain visible")

        // Now repair the tail and restart Follow -> valid tail read must succeed and clear the reload notice.
        var repairedData = Data([0xEF, 0xBB, 0xBF])
        repairedData.append(headBytes)
        repairedData.append(Data("\n## Repaired Valid Tail\n".utf8))
        try repairedData.write(to: fileURL, options: .atomic)
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil {
            vc.isFollowEnabledForTesting &&
            !vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload })
        })
    }

    // MARK: - Q16-03

    func testQ16_03_ExhaustedTailResamplingStopsFollowSettlesSearchAndSurfacesPersistentIncident() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-03.md")
        try "# Initial Good Render\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let rev = try PreviewFileReader.revision(at: fileURL)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        let loadExp = expectation(description: "initial prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in loadExp.fulfill() }
        wait(for: [loadExp], timeout: 5.0)
        vc.markCommittedVisibleRenderForTesting()
        vc.setWebViewLoadedForTesting(true)

        let countLock = NSLock()
        var tailReadCalls = 0
        var unexpectedHeadCalls = 0
        var secondTailReached = false
        let releaseSecondTail = DispatchSemaphore(value: 0)
        defer { releaseSecondTail.signal() }

        let readCount: () -> Int = {
            countLock.lock(); defer { countLock.unlock() }
            return tailReadCalls
        }
        let headCount: () -> Int = {
            countLock.lock(); defer { countLock.unlock() }
            return unexpectedHeadCalls
        }
        let hasReachedSecondTail: () -> Bool = {
            countLock.lock(); defer { countLock.unlock() }
            return secondTailReached
        }

        vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
            guard following else {
                countLock.lock(); unexpectedHeadCalls += 1; countLock.unlock()
                throw CocoaError(.fileReadUnknown)
            }
            countLock.lock()
            tailReadCalls += 1
            let attempt = tailReadCalls
            if attempt == 2 {
                secondTailReached = true
            }
            countLock.unlock()
            if attempt == 2 {
                _ = releaseSecondTail.wait(timeout: .now() + 5)
            }
            return PreviewFileReader.Snapshot(
                content: "",
                isTruncated: false,
                revision: rev,
                changedDuringRead: true,
                tailTruncatedOrReplaced: true
            )
        }
        var searchOpenCalls = 0
        vc.searchDocumentOpener = { _, cb in
            searchOpenCalls += 1
            cb(true)
        }

        // Start Follow -> 1st tail read sees tailTruncatedOrReplaced, schedules 2nd tail read and holds inside it (Q17-16).
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { hasReachedSecondTail() })

        // Queue Find while the 2nd tail read is STILL active -> must wait on unstable tail without launching host!
        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(searchOpenCalls, 0)

        // Release 2nd tail read -> 3rd tail read exhausts resamples, stops Follow, settles queued Find with .search + .reload notices!
        releaseSecondTail.signal()
        XCTAssertTrue(waitUntil {
            readCount() >= 3 &&
            !vc.isFollowEnabledForTesting &&
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .search }) &&
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload })
        })
        XCTAssertEqual(readCount(), 3, "Initial tail read + 2 resamples must exhaust at 3 tail attempts")
        XCTAssertEqual(headCount(), 0, "Tail exhaustion path must not issue accidental head reads")
        XCTAssertEqual(searchOpenCalls, 0, "Unstable exhausted resample must not launch search on an unverified size")

        // Next ordinary poll tick during backoff must NOT immediately start another burst.
        vc.triggerFollowPollTickForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(readCount(), 3, "Backoff must prevent an immediate new resample burst")
        XCTAssertEqual(searchOpenCalls, 0)
    }

    // MARK: - Q16-04

    func testQ16_04_FallbackPollRunsWhileOpenDescriptorStallsAndLateStartupCannotRegressBaseline() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-04.md")
        try "# Version 1\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let rev1 = try XCTUnwrap(BoundedFileReader.revision(at: fileURL))

        let openEntered = expectation(description: "openDescriptor entered")
        let releaseOpen = DispatchSemaphore(value: 0)
        let fakeFD: Int32 = 9164
        let closedLock = NSLock()
        var closedFDs: [Int32] = []
        var initialCallbacks = 0
        var polledRevisions: [BoundedFileReader.FileRevisionSnapshot] = []

        let monitor = HostFileMonitor(
            startupTimeout: 0.1,
            revisionProvider: { url in
                BoundedFileReader.revision(at: url)
            },
            openDescriptor: { _ in
                openEntered.fulfill()
                _ = releaseOpen.wait(timeout: .now() + 5)
                return fakeFD
            },
            closeDescriptor: { fd in
                closedLock.lock()
                closedFDs.append(fd)
                closedLock.unlock()
            }
        )
        defer { monitor.stop() }

        monitor.start(
            url: fileURL,
            pollingInterval: 0.1,
            isStillActive: { true },
            onInitialRevision: { _ in initialCallbacks += 1 },
            onPollRevision: { rev in polledRevisions.append(rev) },
            onWriteEvent: {},
            onRenameOrDelete: {}
        )
        wait(for: [openEntered], timeout: 3.0)

        // Update file on disk BEFORE openDescriptor ever unblocks.
        try "# Version 2 updated while openDescriptor stalled\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let rev2 = try XCTUnwrap(BoundedFileReader.revision(at: fileURL))
        XCTAssertNotEqual(rev1, rev2)

        // Fallback poll MUST deliver rev2 on the separate poll queue while openDescriptor is still blocked!
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            polledRevisions.contains(rev2) && monitor.lastObservedDiskRevision == rev2
        }, "Fallback polling must observe changed revision while openDescriptor is stalled")

        // Now unblock the stalled openDescriptor: obsolete fd must be closed and stale rev1 must not regress baseline.
        releaseOpen.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            closedLock.lock(); defer { closedLock.unlock() }
            return closedFDs.contains(fakeFD)
        }, "Late stalled descriptor must be closed once fallback owns monitoring")
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(initialCallbacks, 0, "Stale pre-stall initial revision must not fire after fallback took over")
        XCTAssertEqual(monitor.lastObservedDiskRevision, rev2, "Late startup must not regress lastObservedDiskRevision to rev1")
    }

    // MARK: - Q16-05 / H16-12

    func testQ16_05_PendingMoveClassifierCannotUndoClearMenuOrReorderNewerOpen() {
        let defaults = makeIsolatedDefaults()
        let history = RecentDocumentHistory(defaults: defaults, limit: 10)
        let docA = isolation.rootDirectory.appendingPathComponent("a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("b.md")
        let docC = isolation.rootDirectory.appendingPathComponent("c.md")
        history.record(docA)

        // Part 1: Clear Menu while rename classifier is paused -> late true must leave history empty.
        let entered1 = expectation(description: "classifier entered 1")
        let release1 = DispatchSemaphore(value: 0)
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            entered1.fulfill()
            _ = release1.wait(timeout: .now() + 5)
            return true
        }
        let done1 = expectation(description: "rename 1 done")
        history.recordMountedDocumentURLChange(from: docA, to: docB) { done1.fulfill() }
        wait(for: [entered1], timeout: 3.0)

        history.clear()
        XCTAssertTrue(history.urls.isEmpty)
        release1.signal()
        wait(for: [done1], timeout: 3.0)
        XCTAssertTrue(history.urls.isEmpty, "Late positive move classification must not resurrect entry after Clear Menu")

        // Part 2: Intervening open of docC while A -> B classifier is paused -> docC stays on top, docA removed.
        history.record(docA)
        let entered2 = expectation(description: "classifier entered 2")
        let release2 = DispatchSemaphore(value: 0)
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            entered2.fulfill()
            _ = release2.wait(timeout: .now() + 5)
            return true
        }
        let done2 = expectation(description: "rename 2 done")
        history.recordMountedDocumentURLChange(from: docA, to: docB) { done2.fulfill() }
        wait(for: [entered2], timeout: 3.0)

        history.record(docC)
        release2.signal()
        wait(for: [done2], timeout: 3.0)
        XCTAssertEqual(
            history.urls.map { $0.standardizedFileURL.path },
            [docC.standardizedFileURL.path, docB.standardizedFileURL.path],
            "Late rename removal must preserve newer document C at top and remove A in place"
        )
    }

    // MARK: - Q16-06

    func testQ16_06_EditingNotesDuringFinalVerificationReEnablesContinueAndUsesEditedNotes() throws {
        let draft = IncidentDraft(ErrorFeedback.capture(.mermaid, stage: "render"))
        draft.includeDiagnostics = true
        draft.materialContext = FeedbackMaterialContext(
            document: "```mermaid\ngraph TD\nA-->B\n```\n",
            sample: nil,
            originalURL: nil,
            provenance: "test",
            displayName: "diagram.md"
        )
        draft.includeDocument = true

        let controller = IncidentReportWindow(draft: draft)
        defer { controller.window?.close() }
        controller.metadataInspectorForTesting = { _ in .absent }
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            controller.isSubmitEnabledForTesting && controller.isRevealEnabledForTesting
        })

        let verifyEntered = expectation(description: "verify entered")
        let releaseVerify = DispatchSemaphore(value: 0)
        let verifyDone = expectation(description: "verify main path done")
        controller.beforeVerifyCompleteForTesting = {
            verifyEntered.fulfill()
            _ = releaseVerify.wait(timeout: .now() + 5)
        }
        controller.onVerifyMainPathCompletedForTesting = {
            verifyDone.fulfill()
        }

        var uploadedDrafts: [String] = []
        controller.openFeedback = { submitted in
            uploadedDrafts.append(submitted.notes)
        }

        // Click Continue -> enters verification, disabling Continue.
        controller.triggerContinueForTesting()
        wait(for: [verifyEntered], timeout: 5.0)
        XCTAssertFalse(controller.isSubmitEnabledForTesting, "Continue must be disabled while final verification runs")

        // Edit notes while verification is paused.
        let editedNotes = "Edited feedback description during verification"
        controller.simulateNotesEditForTesting(editedNotes)

        // Release stale verification and drain main queue.
        releaseVerify.signal()
        wait(for: [verifyDone], timeout: 5.0)

        XCTAssertTrue(waitUntil(timeout: 5.0) {
            controller.isSubmitEnabledForTesting && controller.isRevealEnabledForTesting
        }, "Continue and local ZIP review must recover automatically after editing notes during verification")
        XCTAssertTrue(uploadedDrafts.isEmpty, "Old unedited ZIP must NOT be uploaded automatically after note edit")
        XCTAssertEqual(draft.notes, editedNotes)
    }

    // MARK: - Q16-07

    func testQ16_07_JournalLockContentionTimesOutCleanlyWithoutStallingUnrelatedIncident() throws {
        // Hold a real cross-process flock on `.journal.lock` in the isolated attachment journal root.
        let root = FeedbackAttachmentJob.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockFile = root.appendingPathComponent(".journal.lock")
        let holderFD = lockFile.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        XCTAssertGreaterThanOrEqual(holderFD, 0)
        XCTAssertEqual(flock(holderFD, LOCK_EX), 0)
        var lockReleased = false
        defer {
            if !lockReleased {
                _ = flock(holderFD, LOCK_UN)
                Darwin.close(holderFD)
            }
        }

        let draft = IncidentDraft(ErrorFeedback.capture(.renderer, stage: "render"))
        draft.materialContext = FeedbackMaterialContext(document: "# Lock test\n", sample: nil, originalURL: nil, provenance: "test", displayName: "lock.md")
        draft.includeDocument = true

        let controller = IncidentReportWindow(draft: draft)
        defer { controller.window?.close() }
        controller.metadataInspectorForTesting = { _ in .absent }
        controller.attachmentJournalPrepareTimeoutForTesting = 0.25

        var networkUploadCalled = false
        var openedFeedback = false
        controller.openFeedback = { _ in openedFeedback = true }
        controller.attachmentClient = {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [R16FollowUpMockProtocol.self]
            R16FollowUpMockProtocol.handler = { _ in
                networkUploadCalled = true
                return (500, Data())
            }
            return FeedbackAttachmentClient(configuration: config)
        }

        XCTAssertTrue(waitUntil(timeout: 5.0) {
            controller.isSubmitEnabledForTesting && controller.isRevealEnabledForTesting
        })

        // Trigger Continue -> hits journal lock wait -> must time out cleanly within budget.
        controller.triggerContinueForTesting()
        let timeoutMsg = ErrorFeedback.text("Preparing the attachment timed out. You can try again, choose another document, or continue without an attachment.")
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            controller.isSubmitEnabledForTesting && controller.statusTextForTesting == timeoutMsg
        }, "Window must recover from journal lock timeout within budget, got status: \(controller.statusTextForTesting)")
        XCTAssertFalse(networkUploadCalled, "Timed-out local journal preparation must not start network upload")

        // Release the lock and verify the late timed-out preparation never uploads or overwrites a newer user choice.
        _ = flock(holderFD, LOCK_UN)
        Darwin.close(holderFD)
        lockReleased = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(networkUploadCalled)
        XCTAssertFalse(openedFeedback)

        // Verify a second unrelated incident prepares cleanly right after the lock releases.
        let draft2 = IncidentDraft(ErrorFeedback.capture(.math, stage: "render"))
        draft2.materialContext = FeedbackMaterialContext(document: "$x^2$", sample: nil, originalURL: nil, provenance: "test", displayName: "second.md")
        draft2.includeDocument = true
        let zip2 = try draft2.prepareDocumentAttachment()
        let sha2 = try XCTUnwrap(draft2.attachmentZipSHA256)
        let exp2 = expectation(description: "second incident prepares cleanly")
        Task {
            do {
                let job = try await FeedbackAttachmentCoordinator.shared.prepare(
                    draft2,
                    zip: zip2,
                    expectedZipSHA256: sha2,
                    expectedRevocationGeneration: FeedbackAttachmentCoordinator.currentRevocationGeneration(for: draft2.incident.id),
                    timeout: 3.0
                )
                XCTAssertEqual(job.incident.id, draft2.incident.id)
                exp2.fulfill()
            } catch {
                XCTFail("Second incident prepare should succeed after lock release: \(error)")
            }
        }
        wait(for: [exp2], timeout: 5.0)
    }

    // MARK: - Q16-08

    func testQ16_08_DiagnosticHistoryTimeoutPreservesConfirmedPreferenceSave() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("q16-08-prefs.plist")
        let historyURL = isolation.rootDirectory.appendingPathComponent("q16-08-history.json")
        let sharedStore = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false)
        let history = SettingsHistoryStore(fileURL: historyURL)

        let historyBlockEntered = expectation(description: "history write entered")
        let releaseHistory = DispatchSemaphore(value: 0)
        history.beforeWriteForTesting = {
            historyBlockEntered.fulfill()
            _ = releaseHistory.wait(timeout: .now() + 5)
        }

        let prefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: history,
            reportSaveFailures: true
        )
        prefs.uiLanguage = "de"

        var results: [AppearancePreference.SharedPreferenceFlushResult] = []
        let flushDone = expectation(description: "flush settled")
        prefs.flushSharedPreferencesDetailedAsync(timeout: 0.15) { res in
            results.append(res)
            flushDone.fulfill()
        }
        wait(for: [historyBlockEntered], timeout: 3.0)
        wait(for: [flushDone], timeout: 3.0)
        releaseHistory.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(results.count, 1, "Flush completion must fire exactly once")
        XCTAssertEqual(results.first?.preferencesSaved, true, "Confirmed preference save must be preserved when history times out")
        XCTAssertEqual(results.first?.historySaved, false, "Stalled history must be reported as unsaved")
    }

    // MARK: - Q16-09

    func testQ16_09_SlowLocalLinkDoesNotStallUnrelatedHTTPSLinkAndTimesOutBoundedly() throws {
        let docA = isolation.rootDirectory.appendingPathComponent("docA.md")
        let docB = isolation.rootDirectory.appendingPathComponent("docB.md")
        try "# A".write(to: docA, atomically: true, encoding: .utf8)
        try "# B".write(to: docB, atomically: true, encoding: .utf8)

        let localProbeEntered = expectation(description: "local exists probe entered")
        let releaseLocalProbe = DispatchSemaphore(value: 0)
        LinkNavigation.localProbeTimeoutForTesting = 0.25
        LinkNavigation.localFileExistsForTesting = { path in
            if path.hasSuffix("slow-local.md") {
                localProbeEntered.fulfill()
                _ = releaseLocalProbe.wait(timeout: .now() + 5)
                return true
            }
            return FileManager.default.fileExists(atPath: path)
        }

        var localRoutes: [LinkDestinationRoute] = []
        let localSettled = expectation(description: "local link timed out")
        LinkNavigation.routeHrefAsync("slow-local.md", relativeTo: docA) { route in
            localRoutes.append(route)
            localSettled.fulfill()
        }
        wait(for: [localProbeEntered], timeout: 3.0)

        // While the local link is stalled, click an HTTPS link in another window -> must resolve immediately!
        var externalRoute: LinkDestinationRoute?
        let externalSettled = expectation(description: "https link resolved immediately")
        LinkNavigation.routeHrefAsync("https://example.org/docs", relativeTo: docB) { route in
            externalRoute = route
            externalSettled.fulfill()
        }
        wait(for: [externalSettled], timeout: 0.5)
        XCTAssertEqual(externalRoute, .externalURL(URL(string: "https://example.org/docs")!))

        // Wait for the stalled local link to settle once with `.localProbeTimedOut`.
        wait(for: [localSettled], timeout: 3.0)
        XCTAssertEqual(localRoutes, [.localProbeTimedOut("slow-local.md")])

        // Unblock the stalled local probe -> must NOT emit a second/late completion.
        releaseLocalProbe.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(localRoutes.count, 1, "Late local probe return must be suppressed after timeout")
    }

    // MARK: - Q16-10

    func testQ16_10_RepeatedFollowStatusProbeFailuresSuspendFollowAndSurfaceNotice() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-10.md")
        try "# Live Log\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let loadExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in loadExp.fulfill() }
        wait(for: [loadExp], timeout: 5.0)
        vc.markCommittedVisibleRenderForTesting()
        vc.setWebViewLoadedForTesting(true)
        vc.followStatusPollTimeoutForTesting = 0.05

        vc.startFollowingForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        // 1. Single timeout followed by a valid reply keeps Follow active without notice.
        var mode = "timeout"
        vc.evalScriptRunnerForTesting = { _, cb in
            if mode == "timeout" {
                // Intentionally never reply -> triggers watchdog timeout.
            } else if mode == "ok" {
                cb(["paused": false, "selected": false, "copying": false], nil)
            } else {
                cb(nil, NSError(domain: "WKErrorDomain", code: 4))
            }
        }

        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { !vc.isFollowPollBusyForTesting })
        XCTAssertTrue(vc.isFollowEnabledForTesting, "Single transient timeout must keep Follow active")

        mode = "ok"
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { !vc.isFollowPollBusyForTesting })
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        // 2. Three consecutive immediate errors must suspend Follow and attach a persistent .renderer notice.
        mode = "error"
        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
            XCTAssertTrue(waitUntil { !vc.isFollowPollBusyForTesting })
        }
        XCTAssertFalse(vc.isFollowEnabledForTesting, "Repeated status probe failures must suspend Follow")
        XCTAssertTrue(
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .renderer }),
            "Suspending Follow after repeated status failures must surface a persistent renderer reload notice"
        )
    }

    // MARK: - Q16-11

    @MainActor
    func testQ16_11_DirectQuickLookReportCreatesPendingDiscoveryCandidateRespectingOptOut() async throws {
        let regDir = isolation.rootDirectory.appendingPathComponent("direct-regs-\(UUID().uuidString)", isDirectory: true)
        let followFile = isolation.rootDirectory.appendingPathComponent("follow-up-\(UUID().uuidString).json")
        let defaults = makeIsolatedDefaults()
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: isolation.rootDirectory.appendingPathComponent("prefs-q16-11.plist"), alwaysReload: false),
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        ErrorFeedback.preferenceProvider = { prefs }
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true

        // 1. Exercise the REAL broker DirectFeedbackIssueLauncher (Q17-15):
        //    (a) tracking enabled + browser open succeeds -> writes ID-only marker
        //    (b) tracking enabled + browser refuses -> writes NO marker
        //    (c) tracking disabled + browser open succeeds -> writes NO marker
        let brokerCoord = FeedbackHandoffBrokerCoordinator(ttl: 300)
        let launcher = DirectFeedbackIssueLauncher(coordinator: brokerCoord)

        prefs.feedbackFollowRepliesEnabled = true
        let incidentA = ErrorFeedback.capture(.mermaid, stage: "render")
        let draftA = IncidentDraft(incidentA)
        draftA.notes = "PRIVATE USER NOTES MUST NEVER APPEAR IN DIRECT MARKER"

        var capturedRequestData: Data?
        let persistedAExp = expectation(description: "broker persisted marker for incidentA")
        let replyAExp = expectation(description: "broker replied for incidentA")
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, completion in
            XCTAssertEqual(transport, .directGitHub)
            capturedRequestData = data
            launcher.launch(
                requestData: data,
                opener: { _ in true },
                persistMarker: { reg in (try? reg.persist(in: regDir)) != nil },
                onMarkerPersistenceFinished: { ok in
                    XCTAssertTrue(ok)
                    persistedAExp.fulfill()
                },
                reply: { opened in
                    completion(opened ? .confirmed : .failed)
                    replyAExp.fulfill()
                }
            )
        }
        ErrorFeedback.report(draftA, review: false)
        await fulfillment(of: [replyAExp, persistedAExp], timeout: 5.0)
        let encodedReq = try XCTUnwrap(capturedRequestData)
        let decodedReq = try XCTUnwrap(IncidentFeedbackRequest.decode(encodedReq))
        XCTAssertEqual(decodedReq.trackReplies, true)

        // (b) Tracking enabled + browser open REFUSED -> broker must NOT write a marker!
        let incidentRefused = ErrorFeedback.capture(.math, stage: "render")
        let draftRefused = IncidentDraft(incidentRefused)
        let replyRefusedExp = expectation(description: "broker refused reply")
        var refusedMarkerCalled = false
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, completion in
            XCTAssertEqual(transport, .directGitHub)
            launcher.launch(
                requestData: data,
                opener: { _ in false },
                persistMarker: { reg in
                    refusedMarkerCalled = true
                    return (try? reg.persist(in: regDir)) != nil
                },
                reply: { opened in
                    XCTAssertFalse(opened)
                    completion(opened ? .confirmed : .failed)
                    replyRefusedExp.fulfill()
                }
            )
        }
        ErrorFeedback.report(draftRefused, review: false)
        await fulfillment(of: [replyRefusedExp], timeout: 5.0)
        XCTAssertFalse(refusedMarkerCalled, "Refused browser open must never persist a tracking marker")
        let refusedMarkerPath = regDir.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + incidentRefused.id.uuidString + ".json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: refusedMarkerPath.path))

        // Confirm marker file on disk contains ONLY ID/dates — zero notes or document bytes.
        let markerFile = regDir.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + incidentA.id.uuidString + ".json")
        let rawMarkerText = try String(contentsOf: markerFile, encoding: .utf8)
        XCTAssertTrue(rawMarkerText.contains(incidentA.id.uuidString))
        XCTAssertFalse(rawMarkerText.contains("PRIVATE USER NOTES"))

        // Mock GitHub discovery: first pass has no matching issue -> abandoned form stays pending (unlinked).
        var issueBody = ""
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [R16FollowUpMockProtocol.self]
        R16FollowUpMockProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues") {
                if issueBody.isEmpty {
                    return (200, Data("[]".utf8))
                }
                let isoNow = ISO8601DateFormatter().string(from: Date())
                let payload: [[String: Any]] = [[
                    "id": 9416,
                    "number": 416,
                    "title": "[mermaid] Diagram failed",
                    "body": issueBody,
                    "html_url": "https://github.com/xykong/flux-markdown/issues/416",
                    "created_at": isoNow,
                    "updated_at": isoNow,
                ]]
                return (200, try JSONSerialization.data(withJSONObject: payload))
            }
            return (200, Data("[]".utf8))
        }

        let controller = FeedbackFollowUpController(
            file: followFile,
            session: URLSession(configuration: sessionConfig),
            defaults: defaults,
            attachmentJobsProvider: { [] },
            directRegistrationDirectory: regDir,
            sharedPreference: prefs
        )
        controller.consumePendingDirectRegistrations()
        await controller.waitForDirectRegistrationDrainForTesting()
        XCTAssertEqual(controller.state.reports.map(\.incident), [incidentA.id])
        XCTAssertNil(controller.state.reports.first?.issue, "Unpublished direct form must stay pending, never marked submitted")

        // Second pass: publish exact incident ID on GitHub -> discovery links issue #416.
        issueBody = "Incident: \(incidentA.id.uuidString)\n"
        controller.refresh(force: true)
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            if controller.state.reports.first(where: { $0.incident == incidentA.id })?.issue?.number == 416 {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(
            controller.state.reports.first(where: { $0.incident == incidentA.id })?.issue?.number,
            416,
            "Published exact incident ID must link automatically in My Feedback"
        )

        // 2. Disable reply tracking -> direct Quick Look form sets trackReplies=false and broker writes NO marker even on open success.
        controller.enable(false)
        XCTAssertFalse(prefs.feedbackFollowRepliesEnabled)
        let incidentB = ErrorFeedback.capture(.math, stage: "render")
        let draftB = IncidentDraft(incidentB)
        var capturedB: IncidentFeedbackRequest?
        var disabledMarkerCalled = false
        let replyBExp = expectation(description: "broker disabled reply")
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, _, completion in
            capturedB = IncidentFeedbackRequest.decode(data)
            launcher.launch(
                requestData: data,
                opener: { _ in true },
                persistMarker: { reg in
                    disabledMarkerCalled = true
                    return (try? reg.persist(in: regDir)) != nil
                },
                reply: { opened in
                    XCTAssertTrue(opened)
                    completion(opened ? .confirmed : .failed)
                    replyBExp.fulfill()
                }
            )
        }
        ErrorFeedback.report(draftB, review: false)
        await fulfillment(of: [replyBExp], timeout: 5.0)
        XCTAssertEqual(capturedB?.trackReplies, false, "Disabled tracking must propagate trackReplies=false")
        XCTAssertFalse(disabledMarkerCalled, "Disabled tracking must never persist a tracking marker")
        let disabledMarkerPath = regDir.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + incidentB.id.uuidString + ".json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: disabledMarkerPath.path))

        // Even if a stale marker existed on disk, disabled host tracking must discard it without recording.
        _ = try PendingDirectFeedbackRegistration(incidentID: incidentB.id, date: incidentB.date, createdAt: Date()).persist(in: regDir)
        controller.consumePendingDirectRegistrations()
        await controller.waitForDirectRegistrationDrainForTesting()
        XCTAssertFalse(controller.state.reports.contains(where: { $0.incident == incidentB.id }))
    }

    // MARK: - Q16-12

    func testQ16_12_NativeQuickLookNoticeControlsBindLocalizedDisclosureToActualTransportAcrossSixLocales() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        var distinctCapturedReviewHelp = Set<String>()
        for locale in locales {
            LocalizationManager.apply(languageCode: locale)
            XCTAssertEqual(LocalizationManager.activeLanguage, locale)

            let directHelp = ErrorFeedback.reportActionHelp
            let reviewWithoutDocHelp = ErrorFeedback.reviewActionHelp(hasCapturedDocument: false)
            let reviewWithDocHelp = ErrorFeedback.reviewActionHelp(hasCapturedDocument: true)
            XCTAssertNotEqual(directHelp, reviewWithoutDocHelp)
            XCTAssertNotEqual(directHelp, reviewWithDocHelp)
            XCTAssertNotEqual(reviewWithoutDocHelp, reviewWithDocHelp, "Locale \(locale) must distinguish captured-preview review from error-only review")
            distinctCapturedReviewHelp.insert(reviewWithDocHelp)

            let draftNoDoc = IncidentDraft(ErrorFeedback.capture(.renderer, stage: "render"))
            let noticeNoDoc = IncidentNotice(draft: draftNoDoc, recoveryTitle: "Reload", recovery: {})
            let helpNoDoc = noticeNoDoc.feedbackControlHelpForTesting
            XCTAssertEqual(helpNoDoc.reportToolTip, directHelp)
            XCTAssertEqual(helpNoDoc.reportA11yHelp, directHelp)
            XCTAssertEqual(helpNoDoc.reviewMenuToolTip, reviewWithoutDocHelp)
            XCTAssertEqual(helpNoDoc.optionsToolTip, reviewWithoutDocHelp)
            XCTAssertEqual(helpNoDoc.optionsA11yHelp, reviewWithoutDocHelp)

            let draftWithDoc = IncidentDraft(ErrorFeedback.capture(.mermaid, stage: "render"))
            draftWithDoc.materialContext = FeedbackMaterialContext(document: "graph TD\nA-->B", sample: nil, originalURL: nil, provenance: "captured", displayName: "a.mmd", sourceFormat: .mermaid)
            let noticeWithDoc = IncidentNotice(draft: draftWithDoc, recoveryTitle: "Reload", recovery: {})
            let helpWithDoc = noticeWithDoc.feedbackControlHelpForTesting
            XCTAssertEqual(helpWithDoc.reportToolTip, directHelp)
            XCTAssertEqual(helpWithDoc.reportA11yHelp, directHelp)
            XCTAssertEqual(helpWithDoc.reviewMenuToolTip, reviewWithDocHelp)
            XCTAssertEqual(helpWithDoc.optionsToolTip, reviewWithDocHelp)
            XCTAssertEqual(helpWithDoc.optionsA11yHelp, reviewWithDocHelp)
        }
        XCTAssertEqual(distinctCapturedReviewHelp.count, 6)
    }

    // MARK: - Q16-13

    func testQ16_13_VisibleQuickLookCopyButtonFollowsCommittedRenderPreferenceUntilReload() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("q16-13-prefs.plist")
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-13.md")
        try "```swift\nprint(42)\n```\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController(storeURL: prefsURL)
        defer { vc.viewWillDisappear() }
        vc.appearancePreferences.showCopyButtons = true
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        let firstRender = expectation(description: "first render")
        vc.triggerManualReloadForTesting { _ in firstRender.fulfill() }
        wait(for: [firstRender], timeout: 5.0)
        XCTAssertTrue(vc.effectiveBlockCopyEnabledForTesting)

        // Toggle showCopyButtons OFF externally while preview stays mounted.
        vc.appearancePreferences.showCopyButtons = false
        XCTAssertTrue(vc.effectiveBlockCopyEnabledForTesting, "Still-visible copy buttons must keep working until Reload")
        let pb = NSPasteboard(name: NSPasteboard.Name("com.flux.r16.q16-13.\(UUID().uuidString)"))
        let acceptedBeforeReload = vc.handleBlockCopyBodyForTesting([
            "id": "1",
            "generation": vc.currentCopyGenerationForTesting,
            "text": "print(42)",
        ], pasteboard: pb)
        XCTAssertTrue(acceptedBeforeReload)
        XCTAssertEqual(pb.string(forType: .string), "print(42)")

        // Compact mode must still exclude copy buttons immediately.
        vc.setPreviewModeForTesting(.compact)
        XCTAssertFalse(vc.effectiveBlockCopyEnabledForTesting)
        vc.setPreviewModeForTesting(.expanded)
        XCTAssertTrue(vc.effectiveBlockCopyEnabledForTesting)

        // After Reload, the new preference takes effect and blockCopy is disabled.
        let secondRender = expectation(description: "second render")
        vc.triggerManualReloadForTesting { _ in secondRender.fulfill() }
        wait(for: [secondRender], timeout: 5.0)
        XCTAssertFalse(vc.effectiveBlockCopyEnabledForTesting, "After Reload, disabled showCopyButtons must take effect")
        let acceptedAfterReload = vc.handleBlockCopyBodyForTesting([
            "id": "2",
            "generation": vc.currentCopyGenerationForTesting,
            "text": "should not copy",
        ], pasteboard: pb)
        XCTAssertFalse(acceptedAfterReload)
    }

    // MARK: - Q16-14

    func testQ16_14_LateSearchLaunchSuccessCannotDismissNewerOversizedSearchFailure() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-14.md")
        try "# Small initially\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        let prepExp = expectation(description: "prepare small")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)

        var firstSearchCompletion: ((Bool) -> Void)?
        vc.searchDocumentOpener = { _, cb in
            firstSearchCompletion = cb
        }

        // First search launches host opener and waits.
        vc.triggerSearchRequestForTesting()
        XCTAssertNotNil(firstSearchCompletion)

        // Reload observes stable size > 32 MiB.
        let bigFile = isolation.rootDirectory.appendingPathComponent("q16-14-big.md")
        FileManager.default.createFile(atPath: bigFile.path, contents: Data("# Huge file head\n".utf8))
        let fh = try FileHandle(forWritingTo: bigFile)
        try fh.truncate(atOffset: UInt64(BoundedFileReader.documentLimit + 4096))
        try fh.close()
        let bigRev = try PreviewFileReader.revision(at: bigFile)
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Huge file head\n",
                isTruncated: true,
                revision: bigRev,
                changedDuringRead: false
            )
        }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let reloadExp = expectation(description: "reload huge")
        vc.triggerManualReloadForTesting { _ in reloadExp.fulfill() }
        wait(for: [reloadExp], timeout: 5.0)

        // Second search hits local size-limit rejection BEFORE first opener returns.
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .search }))
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            vc.lastToastHintForTesting == ErrorFeedback.text(PreviewLimitNotice.revealGuidance)
        })

        // First opener now returns success late -> must NOT clear the newer oversized search notice or toast!
        firstSearchCompletion?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .search }),
            "Late success from superseded search launch must not dismiss newer local size-limit failure notice"
        )
        XCTAssertEqual(
            vc.lastToastHintForTesting,
            ErrorFeedback.text(PreviewLimitNotice.revealGuidance),
            "Late success from superseded search launch must not dismiss newer toast"
        )
    }

    // MARK: - Q16-15

    func testQ16_15_DiagramSaveHandoffOutcomesRecordDiagramExportWithDistinctGuidanceAndCopyPNG() {
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let webView = WKWebView(frame: hostView.bounds)
        let bridge = DiagramExportBridge(pasteboard: NSPasteboard(name: NSPasteboard.Name("com.flux.r16.q16-15.\(UUID().uuidString)")))
        let gen = UUID().uuidString
        let fileURL = isolation.rootDirectory.appendingPathComponent("diagram.md")

        var replies: [String] = []
        bridge.replyObserver = { _, _, status in replies.append(status) }

        // 1. Confirmed launch -> replies "openApp" with no failure notice.
        bridge.openForReadingWithOutcome = { _, cb in cb(.confirmed) }
        bridge.handleRequest(
            DiagramExportRequest(id: "1", generation: gen, action: "png", svg: "<svg></svg>"),
            webView: webView,
            generation: gen,
            fileURL: fileURL,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertEqual(replies.last, "openApp")
        XCTAssertTrue(hostView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty)

        // 2. Refused launch (.failed) -> .diagramExport incident + refusal guidance + Copy PNG recovery.
        bridge.openForReadingWithOutcome = { _, cb in cb(.failed) }
        bridge.handleRequest(
            DiagramExportRequest(id: "2", generation: gen, action: "png", svg: "<svg></svg>"),
            webView: webView,
            generation: gen,
            fileURL: fileURL,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertEqual(replies.last, "failed")
        let refusedNotice = hostView.subviews.compactMap({ $0 as? IncidentNotice }).last
        XCTAssertEqual(refusedNotice?.failureKind, .diagramExport)
        XCTAssertTrue(
            refusedNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains("Could not open this document in FluxMarkdown to save the diagram") }) == true
        )
        XCTAssertFalse(
            refusedNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains("relative to the document") }) == true,
            "Diagram handoff failure must never show link-path troubleshooting copy"
        )

        // 3. Timed-out launch (.unconfirmedTimeout) -> .diagramExport incident + distinct unconfirmed guidance.
        bridge.openForReadingWithOutcome = { _, cb in cb(.unconfirmedTimeout) }
        bridge.handleRequest(
            DiagramExportRequest(id: "3", generation: gen, action: "svg", svg: "<svg></svg>"),
            webView: webView,
            generation: gen,
            fileURL: fileURL,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertEqual(replies.last, "failed")
        let timeoutNotice = hostView.subviews.compactMap({ $0 as? IncidentNotice }).last
        XCTAssertEqual(timeoutNotice?.failureKind, .diagramExport)
        XCTAssertTrue(
            timeoutNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains("did not confirm opening this document in time to save the diagram") }) == true
        )
    }

    // MARK: - Q16-16

    func testQ16_16_ReproductionZIPPreservesSourceFormatAndWindowMetadataAndLabelsExcerpts() throws {
        // 1. Standalone .mmd -> entry named `document.mmd` and manifest records sourceFormat = "mermaid".
        let mmdURL = isolation.rootDirectory.appendingPathComponent("flow.mmd")
        let mmdSource = "graph TD\nA-->B\n"
        let mmdIncident = ErrorFeedback.capture(.mermaid, stage: "render")
        let mmdDraft = IncidentDraft(mmdIncident)
        mmdDraft.materialContext = FeedbackMaterialContext.captured(
            document: mmdSource,
            url: mmdURL,
            first: 2,
            last: 3,
            startLineOffset: 0,
            virtualWrapperLeadingLines: 1,
            virtualWrapperTrailingLines: 1,
            sourceFormat: .mermaid,
            windowScope: .full,
            startLineUnknown: false
        )
        mmdDraft.includeDocument = true
        let mmdPkg = try FeedbackReproduction.prepare(
            source: mmdSource,
            mode: "document",
            diagnostics: "diag",
            incident: mmdIncident.id,
            originalURL: mmdURL,
            provenance: "captured-quicklook-render-input",
            sourceFormat: .mermaid,
            windowScope: .full
        )
        XCTAssertTrue(mmdPkg.entries.contains(where: { $0.name == "document.mmd" }))
        XCTAssertFalse(mmdPkg.entries.contains(where: { $0.name == "document.md" }))
        let mmdManifestData = try XCTUnwrap(mmdPkg.entries.first(where: { $0.name == "manifest.json" })?.data)
        let mmdManifest = try XCTUnwrap(JSONSerialization.jsonObject(with: mmdManifestData) as? [String: Any])
        XCTAssertEqual(mmdManifest["sourceFormat"] as? String, "mermaid")
        XCTAssertEqual(mmdManifest["windowScope"] as? String, "full")

        // 2. Tail excerpt with unknown starting line survives IncidentDocumentTransfer + labels report window as excerpt.
        let tailIncident = ErrorFeedback.capture(.math, stage: "render")
        var req = IncidentFeedbackRequest(incident: tailIncident, includeDiagnostics: true, notes: "")
        req.review = true
        let transfer = IncidentDocumentTransfer(
            request: req,
            document: "$$x^2 + y^2 = z^2$$\n",
            sample: "$$x^2 + y^2 = z^2$$",
            displayName: "huge.md",
            sourceFormat: .markdown,
            windowScope: .tail,
            startLineOffset: 0,
            startLineUnknown: true
        )
        let transferData = try JSONEncoder().encode(transfer)
        let decodedTransfer = try XCTUnwrap(IncidentDocumentTransfer.decode(transferData))
        XCTAssertEqual(decodedTransfer.sourceFormat, .markdown)
        XCTAssertEqual(decodedTransfer.windowScope, .tail)
        XCTAssertEqual(decodedTransfer.startLineUnknown, true)

        let tailPkg = try FeedbackReproduction.prepare(
            source: decodedTransfer.document,
            mode: "document",
            diagnostics: "diag",
            incident: tailIncident.id,
            provenance: "captured-quicklook-render-input",
            sourceFormat: decodedTransfer.sourceFormat,
            windowScope: decodedTransfer.windowScope ?? .full,
            startLineOffset: decodedTransfer.startLineOffset ?? 0,
            startLineUnknown: decodedTransfer.startLineUnknown ?? false
        )
        let tailManifestData = try XCTUnwrap(tailPkg.entries.first(where: { $0.name == "manifest.json" })?.data)
        let tailManifest = try XCTUnwrap(JSONSerialization.jsonObject(with: tailManifestData) as? [String: Any])
        XCTAssertEqual(tailManifest["windowScope"] as? String, "tail")
        XCTAssertEqual(tailManifest["startLineUnknown"] as? Bool, true)
        XCTAssertNil(tailManifest["startLineOffset"])

        let tailDraft = IncidentDraft(tailIncident)
        tailDraft.materialContext = FeedbackMaterialContext(
            document: decodedTransfer.document,
            sample: decodedTransfer.sample,
            originalURL: nil,
            provenance: "captured-quicklook-render-input",
            displayName: "huge.md",
            sourceFormat: .markdown,
            windowScope: .tail,
            startLineUnknown: true
        )
        let reportWindow = IncidentReportWindow(draft: tailDraft)
        defer { reportWindow.window?.close() }
        XCTAssertEqual(
            reportWindow.includeDocumentTitleForTesting,
            ErrorFeedback.text("Include captured preview excerpt (end)"),
            "Tail excerpt must be clearly labeled as a captured preview excerpt in the review window"
        )
    }

    // MARK: - Q16-17

    func testQ16_17_OversizedPreviewLocalLinkUsesRevealGuidanceWithoutMainAppHint() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q16-17-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Oversized (>32 MiB) readable UTF-8 file: local link must show revealGuidance in both notice AND toast.
        let oversizedURL = dir.appendingPathComponent("huge.md")
        let header = Data("# Big doc\n[other](other.md)\n".utf8)
        let block = Data(repeating: 0x61, count: 1024 * 1024)
        FileManager.default.createFile(atPath: oversizedURL.path, contents: header)
        let fh = try FileHandle(forWritingTo: oversizedURL)
        _ = try fh.seekToEnd()
        // Write 3 MiB valid UTF-8 at start (past 2 MiB preview window) then pad to >32 MiB.
        for _ in 0..<3 { try fh.write(contentsOf: block) }
        try fh.truncate(atOffset: UInt64(BoundedFileReader.documentLimit) + 4096)
        try fh.close()

        let vcBig = makeIsolatedController()
        defer { vcBig.viewWillDisappear() }
        let bigPrep = expectation(description: "prepare oversized")
        vcBig.preparePreviewOfFile(at: oversizedURL) { _ in bigPrep.fulfill() }
        wait(for: [bigPrep], timeout: 5.0)

        for locale in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            LocalizationManager.apply(languageCode: locale)
            vcBig.triggerLinkClickForTesting("other.md")
            let expectedReveal = ErrorFeedback.text(PreviewLimitNotice.revealGuidance)
            XCTAssertTrue(
                waitUntil(timeout: 2.0) { vcBig.lastToastHintForTesting == expectedReveal },
                "Locale \(locale) oversized link toast must use Reveal guidance rather than main-app hint, got: \(String(describing: vcBig.lastToastHintForTesting))"
            )
            let linkNotice = vcBig.view.subviews.compactMap({ $0 as? IncidentNotice }).last { $0.failureKind == .link }
            XCTAssertNotNil(linkNotice)
            XCTAssertTrue(
                linkNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains(expectedReveal) }) == true,
                "Locale \(locale) oversized link notice must display Reveal guidance"
            )
        }

        // 2. Ordinary small file: explains Quick Look local-link limitation and offers main app.
        LocalizationManager.apply(languageCode: "en")
        let smallURL = dir.appendingPathComponent("small.md")
        try "# Small doc\n[other](other.md)\n".write(to: smallURL, atomically: true, encoding: .utf8)
        let vcSmall = makeIsolatedController()
        defer { vcSmall.viewWillDisappear() }
        let smallPrep = expectation(description: "prepare small")
        vcSmall.preparePreviewOfFile(at: smallURL) { _ in smallPrep.fulfill() }
        wait(for: [smallPrep], timeout: 5.0)

        vcSmall.triggerLinkClickForTesting("other.md")
        XCTAssertTrue(waitUntil(timeout: 2.0) { vcSmall.lastToastHintForTesting?.contains("Open in FluxMarkdown") == true })
        let smallNotice = vcSmall.view.subviews.compactMap({ $0 as? IncidentNotice }).last { $0.failureKind == .link }
        XCTAssertTrue(
            smallNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains("QuickLook preview does not support link navigation") }) == true
        )
    }
}
