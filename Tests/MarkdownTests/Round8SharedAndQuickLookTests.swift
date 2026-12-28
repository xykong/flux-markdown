import AppKit
import Foundation
import WebKit
import XCTest

/// Regression tests for Round 8 Wave R8-2 (Quick Look Extension & Shared Core: Q8-01..Q8-15 + shared core helpers).
final class Round8SharedAndQuickLookTests: XCTestCase {
    private var iso: TestEnvironmentIsolationGuard!
    private var savedQLPrefProvider: (() -> AppearancePreference)!
    private var savedQLLocBootstrapper: ((String) -> Void)!
    private var savedAlertPresenter: ((ErrorIncident, String?, String?, (() -> Void)?) -> Void)?
    private var savedCopyWriter: ((String) -> Bool)?

    override func setUpWithError() throws {
        try super.setUpWithError()
        iso = try TestEnvironmentIsolationGuard(label: "r8-ql")
        savedQLPrefProvider = PreviewViewController.defaultAppearancePreferencesProvider
        savedQLLocBootstrapper = PreviewViewController.localizationBootstrapper
        savedAlertPresenter = ErrorFeedback.alertPresenterForTesting
        savedCopyWriter = IncidentNotice.copyReportWriter
        PreviewViewController.defaultAppearancePreferencesProvider = { [weak iso = self.iso] in
            iso?.preference ?? AppearancePreference(
                sharedStore: SharedPreferenceStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("fallback-\(UUID().uuidString).plist"), alwaysReload: false),
                localStore: UserDefaults(),
                migrateFromAppGroup: false,
                history: nil,
                reportSaveFailures: false
            )
        }
        PreviewViewController.localizationBootstrapper = { _ in }
        ErrorFeedback.clearHistory()
    }

    override func tearDown() {
        ErrorFeedback.clearHistory()
        ErrorFeedback.alertPresenterForTesting = savedAlertPresenter
        IncidentNotice.copyReportWriter = savedCopyWriter
        PreviewViewController.defaultAppearancePreferencesProvider = savedQLPrefProvider
        PreviewViewController.localizationBootstrapper = savedQLLocBootstrapper
        iso?.tearDown()
        iso = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    // MARK: - Q8-01: A -> B -> A reload with intervening B domCommitted allocates fresh staged scope

    func testQ8_01_RevertingDuringInterveningDOMCommitReconcilesScopeForCopyAndFeedback() throws {
        let file = iso.rootDirectory.appendingPathComponent("revert.md")
        try "Revision A".write(to: file, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.viewDidLoad()

        var submittedGenerations: [String] = []
        var pendingBCompletion: ((Result<Any, Error>) -> Void)?
        var pendingACompletion: ((Result<Any, Error>) -> Void)?
        var submitCount = 0

        controller.asyncScriptRunnerForTesting = { script, completion in
            submitCount += 1
            if let range = script.range(of: #""documentGeneration":"([^"]+)""#, options: .regularExpression) {
                let match = String(script[range]).replacingOccurrences(of: "\"documentGeneration\":\"", with: "").dropLast()
                submittedGenerations.append(String(match))
            }
            if submitCount == 1 {
                completion(.success(["status": ["status": "completed"]]))
            } else if submitCount == 2 {
                // Hold revision B pending (simulating waiting on active text selection).
                pendingBCompletion = completion
            } else {
                pendingACompletion = completion
            }
        }

        let prepExp = expectation(description: "initial prepare")
        controller.preparePreviewOfFile(at: file) { error in
            XCTAssertNil(error)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        controller.isWebViewLoaded = true
        controller.renderCurrentModeForTesting()
        XCTAssertTrue(waitUntil { submittedGenerations.count == 1 })
        let genA1 = submittedGenerations[0]
        XCTAssertEqual(controller.currentCopyGenerationForTesting, genA1)

        // Update file to B and force reload (stages B, holds completion).
        try "Revision B".write(to: file, atomically: true, encoding: .utf8)
        controller.triggerManualReloadForTesting()
        XCTAssertTrue(waitUntil { submittedGenerations.count == 2 })
        let genB = submittedGenerations[1]
        XCTAssertNotEqual(genB, genA1)

        // Revert file to A, pause image analysis, and deliver B's domCommitted DURING A's analysis!
        try "Revision A".write(to: file, atomically: true, encoding: .utf8)
        let enteredLock = NSLock()
        var analysisEntered = false
        let releaseAnalysis = DispatchSemaphore(value: 0)
        controller.beforeImageAnalysisCompleteForTesting = {
            enteredLock.lock()
            analysisEntered = true
            enteredLock.unlock()
            _ = releaseAnalysis.wait(timeout: .now() + 5)
        }
        controller.triggerManualReloadForTesting()
        XCTAssertTrue(waitUntil {
            enteredLock.lock()
            defer { enteredLock.unlock() }
            return analysisEntered
        })

        // Intervening B commit promotes B to active scope while A's analysis is paused.
        controller.handleDOMCommittedForTesting(generation: genB)
        XCTAssertEqual(controller.currentCopyGenerationForTesting, genB)
        controller.beforeImageAnalysisCompleteForTesting = nil
        releaseAnalysis.signal()

        XCTAssertTrue(waitUntil { submittedGenerations.count == 3 })
        let genA2 = submittedGenerations[2]
        XCTAssertNotEqual(genA2, genA1, "Returning A after intervening B commit must stage a fresh scope instead of reusing stale A1")
        XCTAssertNotEqual(genA2, genB)

        // Complete B late (superseded) and complete A2 -> native copy & feedback must bind to A2!
        pendingBCompletion?(.success(["status": ["status": "completed"]]))
        controller.handleDOMCommittedForTesting(generation: genA2)
        pendingACompletion?(.success(["status": ["status": "completed"]]))

        XCTAssertEqual(controller.currentCopyGenerationForTesting, genA2)
        XCTAssertTrue(controller.receiveErrorFeedbackForTesting([
            "action": "record",
            "kind": "copy",
            "generation": genA2,
            "id": "1",
        ]))
    }

    // MARK: - Q8-02: Renderer startup failure during first read settles pendingPrepare with nil (not userCancelled)

    func testQ8_02_RendererStartupFailureDuringFirstReadDoesNotReturnUserCancelled() throws {
        let file = iso.rootDirectory.appendingPathComponent("startup-fail.md")
        try "# Startup".write(to: file, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.viewDidLoad()

        var prepareCompleted = false
        var prepareError: Error?
        let exp = expectation(description: "prepare finishes cleanly")
        controller.preparePreviewOfFile(at: file) { error in
            prepareCompleted = true
            prepareError = error
            exp.fulfill()
        }
        // Immediately trigger renderer provisional navigation failure while first read is in flight.
        let navError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotLoadFromNetwork)
        controller.webView(controller.webView!, didFailProvisionalNavigation: nil, withError: navError)

        wait(for: [exp], timeout: 5.0)
        XCTAssertTrue(prepareCompleted)
        XCTAssertNil(prepareError, "Renderer startup failure with mounted native recovery must not report CocoaError(.userCancelled)")
        XCTAssertTrue(IncidentNotice.hasVisibleNotice(in: controller.view))
    }

    // MARK: - Q8-04: Tail window passes windowStartsAfterByteZero even when startLine == 0

    func testQ8_04_BoundedTailPassesWindowStartsAfterByteZeroFlag() throws {
        let file = iso.rootDirectory.appendingPathComponent("tail-frontmatter.md")
        try "---\ntitle: middle\n---\nbody\n".write(to: file, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.viewDidLoad()

        var capturedScript: String?
        controller.asyncScriptRunnerForTesting = { script, completion in
            capturedScript = script
            completion(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prep")
        controller.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)

        controller.isWebViewLoaded = true
        controller.setPendingMarkdownForTesting("---\ntitle: middle\n---\nbody\n", truncated: false, fileSize: 20_000_000)
        controller.setWindowOffsetsForTesting(startByte: 18_000_000, startLine: 0)
        controller.renderCurrentModeForTesting()
        XCTAssertTrue(waitUntil { capturedScript != nil })
        XCTAssertTrue(capturedScript?.contains("\"windowStartsAfterByteZero\":true") == true)
    }

    // MARK: - Q8-05: Pre-commit render failure captures THIS attempt's settings & distinct incident ID

    func testQ8_05_PreCommitRenderFailureUsesAttemptSettingsAndDistinctIncidentID() throws {
        let file = iso.rootDirectory.appendingPathComponent("settings-fail.md")
        try "Version A".write(to: file, atomically: true, encoding: .utf8)
        iso.preference.baseFontSize = 14

        let controller = PreviewViewController()
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.viewDidLoad()

        var mode = 0
        controller.asyncScriptRunnerForTesting = { _, completion in
            mode += 1
            if mode == 1 {
                completion(.success(["status": ["status": "completed"]]))
            } else {
                completion(.failure(NSError(domain: "WKErrorDomain", code: 5)))
            }
        }

        let prepExp = expectation(description: "prep")
        controller.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        controller.isWebViewLoaded = true
        controller.renderCurrentModeForTesting()
        XCTAssertTrue(waitUntil { mode == 1 })

        // Change font size to 20 and file to Version B -> reload fails before domCommitted.
        iso.preference.baseFontSize = 20
        try "Version B".write(to: file, atomically: true, encoding: .utf8)
        controller.triggerManualReloadForTesting()
        XCTAssertTrue(waitUntil { mode == 2 })

        let firstFailure = ErrorFeedback.store.incidents.last(where: { $0.kind == .renderer && $0.phase == .failed })
        XCTAssertNotNil(firstFailure)
        XCTAssertEqual(firstFailure?.settings["baseFontSize"], "20")

        // Second failing revision C with same error code must produce a distinct incident ID.
        try "Version C".write(to: file, atomically: true, encoding: .utf8)
        controller.triggerManualReloadForTesting()
        XCTAssertTrue(waitUntil { mode == 3 })

        let secondFailure = ErrorFeedback.store.incidents.last(where: { $0.kind == .renderer && $0.phase == .failed })
        XCTAssertNotNil(secondFailure)
        XCTAssertNotEqual(firstFailure?.id, secondFailure?.id)
    }

    // MARK: - Q8-06: Recovery policy chooses Reveal in Finder for >32 MiB documents on ALL incident kinds

    func testQ8_06_RecoveryPolicyChecksHostLimitAcrossAllIncidentKinds() {
        XCTAssertEqual(PreviewLimitNotice.recovery(for: .link, followAvailable: false, isBeyondAppLimit: false), .openInApp)
        XCTAssertEqual(PreviewLimitNotice.recovery(for: .link, followAvailable: true, isBeyondAppLimit: true), .revealInFinder)
        XCTAssertEqual(PreviewLimitNotice.recovery(for: .renderer, followAvailable: true, isBeyondAppLimit: true), .revealInFinder)
        XCTAssertEqual(PreviewLimitNotice.recovery(for: .previewLimitBeyondApp, followAvailable: true, isBeyondAppLimit: true), .follow)
        XCTAssertEqual(PreviewLimitNotice.recovery(for: .previewLimitBeyondApp, followAvailable: false, isBeyondAppLimit: true), .revealInFinder)
    }

    // MARK: - Q8-07: Feedback delivery fallback preserves same-kind original notice on dismissal

    func testQ8_07_FeedbackFallbackPreservesOriginalRecoveryNoticeWhenDismissed() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        let incident = ErrorFeedback.capture(.fileRead)
        var recovered = false
        let original = IncidentNotice.attach(
            to: container,
            incident: incident,
            recoveryTitle: "Open in FluxMarkdown",
            recovery: { recovered = true },
            dismissesOnRecovery: false
        )
        XCTAssertFalse(original.isHidden)

        IncidentNotice.fallback(in: container, draft: IncidentDraft(incident))
        let notices = container.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(notices.count, 2)
        XCTAssertTrue(original.isHidden)
        let fallback = notices.last!
        XCTAssertFalse(fallback.isHidden)

        // Dismissing fallback restores the original notice with its recovery intact!
        fallback.removeFromSuperview()
        XCTAssertFalse(original.isHidden)
        XCTAssertTrue(original.superview === container)
        XCTAssertFalse(recovered)
    }

    // MARK: - Q8-08 & Q8-09: Corrupt restored ZIP is not marked ready; superseded temp prep dirs are cleaned

    func testQ8_08_And_Q8_09_CorruptRestoredZipNotReadyAndSupersededTempDirsRetired() throws {
        let incident = ErrorFeedback.capture(.renderer)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(
            document: "# Repro\nHello world",
            sample: nil,
            originalURL: nil,
            provenance: "test",
            displayName: "repro.md",
            mode: "document"
        )
        draft.includeDocument = true

        // Prepare two temporary ZIPs sequentially via IncidentDraft and retire the first.
        let url1 = try draft.prepareDocumentAttachment()
        XCTAssertTrue(draft.attachmentZipVerified)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url1.path))

        let url2 = try draft.prepareDocumentAttachment()
        IncidentDraft.retireTemporaryAttachment(at: url1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url1.deletingLastPathComponent().path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url2.path))

        // Persist a staged job, then corrupt its ZIP and verify restorePendingUploads clears ready state.
        let job = try FeedbackAttachmentJob.prepare(draft, zip: url2, expectedZipSHA256: draft.attachmentZipSHA256!)
        try Data("corrupt-zip".utf8).write(to: job.zip, options: .atomic)
        let restoredDraft = job.draft()
        XCTAssertFalse(restoredDraft.attachmentZipVerified, "Unverified restored draft must not claim ZIP verification before byte check")

        IncidentDraft.retireTemporaryAttachment(at: url2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url2.deletingLastPathComponent().path))
        // Persisted job ZIP under jobs/ must NOT be touched by retireTemporaryAttachment.
        XCTAssertTrue(FileManager.default.fileExists(atPath: job.zip.path))
    }

    // MARK: - Q8-10 / H8-16, Q8-11, Q8-12: FeedbackFollowUpState conflict resolution, unlinked relink, edited replies

    func testQ8_10_ConditionalConflictResolutionNeverSelectsOppositeIssueAfterConcurrentSwap() throws {
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let issue10 = FeedbackIssue(number: 10, title: "Ten", body: "", author: "u", createdAt: t0)
        let issue20 = FeedbackIssue(number: 20, title: "Twenty", body: "", author: "u", createdAt: t0)

        // Initial shared state: primary #10, conflict #20.
        var base = FeedbackFollowUpState()
        base.register(incident: id, date: t0)
        try base.associate(incident: id, candidates: [issue10], manual: true)
        var other = FeedbackFollowUpState()
        other.register(incident: id, date: t0)
        try other.associate(incident: id, candidates: [issue20], manual: true)
        other.mergeRecoveredDiskHistory(base) // primary = #10, conflict = #20

        // Case 1 (Q8-10): Disk has an UNRESOLVED swapped conflict pair (primary = #20, conflicting = #10).
        // Conditional resolution with explicit chosen=#10 honors #10 instead of blindly keeping disk primary #20!
        var diskWith20 = FeedbackFollowUpState()
        diskWith20.register(incident: id, date: t0)
        try diskWith20.associate(incident: id, candidates: [issue20], manual: true)
        var swappedUnresolvedDisk = base
        swappedUnresolvedDisk.mergeRecoveredDiskHistory(diskWith20) // base (#10) merged onto disk (#20) -> primary=#20, conflict=#10
        XCTAssertEqual(swappedUnresolvedDisk.reports.first?.issue?.number, 20)
        XCTAssertEqual(swappedUnresolvedDisk.reports.first?.conflictingIssue?.number, 10)

        var sessionA = other
        let resolutionA = try XCTUnwrap(try sessionA.resolveIssueConflict(incident: id, adoptConflicting: false))
        XCTAssertEqual(resolutionA.chosenIssueNumber, 10)

        var merged = swappedUnresolvedDisk
        try merged.mergeAtomicDelta(
            from: sessionA,
            loadedFromDisk: [id],
            untracked: [],
            conflictResolutions: [id: resolutionA]
        )
        XCTAssertEqual(merged.reports.first?.issue?.number, 10)
        XCTAssertNil(merged.reports.first?.conflictingIssue)

        // Case 2 (Q9-01): If Session B already RESOLVED and saved #20 (conflictingIssue == nil),
        // stale Session A choosing #10 must be rejected with conflictChanged instead of overwriting #20!
        var diskAfterB = other
        _ = try diskAfterB.resolveIssueConflict(incident: id, adoptConflicting: true)
        XCTAssertEqual(diskAfterB.reports.first?.issue?.number, 20)
        XCTAssertNil(diskAfterB.reports.first?.conflictingIssue)

        var rejectedMerge = diskAfterB
        XCTAssertThrowsError(try rejectedMerge.mergeAtomicDelta(
            from: sessionA,
            loadedFromDisk: [id],
            untracked: [],
            conflictResolutions: [id: resolutionA]
        )) { error in
            guard case FeedbackStateError.conflictChanged = error else {
                XCTFail("Expected conflictChanged, got \(error)")
                return
            }
        }
    }

    func testQ8_11_LinkingNewIssueClearsObsoleteUnlinkedConflictAcrossAtomicSave() throws {
        let id1 = UUID()
        let id2 = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let issue10 = FeedbackIssue(number: 10, title: "Ten", body: "", author: "u", createdAt: t0)
        let issue30 = FeedbackIssue(number: 30, title: "Thirty", body: "", author: "u", createdAt: t0)

        var disk = FeedbackFollowUpState()
        disk.register(incident: id1, date: t0)
        try disk.associate(incident: id1, candidates: [issue10], manual: true)

        var session = FeedbackFollowUpState()
        session.register(incident: id2, date: t0)
        try session.associate(incident: id2, candidates: [issue10], manual: true)
        session.mergeRecoveredDiskHistory(disk) // id2 now has issue == nil, conflictingIssue == #10
        disk = session
        XCTAssertEqual(disk.reports.first(where: { $0.incident == id2 })?.conflictingIssue?.number, 10)

        // Link id2 to unused #30 and persist with clearedUnlinkedConflicts = [id2: 10].
        try session.associate(incident: id2, candidates: [issue30], manual: true)
        var persisted = disk
        try persisted.mergeAtomicDelta(
            from: session,
            loadedFromDisk: [id1, id2],
            untracked: [],
            conflictResolutions: [:],
            clearedUnlinkedConflicts: [id2: 10]
        )
        let saved = try XCTUnwrap(persisted.reports.first(where: { $0.incident == id2 }))
        XCTAssertEqual(saved.issue?.number, 30)
        XCTAssertNil(saved.conflictingIssue, "Obsolete unlinked conflict #10 must not return after linking #30")
    }

    func testQ8_12_EditedUnreadReplyUpdatesDisplayedBodyWithoutDuplicatingReminder() throws {
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        let issue = FeedbackIssue(number: 50, title: "Bug", body: "", author: "reporter", createdAt: t0)

        var state = FeedbackFollowUpState()
        state.register(incident: id, date: t0)
        try state.associate(incident: id, candidates: [issue], manual: true)

        state.merge(number: 50, replies: [FeedbackReply(id: 9001, author: "maintainer", body: "Use option A", createdAt: t1, updatedAt: t1)])
        XCTAssertEqual(state.unread.count, 1)
        XCTAssertEqual(state.unread.first?.reply.body, "Use option A")

        // Same reply ID edited (even with same createdAt / nil updatedAt on refresh, or newer updatedAt).
        state.merge(number: 50, replies: [FeedbackReply(id: 9001, author: "maintainer", body: "Use option B", createdAt: t1, updatedAt: t2)])
        XCTAssertEqual(state.unread.count, 1)
        XCTAssertEqual(state.unread.first?.reply.body, "Use option B")
    }

    // MARK: - Q8-14: First-use telemetry disclosure defers while recovery notice occupies bottom edge

    private final class Q8BlockedTelemetryProtocol: URLProtocol {
        static let lock = NSLock()
        static var interceptedCount = 0
        static func reset() { lock.lock(); interceptedCount = 0; lock.unlock() }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lock.lock(); Self.interceptedCount += 1; Self.lock.unlock()
            let resp = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    func testQ8_14_TelemetryDisclosureDefersWhileIncidentNoticeVisible() {
        Q8BlockedTelemetryProtocol.reset()
        let dir = iso.rootDirectory.appendingPathComponent("telemetry-q814", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Q8BlockedTelemetryProtocol.self]
        let telemetry = UsageTelemetry(directory: dir, configuration: config)
        defer {
            telemetry.setEnabled(false)
            telemetry.drainQueueForTesting()
            Q8BlockedTelemetryProtocol.reset()
        }
        XCTAssertTrue(telemetry.setEnabled(true))

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let notice = IncidentNotice.attach(to: host, incident: ErrorFeedback.capture(.previewLimit))
        XCTAssertTrue(IncidentNotice.hasVisibleNotice(in: host))

        let session = UsageTelemetrySession(source: "quicklook", telemetry: telemetry)
        defer { session.stop() }
        session.attach(host, document: iso.rootDirectory.appendingPathComponent("a.md"))
        session.setHostVisible(true)
        session.rendered()

        // While notice is visible, telemetry must NOT mount an overlapping disclosure banner or mark disclosed yet.
        XCTAssertEqual(host.subviews.filter { $0 is NSStackView }.count, 0)
        XCTAssertEqual(telemetry.readSnapshot()?.disclosed, false)

        // Dismissing the incident notice triggers deferred disclosure cleanly without overlap.
        notice.removeFromSuperview()
        XCTAssertEqual(host.subviews.filter { $0 is NSStackView }.count, 1)
        XCTAssertTrue(waitUntil { telemetry.readSnapshot()?.disclosed == true })
    }

    // MARK: - Q8-15 / H8-31: Obsolete post-update open error suppressed after opening another document

    func testQ8_15_SupersededPostUpdateRestorationErrorSuppressedAfterAsyncClassification() {
        let oldFile = iso.rootDirectory.appendingPathComponent("old.md")
        try? "# Old".write(to: oldFile, atomically: true, encoding: .utf8)
        let newFile = iso.rootDirectory.appendingPathComponent("new.md")
        try? "# New".write(to: newFile, atomically: true, encoding: .utf8)

        let manager = UpdateRestorationManager(store: iso.defaults)
        manager.saveLastOpenedFile(url: oldFile)
        manager.markUpdatePending()

        var presentedCount = 0
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in
            presentedCount += 1
        }

        final class FailingDocOpener: DocumentOpening {
            var onOpen: ((URL, @escaping (NSDocument?, Bool, Error?) -> Void) -> Void)?
            func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
                onOpen?(url, completionHandler)
            }
            func openDocument(_ sender: Any?) {}
        }

        let opener = FailingDocOpener()
        let openReached = expectation(description: "open called")
        opener.onOpen = { url, completion in
            openReached.fulfill()
            // Simulate user opening another document BEFORE the error callback completes!
            manager.saveLastOpenedFile(url: newFile)
            completion(nil, false, CocoaError(.fileReadNoPermission))
        }

        manager.restoreLastOpenedFile(controller: opener, delay: 0.0)
        wait(for: [openReached], timeout: 5.0)
        // Drain async classification on main queue.
        _ = waitUntil(timeout: 0.5) { false }
        XCTAssertEqual(presentedCount, 0, "Stale post-update error must not present after another document opened")
    }

    // MARK: - H8-22, H8-23, H8-28, H8-30: Shared core hardening

    func testH8_22_ExplicitTurnOffRecoversFromMalformedUsageCounters() throws {
        let dir = iso.rootDirectory.appendingPathComponent("telemetry-corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{not valid json".utf8).write(to: dir.appendingPathComponent("counters.json"))

        let telemetry = UsageTelemetry(directory: dir)
        XCTAssertEqual(telemetry.availabilityState, .unavailable)
        XCTAssertTrue(telemetry.setEnabled(false), "Explicit Turn Off must recover from corrupt counters.json")
        XCTAssertEqual(telemetry.availabilityState, .disabled)
    }

    func testH8_23_UnreadableSettingsHistoryIsNotOverwrittenByStartupWrites() throws {
        let historyFile = iso.rootDirectory.appendingPathComponent("settings-history.json")
        let futureSchema = Data("{\"schemaVersion\":99,\"events\":[],\"startups\":[],\"knownSettings\":{}}".utf8)
        try futureSchema.write(to: historyFile)

        let store = SettingsHistoryStore(fileURL: historyFile, appVersion: "1.66.973")
        XCTAssertEqual(store.snapshot().warning, "history-unavailable-or-incomplete")

        store.startSession(settings: ["uiLanguage": "en"], environment: ["appVersion": "1.66.973"])
        store.flush()
        // Original future-schema file must remain untouched until explicit Clear.
        XCTAssertEqual(try Data(contentsOf: historyFile), futureSchema)

        XCTAssertTrue(store.clear(settings: ["uiLanguage": "en"]))
        XCTAssertNotEqual(try Data(contentsOf: historyFile), futureSchema)
    }

    func testH8_28_CanonicalPickerLanguageMapsZhHansToZh() {
        XCTAssertEqual(AppearancePreference.canonicalPickerLanguage("zh-Hans"), "zh")
        XCTAssertEqual(AppearancePreference.canonicalPickerLanguage("zh"), "zh")
        XCTAssertEqual(AppearancePreference.canonicalPickerLanguage("en"), "en")
        XCTAssertEqual(AppearancePreference.canonicalPickerLanguage("invalid"), "system")
    }

    func testH8_30_HasReviewableIncidentTracksClearAndCapture() {
        ErrorFeedback.clearHistory()
        XCTAssertFalse(ErrorFeedback.hasReviewableIncident)
        _ = ErrorFeedback.capture(.renderer, phase: .started)
        XCTAssertFalse(ErrorFeedback.hasReviewableIncident, "Started-only events are not reviewable failures")
        _ = ErrorFeedback.capture(.renderer, phase: .failed)
        XCTAssertTrue(ErrorFeedback.hasReviewableIncident)
        ErrorFeedback.clearHistory()
        XCTAssertFalse(ErrorFeedback.hasReviewableIncident)
    }
}
