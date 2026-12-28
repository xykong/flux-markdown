import XCTest
import AppKit

/// Comprehensive regression tests for Codex Astra Max 6.3 Round 3 Host App & UI findings
/// (H03, H04, H06-H08, H10-H15, H16, H19-H21, H23-H28).
final class Round3HostAppTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r3host")
    }

    override func tearDown() {
        isolation?.tearDown()
        isolation = nil
        FeedbackAttachmentJob.directoryOverride = nil
        ErrorFeedback.reportPrepared = nil
        SafePasteboard.writerOverride = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String = "r3host") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r3host-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - H03: Export blocked while reload file read is in flight or pending

    func testExportPolicyBlocksExportDuringActiveOrPendingReloadRead() {
        XCTAssertTrue(RenderExecutionPolicy.canExportCommittedRender(
            isWebViewLoaded: true,
            renderingPositionContent: false,
            hasPendingRenderRequest: false,
            requestedNativeGeneration: 2,
            lastCommittedNativeGeneration: 2,
            isFileReadInFlight: false,
            hasPendingReloadWhileReading: false
        ))
        XCTAssertFalse(RenderExecutionPolicy.canExportCommittedRender(
            isWebViewLoaded: true,
            renderingPositionContent: false,
            hasPendingRenderRequest: false,
            requestedNativeGeneration: 2,
            lastCommittedNativeGeneration: 2,
            isFileReadInFlight: true,
            hasPendingReloadWhileReading: false
        ))
        XCTAssertFalse(RenderExecutionPolicy.canExportCommittedRender(
            isWebViewLoaded: true,
            renderingPositionContent: false,
            hasPendingRenderRequest: false,
            requestedNativeGeneration: 2,
            lastCommittedNativeGeneration: 2,
            isFileReadInFlight: false,
            hasPendingReloadWhileReading: true
        ))
    }

    // MARK: - H04 / H26: Second material handoff preserves newer review-panel notes & refreshes material cleanly

    func testSecondMaterialHandoffPreservesNewerReviewNotesAndUpdatesMaterial() throws {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let initial = IncidentDraft(incident)
        initial.restoreNotes("parent text")
        initial.materialContext = FeedbackMaterialContext(document: "# First", sample: "# First", originalURL: nil, provenance: "test", displayName: "first.md")
        initial.materialRevision = 1

        ErrorFeedback.showDraft(initial, bringForward: false)
        // Drive the actual registered panel without activation and close it in cleanup (H26).
        let openPanel = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        defer { openPanel.window?.close() }
        openPanel.notesTextForTesting = "newer user edited notes"
        XCTAssertGreaterThan(initial.textEditRevision, 0)

        // Material window now sends a second handoff carrying older parent textEditRevision=0 but newer materialRevision=2.
        let secondHandoff = IncidentDraft(incident)
        secondHandoff.restoreNotes("parent text")
        secondHandoff.textEditRevision = 0
        secondHandoff.materialRevision = 2
        secondHandoff.explicitMaterialSelection = true
        secondHandoff.materialContext = FeedbackMaterialContext(document: "# Second", sample: "# Second", originalURL: nil, provenance: "test", displayName: "second.md")

        // Real ErrorFeedback.report(review: true, bringForward: false) route!
        ErrorFeedback.report(secondHandoff, review: true, collectSupplement: false, bringForward: false)

        XCTAssertEqual(initial.notes, "newer user edited notes", "Newer review notes must survive a second material handoff")
        XCTAssertEqual(initial.materialContext?.document, "# Second", "Material content must update to the newly chosen selection")
        XCTAssertEqual(initial.documentName, "second.md")
        XCTAssertNil(initial.attachmentURL, "Old ZIP URL must be invalidated on material change")
    }

    // MARK: - H06 / H26: Replacing document during ZIP preparation does not leave IncidentReportWindow stuck busy

    func testIncidentReportWindowReplacementDuringPreparationDoesNotStallBusy() throws {
        let dir = try makeTempDir("replace-prep")
        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        try String(repeating: "# Doc A line\n", count: 5000).write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B clean\n".write(to: docB, atomically: true, encoding: .utf8)

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = .captured(document: try String(contentsOf: docA), url: docA, first: nil, last: nil)
        let windowController = IncidentReportWindow(draft: draft)
        defer { windowController.window?.close() }
        // Immediately replace A with B while A's background ZIP preparation is in flight!
        windowController.applyChosenDocument(docB)

        // Bounded deadline polling stops rescheduling on success, failure, or timeout (H26).
        let settled = expectation(description: "B finishes preparing without stalling")
        let deadline = Date().addingTimeInterval(4.5)
        var done = false
        func poll() {
            guard !done else { return }
            if !windowController.isPreparingForTesting && windowController.isRevealEnabledForTesting {
                done = true
                settled.fulfill()
            } else if Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll)
            } else {
                done = true
            }
        }
        poll()
        wait(for: [settled], timeout: 5)

        XCTAssertFalse(windowController.isPreparingForTesting)
        XCTAssertEqual(draft.documentName, "b.md")
        XCTAssertNotNil(draft.attachmentURL)
    }

    // MARK: - H07 & H27: FeedbackMaterialWindow clears active doc on failed replace (with explicit restore) and clears stale ZIP status

    func testFeedbackMaterialWindowFailedReplaceClearsActiveSelectionAndAllowsRestore() throws {
        let dir = try makeTempDir("mat-replace")
        let validURL = dir.appendingPathComponent("valid.md")
        try "# Valid Doc".write(to: validURL, atomically: true, encoding: .utf8)
        let missingURL = dir.appendingPathComponent("does-not-exist.md")

        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        let material = FeedbackMaterialWindow(draft)
        let probeDeadline = Date().addingTimeInterval(2.0)
        while !material.hasCompletedInitialSpillProbeForTesting && Date() < probeDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        var handoffs: [IncidentDraft] = []
        material.reportHandler = { handoffs.append($0) }

        material.applyChosenDocument(validURL)
        XCTAssertTrue(material.isSaveEnabledForTesting)
        XCTAssertTrue(material.isOpenPageEnabledForTesting)
        XCTAssertFalse(material.canRestorePreviousDocumentForTesting)

        // Failed replacement must clear active selection and disable Save/Open while preserving explicit restore!
        material.applyChosenDocument(missingURL)
        XCTAssertFalse(material.isSaveEnabledForTesting)
        XCTAssertFalse(material.isOpenPageEnabledForTesting)
        XCTAssertTrue(material.canRestorePreviousDocumentForTesting)

        material.openPage()
        XCTAssertTrue(handoffs.isEmpty, "openPage must not hand off stale document A after failed replacement")

        // Explicit restore brings back A cleanly.
        material.restorePreviousDocument()
        XCTAssertTrue(material.isSaveEnabledForTesting)
        XCTAssertTrue(material.isOpenPageEnabledForTesting)
        XCTAssertFalse(material.canRestorePreviousDocumentForTesting)
        material.openPage()
        XCTAssertEqual(handoffs.count, 1)
        XCTAssertEqual(handoffs.first?.materialContext?.document, "# Valid Doc")

        // H27: invalidating a prepared ZIP updates stale status text cleanly.
        let zipDest = dir.appendingPathComponent("out.zip")
        let pkg = try FeedbackReproduction.prepare(source: "# Valid Doc", mode: "document", diagnostics: "", incident: draft.incident.id)
        let zipDone = expectation(description: "ZIP prepared")
        material.writePackageAsync(to: zipDest, package: pkg) { _ in zipDone.fulfill() }
        wait(for: [zipDone], timeout: 5)
        XCTAssertNotNil(material.packageURL)

        material.setEditorTextForTesting("# Edited Doc")
        XCTAssertNil(material.packageURL)
        XCTAssertTrue(material.statusTextForTesting.contains("Selection changed"), "Status must reflect invalidated ZIP: \(material.statusTextForTesting)")
        material.window?.close()
    }

    // MARK: - H08: IncidentReportWindow accurately reports pending-deletion and uncertain upload states

    func testIncidentReportWindowDistinguishesPendingDeletionFromUnsentStagedJob() throws {
        let dir = try makeTempDir("restored-status")
        FeedbackAttachmentJob.directoryOverride = dir

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: "# Pending delete", sample: nil, originalURL: nil, provenance: "test", displayName: "del.md")
        let zipURL = try draft.prepareDocumentAttachment(in: dir.appendingPathComponent("zips"))
        let staged = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: draft.attachmentZipSHA256)

        // Transition to uncertain with pending deletion confirmation.
        let updated = try FeedbackAttachmentJob.updateMetadataCAS(incident: staged.incident.id, expectedKey: staged.key) { current in
            current.uploadState = .uncertain
            current.uncertainDeletionRequestedAt = Date()
            return true
        }
        XCTAssertNotNil(updated)

        let restoredDraft = try FeedbackAttachmentJob.load(staged.incident.id).draft()
        let windowController = IncidentReportWindow(draft: restoredDraft)
        defer { windowController.window?.close() }
        // Upload submit must be disabled IMMEDIATELY even while the restored ZIP verifies off the main thread.
        XCTAssertFalse(windowController.isSubmitEnabledForTesting, "Upload submit must be disabled immediately while deletion confirmation is pending")
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && !windowController.attachmentInfoTextForTesting.contains("Deletion pending confirmation") {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(windowController.attachmentInfoTextForTesting.contains("not uploaded"), "Pending deletion must NOT be described as unsent")
        XCTAssertTrue(windowController.attachmentInfoTextForTesting.contains("Deletion pending confirmation"))
        XCTAssertFalse(windowController.isSubmitEnabledForTesting, "Upload submit must remain disabled while deletion confirmation is pending")
    }

    // MARK: - H11: BoundedFileReader.readWithRevision preserves descriptor revision on oversized error

    func testReadWithRevisionCapturesDescriptorRevisionOnOversizedFile() throws {
        let dir = try makeTempDir("oversized-rev")
        let fileURL = dir.appendingPathComponent("big.md")
        try Data(repeating: 0x41, count: 1024).write(to: fileURL)

        var capturedRev: BoundedFileReader.FileRevisionSnapshot?
        var underlyingCode: Int?
        do {
            _ = try BoundedFileReader.readWithRevision(fileURL, maxBytes: 128)
            XCTFail("Expected oversized error")
        } catch let revError as BoundedFileReader.ReadWithRevisionError {
            capturedRev = revError.capturedRevision
            underlyingCode = (revError.underlying as NSError).code
        }

        XCTAssertEqual(underlyingCode, CocoaError.fileReadTooLarge.rawValue)
        XCTAssertNotNil(capturedRev)
        XCTAssertEqual(capturedRev, BoundedFileReader.revision(at: fileURL))

        // Pinning that revision suppresses duplicate polls until disk changes!
        let decision = HostReloadPolicy.afterFailedRead(
            capturedReadRevision: capturedRev,
            postFailureRevision: BoundedFileReader.revision(at: fileURL),
            pendingReloadWhileReading: false,
            internalRetryCount: 0
        )
        XCTAssertEqual(decision.pinnedFailedRevision, capturedRev)
        XCTAssertFalse(decision.shouldRetry)
    }

    // MARK: - H15: CLIArgumentRouter separates `--register-only` from escaped `-- --register-only`

    func testCLIArgumentRouterSeparatesRegisterOnlyFromEscapedFilename() {
        XCTAssertEqual(CLIArgumentRouter.parse(["FluxMarkdown", "--register-only"]), .registerOnly)
        XCTAssertEqual(CLIArgumentRouter.parse(["FluxMarkdown", "--", "--register-only"]), .gui)
        XCTAssertEqual(CLIArgumentRouter.parse(["FluxMarkdown", "-psn_0_123", "--register-only"]), .registerOnly)
        if case .invalid = CLIArgumentRouter.parse(["FluxMarkdown", "--register-only", "extra"]) {
            // expected
        } else {
            XCTFail("Extra argument after --register-only must be rejected")
        }
    }

    // MARK: - H20: FeedbackFollowUpController keeps failed copy URL next to reply across refreshes

    @MainActor
    func testFeedbackFollowUpControllerRetainsFailedCopyLinkAcrossStatusRefreshes() throws {
        let dir = try makeTempDir("followup-link")
        let suite = "Round3HostAppTests.fu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let controller = FeedbackFollowUpController(
            file: dir.appendingPathComponent("fu.json"),
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )
        let replyURL = URL(string: "https://github.com/xykong/flux-markdown/issues/42#issuecomment-99")!

        XCTAssertFalse(controller.copyReplyLink(replyURL, forItemID: "reply-99", writer: { _ in false }))
        XCTAssertEqual(controller.failedCopyLinks["reply-99"], replyURL)

        // Triggering an actual follow-up refresh must NOT wipe the per-reply failed copy URL!
        controller.refresh(force: true)
        controller.reloadAttachmentJobs()
        XCTAssertEqual(controller.failedCopyLinks["reply-99"], replyURL)

        // Succeeding later clears it.
        XCTAssertTrue(controller.copyReplyLink(replyURL, forItemID: "reply-99", writer: { _ in true }))
        XCTAssertNil(controller.failedCopyLinks["reply-99"])
    }

    // MARK: - H21: Two consecutive clipboard failures keep selectable URL visible with feedback

    func testDoubleClipboardRejectionKeepsSelectableURLVisibleInUpdaterAndHelper() {
        // 1. Shared SafePasteboard.copyLinkWithAlertFallback
        var helperAlerts: [NSAlert] = []
        let ok = SafePasteboard.copyLinkWithAlertFallback(
            "https://example.com/release",
            writer: { _ in false },
            presentAlert: { alert in
                helperAlerts.append(alert)
                return helperAlerts.count == 1 ? .alertFirstButtonReturn : .alertFirstButtonReturn
            }
        )
        XCTAssertFalse(ok)
        XCTAssertEqual(helperAlerts.count, 2, "Second clipboard failure must show final selectable-URL alert instead of closing silently")
        let helperLastAccessory = helperAlerts.last?.accessoryView
        let helperURLField = (helperLastAccessory as? NSTextField)
            ?? helperLastAccessory?.subviews.compactMap({ $0 as? NSTextField }).first
        XCTAssertTrue(helperURLField?.isSelectable == true)
        XCTAssertEqual(helperURLField?.stringValue, "https://example.com/release")

        // 2. AppUpdaterController.showUpdaterError
        var updaterAlerts: [NSAlert] = []
        let driver = UpdateErrorUserDriver(
            hostBundle: .main,
            presentRecovery: { _ in .alertFirstButtonReturn },
            presentAlert: { alert in
                updaterAlerts.append(alert)
                return .alertFirstButtonReturn
            },
            openURL: { _ in false },
            reportIncident: { _ in },
            copyToPasteboard: { _ in false }
        )
        var ackCount = 0
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 1001)) { ackCount += 1 }
        XCTAssertEqual(ackCount, 1, "Sparkle acknowledgement must be called strictly once")
        XCTAssertEqual(updaterAlerts.count, 3, "Initial fallback + retry alert + final selectable-URL feedback alert")
        let lastAccessory = updaterAlerts.last?.accessoryView
        let selectableURLField = (lastAccessory as? NSTextField)
            ?? lastAccessory?.subviews.compactMap({ $0 as? NSTextField }).first
        XCTAssertTrue(selectableURLField?.isSelectable == true)
        XCTAssertTrue(lastAccessory?.subviews.contains(where: { $0 is IncidentFeedbackControls }) == true)
    }

    // MARK: - H23: QuickLookRepairResult separates launch failure / timeout from invalid bundle signature

    func testQuickLookRepairSeparatesTimeoutAndLaunchFailureFromInvalidSignature() {
        let timeoutResult = QuickLookRepairResult(errors: ["signature:-15"])
        XCTAssertFalse(timeoutResult.isBundleInvalid)
        XCTAssertTrue(timeoutResult.isSignatureInconclusive)
        XCTAssertEqual(timeoutResult.failureStage, "signature-timeout")
        let timeoutPres = QuickLookRepairController.failurePresentation(for: timeoutResult, retry: {})
        XCTAssertEqual(timeoutPres.recoveryTitle, "Try Again")
        XCTAssertEqual(timeoutPres.incident.stage, "signature-timeout")

        let launchResult = QuickLookRepairResult(errors: ["signature:-1"])
        XCTAssertFalse(launchResult.isBundleInvalid)
        XCTAssertEqual(launchResult.failureStage, "signature-launch")
        let launchPres = QuickLookRepairController.failurePresentation(for: launchResult, retry: {})
        XCTAssertEqual(launchPres.recoveryTitle, "Try Again")

        let invalidResult = QuickLookRepairResult(errors: ["signature:1"])
        XCTAssertTrue(invalidResult.isBundleInvalid)
        XCTAssertEqual(invalidResult.failureStage, "signature-invalid")
        let invalidPres = QuickLookRepairController.failurePresentation(for: invalidResult, retry: {})
        XCTAssertEqual(invalidPres.recoveryTitle, "Download Latest Version")
    }

    // MARK: - H24: Preference save failure preserves accurate stage/title/guidance when reopened

    func testPreferenceSaveFailureRetainsAccurateTitleAndGuidanceWhenReopened() {
        let incident = ErrorIncident(kind: .relaunch, source: .app, stage: "preference-save")
        XCTAssertTrue(incident.isValid)
        XCTAssertEqual(incident.displayTitle, "Preference could not be saved")
        XCTAssertTrue(incident.guidance.contains("Could not save your preference"))
        XCTAssertFalse(incident.guidance.contains("has been saved"))
        XCTAssertTrue(incident.report.contains("Stage: preference-save"))

        let relaunchIncident = ErrorIncident(kind: .relaunch, source: .app, stage: "relaunch")
        XCTAssertEqual(relaunchIncident.displayTitle, "FluxMarkdown could not relaunch automatically")
        XCTAssertTrue(relaunchIncident.guidance.contains("has been saved"))
    }

    // MARK: - H25: CLIErrorGuidance embeds export stage in GitHub report body URL

    func testCLIErrorGuidanceIncludesStageInGitHubURLBody() throws {
        let stages: [(CLIExportStage, String)] = [
            (.validateArguments, "validate-input"),
            (.readInput, "read-input"),
            (.loadRenderer, "load-renderer"),
            (.renderDocument, "render-markdown"),
            (.prepareExport, "prepare-export"),
            (.printPDF, "print-pdf"),
            (.timeout, "timeout"),
        ]
        for (stage, expectedStage) in stages {
            let text = CLIErrorGuidance.summary(kind: .exportPDF, stage: stage)
            guard let range = text.range(of: "https://github.com/xykong/flux-markdown/issues/new[^\\s]+", options: .regularExpression),
                  let url = URL(string: String(text[range])),
                  let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let body = comps.queryItems?.first(where: { $0.name == "body" })?.value else {
                return XCTFail("Missing GitHub URL in summary for stage \(stage)")
            }
            XCTAssertTrue(body.contains("Stage: \(expectedStage)"), "Decoded GitHub body missing Stage: \(expectedStage)")
        }
    }

    // MARK: - H26: Failed browser launch does NOT register report for automatic Issue discovery

    func testFailedBrowserLaunchDoesNotRegisterFollowUpDiscovery() {
        var registered: [UUID] = []
        ErrorFeedback.reportPrepared = { registered.append($0.id) }

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        ErrorFeedback.report(draft, review: false, failure: { _ in }, openURL: { _ in false }, collectSupplement: false)
        XCTAssertTrue(registered.isEmpty, "Failed browser launch must NOT register incident for discovery")

        // Succeeding on retry DOES register it.
        let retryDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        ErrorFeedback.report(retryDraft, review: false, failure: { _ in }, openURL: { _ in true }, collectSupplement: false)
        XCTAssertEqual(registered, [retryDraft.incident.id])
    }
}
