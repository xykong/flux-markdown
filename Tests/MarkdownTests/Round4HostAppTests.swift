import AppKit
import SwiftUI
import WebKit
import XCTest

private final class R4HostAttachmentProtocol: URLProtocol {
    static let lock = NSLock()
    static var events: [String] = []
    static var postCount = 0
    static var deleteCount = 0
    static var uploadGate: DispatchSemaphore?
    static var uploadEntered: XCTestExpectation?
    static var uploadedReceipt: FeedbackAttachmentReceipt?

    static func reset() {
        lock.lock()
        events = []
        postCount = 0
        deleteCount = 0
        uploadGate = nil
        uploadEntered = nil
        uploadedReceipt = nil
        lock.unlock()
    }

    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self.events.append("\(method) \(path)")
        if method == "POST" { Self.postCount += 1 }
        if method == "DELETE" { Self.deleteCount += 1 }
        let gate = Self.uploadGate
        let entered = Self.uploadEntered
        let receipt = Self.uploadedReceipt
        Self.lock.unlock()

        if method == "POST" {
            let url = request.url!
            let uploadBody: Data = {
                if let direct = request.httpBody { return direct }
                guard let stream = request.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    data.append(buf, count: n)
                }
                return data
            }()
            DispatchQueue.global(qos: .userInitiated).async {
                entered?.fulfill()
                if let gate {
                    _ = gate.wait(timeout: .now() + 5)
                }
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let r = receipt ?? FeedbackAttachmentReceipt(
                    id: String(repeating: "1", count: 64),
                    url: nil,
                    size: uploadBody.count,
                    sha256: FeedbackAttachmentClient.digest(uploadBody),
                    delete_token: String(repeating: "2", count: 64),
                    expires_at: Int(Date().addingTimeInterval(86400).timeIntervalSince1970),
                    visibility: "private"
                )
                let body = (try? JSONEncoder().encode(r)) ?? Data()
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        }

        let status = (method == "DELETE") ? 204 : 404
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

final class Round4HostAppTests: XCTestCase {
    private var iso: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Full isolation guard prevents ErrorFeedback.capture and preference saves from touching
        // real user preferences or live attachment directories (B9-05).
        iso = try TestEnvironmentIsolationGuard(label: "r4-host")
    }

    override func tearDownWithError() throws {
        ErrorFeedback.supplementProvider = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        R4HostAttachmentProtocol.reset()
        iso?.tearDown()
        iso = nil
        try super.tearDownWithError()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("r4-host-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeIsolatedClient() -> FeedbackAttachmentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R4HostAttachmentProtocol.self]
        return FeedbackAttachmentClient(configuration: config)
    }

    // MARK: - H01: Description edit preserves resource digests & stops when on-disk resource bytes change

    @MainActor
    func testH01DescriptionEditStillDetectsChangedResourceBytesAndStopsWithZeroPOSTs() async throws {
        let dir = try makeTempDir("h01-desc-edit")
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("jobs", isDirectory: true)
        R4HostAttachmentProtocol.reset()

        let img = dir.appendingPathComponent("diagram.png")
        try Data("v1-reviewed-image-bytes".utf8).write(to: img)
        let docURL = dir.appendingPathComponent("doc.md")

        let draft = IncidentDraft(ErrorIncident(kind: .images, source: .app))
        draft.includeDiagnostics = true
        draft.materialContext = FeedbackMaterialContext(
            document: "![d](diagram.png)\n",
            sample: nil,
            originalURL: docURL,
            provenance: "test",
            displayName: "doc.md"
        )
        draft.attachmentResources = [img]

        let controller = IncidentReportWindow(draft: draft)
        defer { controller.window?.close() }
        controller.attachmentClient = { self.makeIsolatedClient() }

        // Wait for initial ZIP review preparation.
        let deadline1 = Date().addingTimeInterval(4)
        while Date() < deadline1 && (draft.attachmentURL == nil || !controller.isRevealEnabledForTesting) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let initialSHA = try XCTUnwrap(draft.attachmentZipSHA256)
        XCTAssertTrue(controller.isRevealEnabledForTesting)

        // Trigger a real NSTextView textDidChange -> clears stale reveal target while keeping resource digests.
        controller.notesTextForTesting = "Edited description after inspecting image"
        controller.textDidChange(Notification(name: NSText.didChangeNotification))
        XCTAssertFalse(controller.isRevealEnabledForTesting, "Stale reveal target must be cleared after description edit")
        XCTAssertNil(draft.attachmentURL)

        // Now mutate the referenced image file on disk BEFORE clicking Continue.
        try Data("v2-MUTATED-ON-DISK-SECRET".utf8).write(to: img)

        // Clicking Continue rebuilds the ZIP, detects changed resource digest, and STOPS with ZERO POSTs!
        controller.clickSubmitForTesting()
        let deadline2 = Date().addingTimeInterval(4)
        while Date() < deadline2 && draft.attachmentZipSHA256 == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(R4HostAttachmentProtocol.postCount, 0, "Changed resource bytes after description edit must NEVER POST without renewed confirmation")
        XCTAssertNotEqual(draft.attachmentZipSHA256, initialSHA)
        XCTAssertTrue(controller.statusTextForTesting.contains(ErrorFeedback.text("Referenced files changed since review. Review the updated attachment before continuing.")))
    }

    // MARK: - H02: Explicit diagnostics opt-out in materials window survives newer review-panel notes

    @MainActor
    func testH02ExplicitDiagnosticsOptOutInMaterialsWindowSurvivesNewerReviewNotes() throws {
        let general = GeneralFeedbackDraftStore()
        general.notes = "initial general notes"
        general.diagnostics = "SECRET-DIAG-MARKER"
        general.includeDiagnostics = true

        // 1. First handoff with diagnostics ON.
        let mat1 = FeedbackMaterialWindow(general.makeMaterialDraft())
        defer { mat1.window?.close() }
        mat1.setEditorTextForTesting("# First sample")
        mat1.reportHandler = { ErrorFeedback.showDraft($0, bringForward: false) }
        mat1.openPage()

        let reviewWindow = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: general.trackingIncident.id))
        defer { reviewWindow.window?.close() }
        // Edit ONLY notes in the review panel (bumps textEditRevision to 1, NOT diagnosticsEditRevision).
        reviewWindow.notesTextForTesting = "newer review notes"
        reviewWindow.textDidChange(Notification(name: NSText.didChangeNotification))
        XCTAssertTrue(reviewWindow.draft.includeDiagnostics)

        // 2. Second handoff from an independent materials window with diagnostics explicitly turned OFF!
        let mat2 = FeedbackMaterialWindow(general.makeMaterialDraft())
        defer { mat2.window?.close() }
        mat2.setEditorTextForTesting("# Second sample")
        mat2.setIncludeDiagnosticsForTesting(false)
        mat2.reportHandler = { ErrorFeedback.report($0, review: true, collectSupplement: false, bringForward: false) }
        mat2.openPage()

        XCTAssertEqual(reviewWindow.draft.notes, "newer review notes", "Newer review notes must be preserved")
        XCTAssertFalse(reviewWindow.draft.includeDiagnostics, "Explicit diagnostics opt-out from materials window must be honored")
        XCTAssertFalse(reviewWindow.includeDiagnosticsStateForTesting)

        let url = reviewWindow.draft.incident.feedbackURL(
            includeDiagnostics: reviewWindow.draft.includeDiagnostics,
            notes: reviewWindow.draft.notes,
            customDiagnostics: reviewWindow.draft.customDiagnostics
        )
        let body = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertFalse(body.contains("SECRET-DIAG-MARKER"), "Excluded diagnostics must not leak into GitHub prefill URL")

        // 3. Reverse direction: opt-out in review window is NOT overridden by a later materials handoff that didn't touch diagnostics.
        let mat3 = FeedbackMaterialWindow(general.makeMaterialDraft())
        defer { mat3.window?.close() }
        mat3.setEditorTextForTesting("# Third sample")
        mat3.reportHandler = { ErrorFeedback.report($0, review: true, collectSupplement: false, bringForward: false) }
        mat3.openPage()
        XCTAssertFalse(reviewWindow.draft.includeDiagnostics, "Unmodified materials draft must not re-enable diagnostics after opt-out")
    }

    // MARK: - H03: Delete completing during suspended verification prevents restaging & upload

    @MainActor
    func testH03DeleteDuringSuspendedVerificationPreventsRestagingAndUpload() async throws {
        let dir = try makeTempDir("h03-delete-verify-race")
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("jobs", isDirectory: true)
        R4HostAttachmentProtocol.reset()

        let docURL = dir.appendingPathComponent("doc.md")
        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        draft.materialContext = FeedbackMaterialContext(
            document: "# Sensitive\n",
            sample: nil,
            originalURL: docURL,
            provenance: "test",
            displayName: "doc.md"
        )
        let controller = IncidentReportWindow(draft: draft)
        defer { controller.window?.close() }
        controller.attachmentClient = { self.makeIsolatedClient() }
        var formOpens = 0
        controller.openFeedback = { _ in formOpens += 1 }

        // Wait for initial preparation.
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline && !controller.isRevealEnabledForTesting {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        // Stage a persisted local draft job so Delete has a journal to remove.
        let zipURL = try XCTUnwrap(draft.attachmentURL)
        _ = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: try XCTUnwrap(draft.attachmentZipSHA256))

        // Pause resource verification in background, then trigger Delete to completion BEFORE releasing verification!
        let verifyPaused = expectation(description: "verification paused")
        let verifyMainCompleted = expectation(description: "resumed verification terminal main path completed")
        let releaseVerify = DispatchSemaphore(value: 0)
        controller.beforeVerifyCompleteForTesting = {
            verifyPaused.fulfill()
            XCTAssertEqual(releaseVerify.wait(timeout: .now() + 5), .success)
        }
        controller.onVerifyMainPathCompletedForTesting = {
            verifyMainCompleted.fulfill()
        }

        controller.clickSubmitForTesting()
        await fulfillment(of: [verifyPaused], timeout: 5)

        // Delete completes while verification is paused!
        controller.clickDeleteForTesting()
        let delDeadline = Date().addingTimeInterval(4)
        while Date() < delDeadline && (try? FeedbackAttachmentJob.loadMetadataIfPresent(draft.incident.id)) != nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(try FeedbackAttachmentJob.loadMetadataIfPresent(draft.incident.id))

        // B12-51: Release paused verification and deterministically await its terminal MainActor continuation!
        releaseVerify.signal()
        await fulfillment(of: [verifyMainCompleted], timeout: 5)

        XCTAssertNil(try FeedbackAttachmentJob.loadMetadataIfPresent(draft.incident.id), "Stale verification must NOT recreate a deleted journal")
        XCTAssertEqual(R4HostAttachmentProtocol.postCount, 0)
        XCTAssertEqual(formOpens, 0)
    }

    // MARK: - H05: Stale My Feedback row Delete passes expectedKey and never deletes a replacement job

    @MainActor
    func testH05StaleFollowUpRowDeleteNeverDeletesReplacementJob() async throws {
        let dir = try makeTempDir("h05-expected-key")
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("jobs", isDirectory: true)
        R4HostAttachmentProtocol.reset()

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draftA = IncidentDraft(incident)
        draftA.materialContext = FeedbackMaterialContext(document: "# Job A\n", sample: nil, originalURL: nil, provenance: "test", displayName: "a.md")
        let zipA = try draftA.prepareDocumentAttachment()
        let jobA = try FeedbackAttachmentJob.prepare(draftA, zip: zipA, expectedZipSHA256: try XCTUnwrap(draftA.attachmentZipSHA256))

        // Replace job A on disk with job B under the same incident UUID.
        try FileManager.default.removeItem(at: jobA.folder)
        let draftB = IncidentDraft(incident)
        draftB.materialContext = FeedbackMaterialContext(document: "# Job B\n", sample: nil, originalURL: nil, provenance: "test", displayName: "b.md")
        let zipB = try draftB.prepareDocumentAttachment()
        let jobB = try FeedbackAttachmentJob.prepare(draftB, zip: zipB, expectedZipSHA256: try XCTUnwrap(draftB.attachmentZipSHA256))
        XCTAssertNotEqual(jobA.key, jobB.key)

        let suite = "Round4HostAppTests.h05.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mockConfig = URLSessionConfiguration.ephemeral
        mockConfig.protocolClasses = [R4HostAttachmentProtocol.self]
        let mockSession = URLSession(configuration: mockConfig)
        defer { mockSession.invalidateAndCancel() }
        let controller = FeedbackFollowUpController(file: dir.appendingPathComponent("fu.json"), session: mockSession, defaults: defaults)
        controller.attachmentClientProvider = { self.makeIsolatedClient() }
        controller.deleteAttachmentJob(jobA)
        try await Task.sleep(nanoseconds: 150_000_000)

        // Job B MUST remain intact!
        let surviving = try FeedbackAttachmentJob.loadMetadata(incident.id)
        XCTAssertEqual(surviving.key, jobB.key, "Stale My Feedback row for key A must NOT delete replacement job B")
    }

    // MARK: - H08: Materials handoff during upload queues atomically & supplement callback preserves materialChanged

    @MainActor
    func testH08HandoffDuringUploadAndSupplementCallbackRefreshDisplayedRevision() async throws {
        let dir = try makeTempDir("h08-handoff-overlap")
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("jobs", isDirectory: true)
        R4HostAttachmentProtocol.reset()

        let incident = ErrorIncident(kind: .images, source: .app)
        let draftA = IncidentDraft(incident)
        draftA.materialContext = FeedbackMaterialContext(document: "# File A\n", sample: nil, originalURL: nil, provenance: "test", displayName: "a.md")
        draftA.materialRevision = 1

        ErrorFeedback.showDraft(draftA, bringForward: false)
        let panel = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        defer { panel.window?.close() }
        panel.attachmentClient = { self.makeIsolatedClient() }
        panel.openFeedback = { _ in }

        let readyDeadline = Date().addingTimeInterval(4)
        while Date() < readyDeadline && !panel.isRevealEnabledForTesting {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // Hold upload of File A in-flight while handing off File B!
        let uploadEntered = expectation(description: "upload A in flight")
        let releaseUpload = DispatchSemaphore(value: 0)
        R4HostAttachmentProtocol.uploadEntered = uploadEntered
        R4HostAttachmentProtocol.uploadGate = releaseUpload

        panel.clickSubmitForTesting()
        await fulfillment(of: [uploadEntered], timeout: 5)

        let draftB = IncidentDraft(incident)
        draftB.materialContext = FeedbackMaterialContext(document: "# File B\n", sample: nil, originalURL: nil, provenance: "test", displayName: "b.md")
        draftB.materialRevision = 2
        draftB.explicitMaterialSelection = true
        ErrorFeedback.showDraft(draftB, bringForward: false)

        // Release upload A -> panel's defer MUST flush the queued refresh so File B is displayed and prepared!
        releaseUpload.signal()
        let bDeadline = Date().addingTimeInterval(4)
        while Date() < bDeadline && !panel.attachmentInfoTextForTesting.contains("b.md") {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(panel.attachmentInfoTextForTesting.contains("b.md"), "Queued handoff B must apply atomically when upload A finishes: \(panel.attachmentInfoTextForTesting)")

        // Part 2: supplementProvider callback preserves materialChanged (`forceInvalidateConsent`)!
        let supplementFinished = expectation(description: "supplement callback ran")
        ErrorFeedback.supplementProvider = { inc, done in
            DispatchQueue.global().async {
                done(inc)
                supplementFinished.fulfill()
            }
        }
        let draftC = IncidentDraft(incident)
        draftC.materialContext = FeedbackMaterialContext(document: "# File C\n", sample: nil, originalURL: nil, provenance: "test", displayName: "c.md")
        draftC.materialRevision = 3
        draftC.explicitMaterialSelection = true
        ErrorFeedback.report(draftC, review: true, collectSupplement: true, bringForward: false)
        await fulfillment(of: [supplementFinished], timeout: 5)

        let cDeadline = Date().addingTimeInterval(4)
        while Date() < cDeadline && !panel.attachmentInfoTextForTesting.contains("c.md") {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(panel.attachmentInfoTextForTesting.contains("c.md"), "materialChanged must survive async supplementProvider round-trip")
    }

    // MARK: - H09: Pasting a smaller sample after failed document replacement works & keeps previous doc restorable

    @MainActor
    func testH09PastingSampleAfterFailedReplacementEnablesActionsAndPreservesRestore() throws {
        let dir = try makeTempDir("h09-paste-recovery")
        let validURL = dir.appendingPathComponent("edited.md")
        try "# Original Doc".write(to: validURL, atomically: true, encoding: .utf8)
        let missingURL = dir.appendingPathComponent("missing.md")

        let mat = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app)))
        defer { mat.window?.close() }
        let probeDeadline = Date().addingTimeInterval(2.0)
        while !mat.hasCompletedInitialSpillProbeForTesting && Date() < probeDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        var handoffs: [IncidentDraft] = []
        mat.reportHandler = { handoffs.append($0) }

        mat.applyChosenDocument(validURL)
        mat.setEditorTextForTesting("# Original Doc with edits")
        // Replace with unreadable file -> fails, clears active document, stores previous edited doc.
        mat.applyChosenDocument(missingURL)
        XCTAssertFalse(mat.isSaveEnabledForTesting)
        XCTAssertFalse(mat.isOpenPageEnabledForTesting)
        XCTAssertTrue(mat.canRestorePreviousDocumentForTesting)

        // Follow the displayed instruction and paste a smaller sample into the blank field!
        mat.setEditorTextForTesting("# Smaller pasted sample")
        XCTAssertTrue(mat.isSaveEnabledForTesting, "Pasting a sample after failed replacement must enable Save ZIP")
        XCTAssertTrue(mat.isOpenPageEnabledForTesting, "Pasting a sample after failed replacement must enable Open Feedback Page")
        XCTAssertTrue(mat.canRestorePreviousDocumentForTesting, "Previous edited document must remain restorable after pasting sample")

        mat.openPage()
        XCTAssertEqual(handoffs.last?.materialContext?.document, "# Smaller pasted sample")
        XCTAssertEqual(handoffs.last?.materialContext?.mode, "sample")

        // Restoring previous document brings back the edited document intact!
        mat.restorePreviousDocument()
        mat.openPage()
        XCTAssertEqual(handoffs.last?.materialContext?.document, "# Original Doc with edits")
        XCTAssertEqual(handoffs.last?.materialContext?.mode, "document")
    }

    // MARK: - H10: Inline Save fallback evaluates latest draft.report lazily & refreshes selectable text

    @MainActor
    func testH10InlineSaveFallbackEvaluatesLatestDraftAndRefreshesSelectableText() async throws {
        let dir = try makeTempDir("h10-inline-save")
        let saveURL = dir.appendingPathComponent("saved-report.txt")

        let draft = IncidentDraft(ErrorIncident(kind: .general, source: .app))
        draft.notes = "initial note"
        draft.customDiagnostics = "SECRET-TOKEN-123"
        draft.includeDiagnostics = true

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        IncidentNotice.copyReportWriter = { _ in false }
        IncidentNotice.saveReportDestinationProvider = { saveURL }
        IncidentNotice.fallback(in: container, draft: draft)

        let copyBtn = try XCTUnwrap(findButton(in: container, titled: ErrorFeedback.text("Copy Report")))
        copyBtn.performClick(nil)

        let textView = try XCTUnwrap(findTextView(in: container))
        XCTAssertTrue(textView.string.contains("SECRET-TOKEN-123"))

        // User edits draft & excludes diagnostics, then clicks Copy again (rejected) and Save Report…
        draft.includeDiagnostics = false
        draft.notes = "redacted note"
        copyBtn.performClick(nil)
        XCTAssertFalse(textView.string.contains("SECRET-TOKEN-123"), "Repeated failed Copy must refresh existing selectable NSTextView")
        XCTAssertTrue(textView.string.contains("redacted note"))

        let saveBtn = try XCTUnwrap(findButton(in: container, titled: ErrorFeedback.text("Save Report…")))
        saveBtn.performClick(nil)

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && !FileManager.default.fileExists(atPath: saveURL.path) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let savedText = try String(contentsOf: saveURL, encoding: .utf8)
        XCTAssertFalse(savedText.contains("SECRET-TOKEN-123"), "Save Report must evaluate latest draft.report lazily")
        XCTAssertTrue(savedText.contains("redacted note"))
    }

    // MARK: - H11, H12, H13, H16: Export gate, read-generation reload retirement, monitor revision separation & access-failure dedup

    func testH11ExportGateRejectsDeferredRenderAfterPDFExport() {
        XCTAssertFalse(RenderExecutionPolicy.canExportCommittedRender(
            isWebViewLoaded: true,
            renderingPositionContent: false,
            hasPendingRenderRequest: false,
            requestedNativeGeneration: 3,
            lastCommittedNativeGeneration: 3,
            isFileReadInFlight: false,
            hasPendingReloadWhileReading: false,
            hasDeferredRenderAfterPDFExport: true
        ))
    }

    func testH12OlderDiskReloadDoesNotRetireNewerFailedReloadNotice() {
        let olderRetired = RenderExecutionPolicy.retiredNoticeKindsOnRenderCommit(
            isDiskReload: true,
            readGeneration: 1,
            latestReadGeneration: 2
        )
        XCTAssertFalse(olderRetired.contains(.reload), "Older reload A (gen 1) must NOT retire newer failed reload B (gen 2)'s notice")

        let latestRetired = RenderExecutionPolicy.retiredNoticeKindsOnRenderCommit(
            isDiskReload: true,
            readGeneration: 2,
            latestReadGeneration: 2
        )
        XCTAssertTrue(latestRetired.contains(.reload), "Latest successful disk reload must retire .reload notice")
    }

    func testH13HostFileMonitorKeepsObservedRevisionSeparateFromDisplayedRevision() throws {
        let dir = try makeTempDir("h13-monitor-rev")
        let file = dir.appendingPathComponent("note.md")
        try Data("# V2 on disk\n".utf8).write(to: file)
        let revB = try XCTUnwrap(BoundedFileReader.revision(at: file))

        let monitor = HostFileMonitor(
            revisionProvider: { _ in revB },
            openDescriptor: { _ in -1 },
            closeDescriptor: { _ in }
        )
        let started = expectation(description: "monitor started")
        var observedInitial: BoundedFileReader.FileRevisionSnapshot?
        monitor.start(
            url: file,
            pollingInterval: 60,
            isStillActive: { true },
            onInitialRevision: { rev in
                observedInitial = rev
                started.fulfill()
            },
            onPollRevision: { _ in },
            onWriteEvent: {},
            onRenameOrDelete: {}
        )
        wait(for: [started], timeout: 3)
        monitor.stop()

        XCTAssertEqual(observedInitial, revB)
        XCTAssertEqual(monitor.lastObservedDiskRevision, revB)
        XCTAssertNil(monitor.lastKnownRevision, "Initial stat B must NOT be marked already displayed before an actual read confirms it")
    }

    func testH16AccessFailureTrackerDeduplicatesRepeatedDeniedOpensAndRecoversOnSuccess() throws {
        let dir = try makeTempDir("h16-tracker")
        let file = dir.appendingPathComponent("a.md")
        try Data("# A".utf8).write(to: file)
        var tracker = HostAccessFailureTracker()
        let rev = try XCTUnwrap(BoundedFileReader.revision(at: file))
        let eacces = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))

        let first = tracker.shouldPresentNotice(path: file.path, error: eacces, statRevision: rev, force: false)
        XCTAssertTrue(first.shouldPresent)
        tracker.markDismissed(for: first.fingerprint)

        // Subsequent 2s poll hits same denied open -> suppressed (does NOT remount dismissed notice!).
        let second = tracker.shouldPresentNotice(path: file.path, error: eacces, statRevision: rev, force: false)
        XCTAssertFalse(second.shouldPresent)

        // Manual retry (`force: true`) presents again.
        let forced = tracker.shouldPresentNotice(path: file.path, error: eacces, statRevision: rev, force: true)
        XCTAssertTrue(forced.shouldPresent)

        // After permissions are restored and read succeeds, reset clears state cleanly.
        tracker.reset()
        XCTAssertNil(tracker.activeFailure)
    }

    // MARK: - H14: CLIExporter unified arbiter prevents timeout from exiting before commit or leaving staging

    func testH14CLIExporterUnifiedArbiterBlocksTimeoutDuringCommitAndCleansStagingBeforeExit() throws {
        let dir = try makeTempDir("h14-cli-arbiter")
        let input = dir.appendingPathComponent("in.md")
        let output = dir.appendingPathComponent("out.pdf")
        let staging1 = dir.appendingPathComponent(".flux-pdf-1.pdf")
        try Data("# Hi".utf8).write(to: input)
        try Data("pdf-bytes".utf8).write(to: staging1)

        // Case 1: Timeout wins BEFORE commit -> staging MUST already be deleted when exitHandler runs!
        var stagingExistedAtExit: Bool?
        var capturedExitCode: Int32?
        let exp1 = CLIExporter(rawInputURL: input, outputURL: output, exitHandler: { code in
            capturedExitCode = code
            stagingExistedAtExit = FileManager.default.fileExists(atPath: staging1.path)
        })
        let arbiter1 = PDFPublicationArbiter()
        exp1.attachPrintArbiterForTesting(arbiter1) {
            if arbiter1.tryCancelBeforeCommit() || arbiter1.isCancelled {
                try? FileManager.default.removeItem(at: staging1)
            }
        }
        exp1.triggerTimeoutForTesting()
        XCTAssertEqual(capturedExitCode, 1)
        XCTAssertEqual(stagingExistedAtExit, false, "Timeout MUST finish staging cleanup BEFORE invoking exitHandler")
        XCTAssertTrue(arbiter1.isCancelled)

        // Case 2: Runner already claimed `.committing` -> timeout MUST yield (zero premature exit(1))!
        var exitCalledDuringCommit = false
        let exp2 = CLIExporter(rawInputURL: input, outputURL: output, exitHandler: { _ in
            exitCalledDuringCommit = true
        })
        let arbiter2 = PDFPublicationArbiter()
        XCTAssertTrue(arbiter2.tryBeginCommit())
        exp2.attachPrintArbiterForTesting(arbiter2) {}
        exp2.triggerTimeoutForTesting()
        XCTAssertFalse(exitCalledDuringCommit, "Timeout must yield once shared arbiter has entered .committing")
    }

    // MARK: - H15: Failed routine preference saves surface persistent inline incident & retry without relaunch

    func testH15RoutinePreferenceWriteFailureSurfacesInlineIncidentAndClearsOnRetry() throws {
        let dir = try makeTempDir("h15-pref-save")
        let plist = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plist)
        let suite = "com.fluxmarkdown.test.r4.h15.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let pref = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false, reportSaveFailures: true)
        pref.applyLocalLanguage = { _ in }
        pref.syncDebounceInterval = 0.02

        // Make parent dir read-only so debounced save & flush fail while keeping dirty values in memory.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

        pref.baseFontSize = 20
        let debounced = expectation(description: "debounced sync fails")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { debounced.fulfill() }
        wait(for: [debounced], timeout: 2)

        XCTAssertNotNil(pref.lastSaveFailureIncident, "Failed routine save must surface persistent inline incident")
        XCTAssertEqual(pref.lastSaveFailureIncident?.stage, "preference-save")
        XCTAssertEqual(pref.baseFontSize, 20, "Dirty value must be retained for retry")

        // Restore write permissions and retry without relaunching -> commits & clears incident!
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        XCTAssertTrue(pref.retrySaveSharedPreferences())
        XCTAssertNil(pref.lastSaveFailureIncident, "Successful retry must clear inline save-failure incident")

        let reader = SharedPreferenceStore(fileURL: plist)
        XCTAssertEqual(reader.double(forKey: "baseFontSize"), 20)
    }

    // MARK: - H18: QuickLookRegistration.diagnosticSummary classifies timeout & launch-failed distinctly

    func testH18QuickLookDiagnosticSummaryPreservesTimeoutAndLaunchFailedThroughSanitization() throws {
        let dir = try makeTempDir("h18-sig-diag")
        let fakeApp = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)

        for (code, expected) in [(Int32(-15), "timeout"), (Int32(-1), "launch-failed"), (Int32(1), "invalid"), (Int32(0), "valid")] {
            let summary = QuickLookRegistration.diagnosticSummary(
                appURL: fakeApp,
                runner: { exec, _ in
                    if exec.hasSuffix("codesign") {
                        return RegistrationCommandResult(status: code, output: "")
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                },
                orderProvider: { [] },
                editorProvider: { _ in nil },
                defaultsStore: iso.defaults
            )
            XCTAssertTrue(summary.contains("- signature: \(expected)"), "Expected '- signature: \(expected)' in:\n\(summary)")
            let sanitized = IncidentQuickLookCheck.sanitize(["signature": expected])
            XCTAssertEqual(sanitized["signature"], expected, "Sanitizer must allow signature=\(expected)")
        }

        // Distinct guidance for signature-launch vs signature-timeout.
        let launchIncident = ErrorIncident(kind: .quickLook, source: .app, stage: "signature-launch")
        let timeoutIncident = ErrorIncident(kind: .quickLook, source: .app, stage: "signature-timeout")
        XCTAssertNotEqual(launchIncident.guidance, timeoutIncident.guidance)
        XCTAssertTrue(launchIncident.guidance.contains("Could not start"))
    }

    // MARK: - H19: Secondary feedback views use displayTitle & typed usage-enable/usage-disable guidance

    func testH19PreferenceIncidentsRetainMeaningInNotesReportsAndReopenedViews() {
        let prefIncident = ErrorIncident(kind: .relaunch, source: .app, stage: "preference-save")
        let prefDraft = IncidentDraft(prefIncident)
        prefDraft.prepareDefaultContent()
        XCTAssertTrue(prefDraft.notes.contains("Preference could not be saved"), "Default note must use displayTitle, not relaunch title")
        XCTAssertTrue(prefDraft.report.contains("Observed result: Preference could not be saved"))

        let enableInc = ErrorIncident(kind: .usageSettings, source: .app, stage: "usage-enable")
        let disableInc = ErrorIncident(kind: .usageSettings, source: .app, stage: "usage-disable")
        XCTAssertTrue(enableInc.isValid)
        XCTAssertTrue(disableInc.isValid)
        XCTAssertTrue(enableInc.guidance.contains("turning usage statistics on"))
        XCTAssertTrue(disableInc.guidance.contains("turning usage statistics off"))
    }

    // MARK: - H21: Superseded reading-history failure after async classification does not present modal

    func testH21SupersededReadingHistoryFailureDoesNotPresentRecoveryAfterClassification() throws {
        let dir = try makeTempDir("h21-nav")
        let doc1 = dir.appendingPathComponent("1.md")
        let doc2 = dir.appendingPathComponent("2.md")
        let doc3 = dir.appendingPathComponent("3.md")
        try Data("# 1".utf8).write(to: doc1)
        try Data("# 2".utf8).write(to: doc2)
        try Data("# 3".utf8).write(to: doc3)

        let suite = "com.fluxmarkdown.test.r4.h21.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ReadingJourneyStore(defaults: defaults)
        var presentedCount = 0
        store.presentFailureForTesting = { _, _ in presentedCount += 1 }
        store.followedLink(from: doc1, state: .initial, to: doc2)

        final class FailingOpener: DocumentOpening {
            var onFailFired: (() -> Void)?
            func openDocument(withContentsOf url: URL, display displayDocument: Bool, completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
                completionHandler(nil, false, CocoaError(.fileReadNoSuchFile))
                onFailFired?()
            }
            func openDocument(_ sender: Any?) {}
        }
        let opener = FailingOpener()
        // Immediately after openDocument invokes its failure callback (which kicks off async classification),
        // jump to doc3 so the navigation token advances before classification completes!
        opener.onFailFired = {
            store.followedLink(from: doc2, state: .initial, to: doc3)
        }
        store.navigate(-1, from: doc2, state: .initial, controller: opener)

        let waitDone = expectation(description: "async classification settles")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { waitDone.fulfill() }
        wait(for: [waitDone], timeout: 2)
        XCTAssertEqual(presentedCount, 0, "Superseded reading-history failure must not present recovery over newer document")
    }

    // MARK: - H22 & H17-38: Malformed --export-pdf invocations carry mode and print safe CLI diagnostic report

    func testH22MalformedExportPDFPrintsValidationStageAndFeedbackURL() {
        let missingArgs = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf"])
        if case .invalid(let msg, let mode) = missingArgs {
            XCTAssertEqual(mode, "--export-pdf")
            let output = CLIErrorGuidance.formatInvalidInvocation(message: msg, mode: mode)
            let lines = output.split(separator: "\n").map(String.init)
            XCTAssertTrue(output.contains("Error: \(msg)"))
            XCTAssertEqual(
                lines.first(where: { $0.hasPrefix("Stage: ") }),
                "Stage: validate-arguments",
                "CLI invalid-invocation header line must explicitly report validate-arguments"
            )
            XCTAssertTrue(
                lines.dropFirst(2).contains("Stage: validate-input"),
                "Nested diagnostic summary must retain incident stage validate-input"
            )
            XCTAssertTrue(output.contains("https://github.com/xykong/flux-markdown/issues/new"))
        } else {
            XCTFail("Expected .invalid for bare --export-pdf")
        }

        let emptyInput = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", ""])
        if case .invalid(_, let mode) = emptyInput {
            XCTAssertEqual(mode, "--export-pdf")
        } else {
            XCTFail("Expected .invalid for empty input path")
        }

        let conflicting = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "--repair-quicklook"])
        if case .invalid(_, let mode) = conflicting {
            XCTAssertEqual(mode, "--export-pdf")
        } else {
            XCTFail("Expected .invalid for conflicting mode flag")
        }
    }

    // MARK: - H23: Copy Link clears matching failure status on successful retry or dismiss

    @MainActor
    func testH23CopyLinkClearsMatchingGlobalStatusOnSuccessOrDismissWithoutErasingUnrelatedStatus() throws {
        let dir = try makeTempDir("h23-copy-link")
        let suite = "Round4HostAppTests.h23.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = FeedbackFollowUpController(
            file: dir.appendingPathComponent("fu.json"),
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )
        let replyURL = URL(string: "https://github.com/xykong/flux-markdown/issues/77#issuecomment-1")!

        XCTAssertFalse(controller.copyReplyLink(replyURL, forItemID: "r1", writer: { _ in false }))
        XCTAssertEqual(controller.status, ErrorFeedback.text("Could not copy the link. Select it below to copy manually."))

        // Successful retry clears both per-reply entry and matching global status!
        XCTAssertTrue(controller.copyReplyLink(replyURL, forItemID: "r1", writer: { _ in true }))
        XCTAssertNil(controller.failedCopyLinks["r1"])
        XCTAssertEqual(controller.status, "")

        // Dismissing also clears matching status, but never erases an unrelated status message!
        XCTAssertFalse(controller.copyReplyLink(replyURL, forItemID: "r2", writer: { _ in false }))
        controller.dismissFailedCopyLink(forItemID: "r2")
        XCTAssertEqual(controller.status, "")

        XCTAssertFalse(controller.copyReplyLink(replyURL, forItemID: "r3", writer: { _ in false }))
        // Trigger an unrelated status message (invalid manual issue link), then dismiss r3 -> unrelated status survives!
        controller.link("not-a-valid-issue-link", incident: UUID())
        let unrelatedStatus = controller.status
        XCTAssertFalse(unrelatedStatus.isEmpty)
        XCTAssertNotEqual(unrelatedStatus, ErrorFeedback.text("Could not copy the link. Select it below to copy manually."))
        controller.dismissFailedCopyLink(forItemID: "r3")
        XCTAssertEqual(controller.status, unrelatedStatus)
    }

    // MARK: - H24: Native image recovery & disclosure accessibility values localized in all 6 host tables

    func testH24ImageFolderAndDisclosureAccessibilityLocalizedInAllSixHostCatalogs() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        let requiredKeys = [
            "Choose Image Folder…",
            "Could not start the system code-signature check. Try repairing Quick Look again.",
            "collapsed",
            "expanded",
        ]
        for lang in locales {
            let path = repoRoot.appendingPathComponent("Sources/Markdown/\(lang).lproj/Localizable.strings")
            let data = try Data(contentsOf: path)
            let dict = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
            for key in requiredKeys {
                let value = try XCTUnwrap(dict[key], "Missing key '\(key)' in Sources/Markdown/\(lang).lproj/Localizable.strings")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if lang != "en" {
                    XCTAssertNotEqual(value, key, "Non-English locale '\(lang)' should translate '\(key)'")
                }
            }
        }
    }

    // MARK: - H25: Feedback URL stays within 6000-byte limit for a single 1,100-combining-mark grapheme

    func testH25FeedbackURLRespects6000ByteCapForSingleLongCombiningGrapheme() {
        let incident = ErrorIncident(kind: .general, source: .app)
        let monsterGrapheme = "a" + String(repeating: "\u{0301}", count: 1100)
        let url = incident.feedbackURL(includeDiagnostics: false, notes: monsterGrapheme)
        XCTAssertLessThanOrEqual(url.absoluteString.utf8.count, 6000, "URL must stay within 6000 UTF-8 bytes even for 1100 combining marks")
        let body = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertTrue(body.contains("Incident: \(incident.id.uuidString)"), "Fixed Incident header must be preserved")
    }

    // MARK: - Helpers

    private func findButton(in root: NSView, titled title: String) -> NSButton? {
        if let btn = root as? NSButton, btn.title == title { return btn }
        for sub in root.subviews {
            if let found = findButton(in: sub, titled: title) { return found }
        }
        return nil
    }

    private func findTextView(in root: NSView) -> NSTextView? {
        if let tv = root as? NSTextView { return tv }
        for sub in root.subviews {
            if let found = findTextView(in: sub) { return found }
        }
        return nil
    }
}
