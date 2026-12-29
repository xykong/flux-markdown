import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 35 Wave R35-2 (Quick Look Extension, XPC Broker,
/// ShortcutProbe & Shared Core: Q-01..Q-14).
final class Round35SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r35-shared")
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
        ErrorFeedback.liveMaterialDraftProvider = nil
        ErrorFeedback.alertPresenterForTesting = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        DocumentOpenSupport.resolutionTimeoutForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        DocumentOpenSupport.canonicalPathResolverForTesting = nil
        DocumentOpenSupport.classificationTimeoutForTesting = nil
        DocumentOpenSupport.failureReasonClassifierForTesting = nil
        DocumentFinderReveal.selectablePathFallbackPresenterForTesting = nil
        DocumentPathClipboard.copyOverrideForTesting = nil
        SafePasteboard.writerOverride = nil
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
        ErrorFeedback.liveMaterialDraftProvider = nil
        ErrorFeedback.alertPresenterForTesting = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        DocumentOpenSupport.resolutionTimeoutForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        DocumentOpenSupport.canonicalPathResolverForTesting = nil
        DocumentOpenSupport.classificationTimeoutForTesting = nil
        DocumentOpenSupport.failureReasonClassifierForTesting = nil
        DocumentFinderReveal.selectablePathFallbackPresenterForTesting = nil
        DocumentPathClipboard.copyOverrideForTesting = nil
        SafePasteboard.writerOverride = nil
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

    private func makeIsolatedController() -> PreviewViewController {
        let suite = "com.xykong.Markdown.test.r35.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let sharedStore = SharedPreferenceStore(
            fileURL: isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist"),
            alwaysReload: false
        )
        let prefs = AppearancePreference(sharedStore: sharedStore, localStore: defaults, migrateFromAppGroup: false)
        let prev = PreviewViewController.defaultAppearancePreferencesProvider
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        let controller = PreviewViewController()
        PreviewViewController.defaultAppearancePreferencesProvider = prev
        controller.appearancePreferences = prefs
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        return controller
    }

    // MARK: - Q-01

    func testQ35_01_EarlyFollowBeforeHandshakeSyncsAfterGenerationAndReconcilesActiveStatus() throws {
        // 1. Strict CFBoolean decoding of `active` in QuickLookFollowStatus.
        let inactive = QuickLookFollowStatus.decode([
            "active": kCFBooleanFalse!,
            "paused": kCFBooleanFalse!,
            "selected": kCFBooleanFalse!,
            "copying": kCFBooleanFalse!,
        ], requirePaused: true)
        XCTAssertEqual(inactive?.active, false)
        XCTAssertNil(QuickLookFollowStatus.decode([
            "active": "true",
            "paused": kCFBooleanFalse!,
            "selected": kCFBooleanFalse!,
            "copying": kCFBooleanFalse!,
        ], requirePaused: true))

        // 2. Starting Follow before handshake must send setQuickLookFollow(true) AFTER
        //    setFeedbackGeneration(..., { sameDocument: false }) so FollowFile mounts active,
        //    and a subsequent append renders cleanly.
        let fileURL = isolation.rootDirectory.appendingPathComponent("q35-01.md")
        try "Initial line\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)

        var jsFollowActive = false
        var freezeInactive = false
        var evalLog: [String] = []
        var renderedBodies: [String] = []
        var forcedTailReadCalls = 0

        vc.reloadFileReaderForTesting = { url, limit, onlyIfChanged, _, _, following, _, _ in
            if following && !onlyIfChanged { forcedTailReadCalls += 1 }
            return try PreviewFileReader.read(url, limit: limit)
        }
        vc.evalScriptRunnerForTesting = { script, done in
            evalLog.append(script)
            if script.contains("setFeedbackGeneration("), script.contains("sameDocument: false") {
                jsFollowActive = false
            }
            if script.contains("setQuickLookFollow(true)"), !freezeInactive {
                jsFollowActive = true
            } else if script.contains("setQuickLookFollow(false)") {
                jsFollowActive = false
            }
            if script.contains("quickLookFollowStatus") {
                done([
                    "active": jsFollowActive ? kCFBooleanTrue! : kCFBooleanFalse!,
                    "paused": kCFBooleanFalse!,
                    "selected": kCFBooleanFalse!,
                    "copying": kCFBooleanFalse!,
                ], nil)
            } else {
                done(nil, nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { script, done in
            renderedBodies.append(script)
            if script.contains("followAutomaticUpdate"), !jsFollowActive {
                done(.success(["result": ["followInactive": true]]))
                return
            }
            done(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()

        // Start Follow BEFORE rendererReady handshake and let forced tail read + its main-actor
        // completion settle completely while `isWebViewLoaded == false`.
        vc.startFollowingForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting)
        XCTAssertTrue(waitUntil(timeout: 3.0) { forcedTailReadCalls >= 1 && !vc.isFileReadInFlightForTesting })
        XCTAssertFalse(vc.hasCommittedPreviewForTesting)

        // Now complete handshake and render initial mode.
        vc.setWebViewLoadedForTesting(true)
        let firstRenderExp = expectation(description: "first render")
        vc.renderCurrentModeForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            firstRenderExp.fulfill()
        }
        wait(for: [firstRenderExp], timeout: 5.0)

        // Verify setQuickLookFollow(true) arrived AFTER setFeedbackGeneration(..., sameDocument: false).
        let genScripts = evalLog.filter { $0.contains("setFeedbackGeneration(") && $0.contains("sameDocument: false") }
        XCTAssertFalse(genScripts.isEmpty)
        XCTAssertTrue(genScripts.last?.contains("setQuickLookFollow(true)") == true,
                      "Expected setQuickLookFollow(true) after sameDocument:false, got: \(genScripts)")
        XCTAssertTrue(jsFollowActive, "JS FollowFile must be active after initial commit")

        // Append a line and trigger Follow poll -> must render the appended content, NOT cancel as followInactive.
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        handle.write(Data("Appended line\n".utf8))
        try handle.synchronize()

        let beforeCount = renderedBodies.count
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { renderedBodies.count > beforeCount })
        XCTAssertTrue(renderedBodies.last?.contains("Appended line") == true)
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        // 3. Reconciling unexpected JS `active: false` after commit: must NOT dispatch an append
        //    reload and must reconcile Follow off after consecutive strikes when JS stays inactive.
        freezeInactive = true
        jsFollowActive = false
        let countBeforeMismatch = renderedBodies.count
        for _ in 0..<QuickLookFollowState.maxConsecutiveStatusFailures {
            vc.triggerFollowPollTickForTesting()
            _ = waitUntil(timeout: 1.0) { !vc.isFollowPollBusyForTesting }
        }
        XCTAssertFalse(vc.isFollowEnabledForTesting, "Repeated active=false status replies must reconcile Follow off")
        XCTAssertEqual(renderedBodies.count, countBeforeMismatch, "Inactive Follow must never dispatch followAutomaticUpdate")

        // 4. Stopping Follow during startup sends setQuickLookFollow(false) on first render.
        let vc2 = makeIsolatedController()
        defer { vc2.viewWillDisappear() }
        vc2.suppressRendererReadyForTesting = true
        vc2.webView?.stopLoading()
        vc2.setPreviewModeForTesting(.expanded)
        var vc2Scripts: [String] = []
        vc2.evalScriptRunnerForTesting = { script, done in
            vc2Scripts.append(script)
            done(nil, nil)
        }
        vc2.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let prep2 = expectation(description: "prepare2")
        vc2.preparePreviewOfFile(at: fileURL) { _ in prep2.fulfill() }
        wait(for: [prep2], timeout: 5.0)
        vc2.webView?.stopLoading()
        vc2.startFollowingForTesting()
        vc2.userStopsFollowingForTesting()
        vc2.setWebViewLoadedForTesting(true)
        let r2 = expectation(description: "render2")
        vc2.renderCurrentModeForTesting { _ in r2.fulfill() }
        wait(for: [r2], timeout: 5.0)
        XCTAssertFalse(vc2.isFollowEnabledForTesting)
        XCTAssertTrue(vc2Scripts.contains { $0.contains("sameDocument: false") && $0.contains("setQuickLookFollow(false)") })
    }

    // MARK: - Q-02

    func testQ35_02_ConflictingUploadReceiptDoesNotExportRejectedLinkInCopyOrSaveReportAfterRelaunch() throws {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("q35-02-jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir

        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let draft = IncidentDraft(incident)
        draft.notes = String(repeating: "n", count: 601)
        draft.includeDocument = true
        draft.shareAttachment = true
        draft.materialContext = FeedbackMaterialContext(
            document: "# Conflict fixture\nHello world\n",
            sample: nil,
            originalURL: nil,
            provenance: "test-fixture",
            displayName: "conflict.md",
            sourceFormat: .markdown,
            windowScope: .full
        )
        let zipURL = try draft.prepareDocumentAttachment()
        let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)
        let zipSize = try Data(contentsOf: zipURL).count
        let job = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: zipSHA)

        // Simulate a server receipt-ID conflict retained in `.uncertain` for deletion.
        let rejectedLink = "https://t.xykong.cc/feedback/dl/rejected-conflict-link"
        let conflictReceipt = FeedbackAttachmentReceipt(
            id: "obj-conflict-999",
            url: URL(string: rejectedLink),
            size: zipSize,
            sha256: zipSHA,
            delete_token: "del-token-conflict",
            expires_at: Int(Date().timeIntervalSince1970) + 3600,
            visibility: "public"
        )
        _ = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: incident.id,
            expectedKey: job.key,
            expectedRevision: job.effectiveRevision
        ) { current in
            current.receipt = conflictReceipt
            current.uploadState = .uncertain
            current.receiptIDConflictDetected = true
            current.opened = false
            return true
        }

        // Simulate relaunch: load persisted job and construct draft.
        let reloaded = try FeedbackAttachmentJob.load(incident.id)
        XCTAssertEqual(reloaded.receipt?.url?.absoluteString, rejectedLink, "Journal must retain receipt for deletion")
        let restoredDraft = reloaded.draft()
        XCTAssertNil(restoredDraft.uploadedAttachment, "Conflicted receipt URL must NOT be restored into draft")
        XCTAssertFalse(restoredDraft.finalReportText.contains(rejectedLink), "Copy/Save report text must NOT include rejected conflict link")

        // Verify BOTH Copy Report AND Save Report omit the rejected conflict link.
        var copiedText: String?
        let win = IncidentReportWindow(draft: restoredDraft)
        openedWindows.append(win)
        win.copyToPasteboard = { text in copiedText = text; return true }
        win.clickCopyReportForTesting()
        XCTAssertNotNil(copiedText)
        XCTAssertFalse(copiedText?.contains(rejectedLink) ?? true, "Copy Report must omit unverified conflict link")

        let saveDest = isolation.rootDirectory.appendingPathComponent("q35-02-saved-report.txt")
        var savedText: String?
        win.saveReportDestinationProviderForTesting = { saveDest }
        win.saveReportFileWriterForTesting = { text, _ in savedText = text }
        win.saveReportForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { savedText != nil })
        XCTAssertFalse(savedText?.contains(rejectedLink) ?? true, "Save Report must omit unverified conflict link")

        // Positive control: confirmed `.uploaded` job without conflict DOES export its link.
        _ = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: incident.id,
            expectedKey: reloaded.key,
            expectedRevision: reloaded.effectiveRevision
        ) { current in
            current.uploadState = .uploaded
            current.receiptIDConflictDetected = nil
            return true
        }
        let confirmedReloaded = try FeedbackAttachmentJob.load(incident.id)
        let confirmedDraft = confirmedReloaded.draft()
        XCTAssertEqual(confirmedDraft.uploadedAttachment?.absoluteString, rejectedLink)
        XCTAssertTrue(confirmedDraft.finalReportText.contains(rejectedLink))
    }

    // MARK: - Q-03

    func testQ35_03_ReviewFeedbackFromTrackingPendingWarningPreservesRetryAndOpensNoSecondTab() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = { true }

        var brokerReviewCalls = 0
        var trackingRetryCalls = 0
        var finishTrackingRetry: ((SearchLaunchOutcome) -> Void)?

        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { payload, _, done in
            if IncidentFeedbackRequest.decode(payload)?.review == true {
                brokerReviewCalls += 1
            }
            done(.confirmed)
        }
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = { _, done in
            trackingRetryCalls += 1
            finishTrackingRetry = done
        }

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        let incident = ErrorIncident(kind: .renderer, source: .quicklook, phase: .failed)
        let draft = IncidentDraft(incident)

        IncidentNotice.trackingPendingWarning(in: host, draft: draft)
        let warning = host.subviews.compactMap { $0 as? IncidentNotice }.first
        XCTAssertNotNil(warning)
        XCTAssertTrue(warning?.isTrackingPendingOverlay == true)

        // Choosing Feedback Options -> Review Feedback must NOT dismiss the tracking-pending warning.
        warning?.triggerReviewForTesting()
        XCTAssertEqual(brokerReviewCalls, 1)
        XCTAssertNotNil(warning?.superview, "Review Feedback must not remove an unrelated reply-tracking retry warning")

        // Clicking Try Again retries ONLY tracking (never opens a second browser tab) and removes
        // the warning once tracking registration actually succeeds.
        warning?.performPrimaryRecoveryForTesting()
        XCTAssertEqual(trackingRetryCalls, 1)
        XCTAssertEqual(brokerReviewCalls, 1, "Tracking retry must not open a second browser tab")
        XCTAssertNotNil(warning?.superview)

        finishTrackingRetry?(.confirmed)
        XCTAssertNil(warning?.superview, "Confirmed tracking retry must dismiss the warning")
    }

    // MARK: - Q-04

    func testQ35_04_PrivateAttachmentDisclosureDistinguishesAuditedMaintainersAndHostAdministrators() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let disclosureKey = "Attachments go to FluxMarkdown (t.xykong.cc), privately by default. Maintainers retrieve private files through audited access, and host administrators have storage access; GitHub shows a reference only. Enable public sharing to publish a download link. Unlinked files expire in 7 days; private files within 30 days. You can delete uploaded files here."
        let submittedKey = "Attachment submitted privately; maintainers retrieve it through audited access, and host administrators have storage access."

        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        for target in ["Markdown", "MarkdownPreview"] {
            for locale in locales {
                let stringsURL = repoRoot
                    .appendingPathComponent("Sources/\(target)/\(locale).lproj/Localizable.strings")
                let dict = try XCTUnwrap(NSDictionary(contentsOf: stringsURL) as? [String: String],
                                         "Failed to parse \(stringsURL.path)")
                let consentVal = try XCTUnwrap(dict[disclosureKey], "Missing updated consent disclosure in \(target)/\(locale)")
                let submittedVal = try XCTUnwrap(dict[submittedKey], "Missing updated private status in \(target)/\(locale)")
                XCTAssertFalse(consentVal.isEmpty)
                XCTAssertFalse(submittedVal.isEmpty)
                XCTAssertNil(dict["Attachments go to FluxMarkdown (t.xykong.cc), privately by default. Only maintainers can retrieve private files; GitHub shows a reference only. Enable public sharing to publish a download link. Unlinked files expire in 7 days; private files within 30 days. You can delete uploaded files here."],
                             "Stale 'Only maintainers' key must be removed in \(target)/\(locale)")
                if locale != "en" {
                    XCTAssertNotEqual(consentVal, disclosureKey, "Locale \(target)/\(locale) consent disclosure must be localized")
                    XCTAssertNotEqual(submittedVal, submittedKey, "Locale \(target)/\(locale) submitted status must be localized")
                }
            }
        }
        XCTAssertTrue(disclosureKey.contains("audited access"))
        XCTAssertTrue(disclosureKey.contains("host administrators have storage access"))
    }

    // MARK: - Q-05

    func testQ35_05_DamagedNonUTF8SourceSidecarAllowsReusingIntactVerifiedRecoveryZIP() throws {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("q35-05-jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir

        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let original = IncidentDraft(incident)
        original.notes = "Repro notes"
        original.includeDocument = true
        original.includeDiagnostics = true
        original.shareAttachment = false
        original.materialContext = FeedbackMaterialContext(
            document: "# Valid Markdown\nBody text\n",
            sample: nil,
            originalURL: nil,
            provenance: "test-fixture",
            displayName: "repro.md",
            sourceFormat: .markdown,
            windowScope: .full
        )
        let zipURL = try original.prepareDocumentAttachment()
        let zipSHA = try XCTUnwrap(original.attachmentZipSHA256)
        let savedJob = try FeedbackAttachmentJob.prepare(original, zip: zipURL, expectedZipSHA256: zipSHA)

        // Corrupt `document.txt` with non-UTF-8 bytes while keeping metadata and `reproduction.zip` intact.
        try Data([0xFF, 0xFE, 0x80, 0xC0]).write(to: savedJob.documentFile)

        // 1. Metadata loads cleanly; `draft()` marks source missing yet enables reuse of verified ZIP.
        let meta = try FeedbackAttachmentJob.loadMetadata(incident.id)
        let restored = meta.draft()
        XCTAssertTrue(restored.restoredSourceDocumentMissing)
        XCTAssertTrue(restored.includeDocument)
        XCTAssertTrue(restored.attachmentZipVerified)

        // 2. IncidentReportWindow background preparation adopts the intact verified ZIP cleanly.
        let win = IncidentReportWindow(draft: restored)
        openedWindows.append(win)
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            !win.isPreparingForTesting && win.isRevealEnabledForTesting && win.isSubmitEnabledForTesting
        }, "Expected verified ZIP reuse; attachmentInfo=\(win.attachmentInfoTextForTesting)")
        XCTAssertFalse(win.attachmentInfoTextForTesting.contains("unavailable"))

        // 3. `FeedbackAttachmentJob.prepare` succeeds under the lock without decoding damaged document.txt.
        let prepared = try FeedbackAttachmentJob.prepare(restored, zip: savedJob.zip, expectedZipSHA256: zipSHA)
        XCTAssertEqual(prepared.key, savedJob.key)
        XCTAssertEqual(prepared.zipSHA256, zipSHA)

        // 4. Negative control: deleting `reproduction.zip` forbids rebuilding from damaged source.
        try FileManager.default.removeItem(at: savedJob.zip)
        XCTAssertThrowsError(try FeedbackAttachmentJob.prepare(restored, zip: zipURL, expectedZipSHA256: zipSHA))
    }

    // MARK: - Q-06

    func testQ35_06_AppendOnlyGrowingNewlineLessFinalLineRespectsLookbackBudget() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q35-06-append.md")
        // Initial file: 4 KiB of complete lines + 40 KiB of newline-less text.
        let prefixLines = String(repeating: "line\n", count: 800) // 4,000 bytes ending in '\n'
        let initialLongLine = String(repeating: "a", count: 40_000)
        try Data((prefixLines + initialLongLine).utf8).write(to: fileURL)

        // Set OS append-only flag (`UF_APPEND`) and ALWAYS clear it on teardown so temp dir removes cleanly.
        let setFlag = fileURL.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { return -1 }
            return chflags(p, UInt32(UF_APPEND))
        }
        defer {
            _ = fileURL.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return -1 }
                return chflags(p, 0)
            }
        }
        XCTAssertEqual(setFlag, 0, "Expected chflags(UF_APPEND) to succeed on owned temp file (errno=\(errno))")

        let windowBytes = 16 * 1024
        let lookbackBudget: UInt64 = 64 * 1024
        let snap1 = try PreviewFileReader.readTail(fileURL, window: windowBytes, maxPrefixScanBytes: lookbackBudget)
        XCTAssertNotNil(snap1.tailCheckpoint)
        XCTAssertTrue(snap1.revision.isAppendOnly)

        // Helper using O_WRONLY | O_APPEND as required by macOS UF_APPEND files.
        func appendBytes(_ data: Data, to url: URL) throws {
            let fd = url.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { errno = EINVAL; return -1 }
                return Darwin.open(p, O_WRONLY | O_APPEND)
            }
            guard fd >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            defer { Darwin.close(fd) }
            try data.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return }
                var written = 0
                while written < buf.count {
                    let n = Darwin.write(fd, base.advanced(by: written), buf.count - written)
                    if n <= 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                    written += n
                }
            }
            _ = Darwin.fsync(fd)
        }

        // Append 200 KiB with NO newlines (> 3× lookbackBudget beyond checkpoint).
        try appendBytes(Data(repeating: 0x62, count: 200 * 1024), to: fileURL)

        let snap2 = try PreviewFileReader.readTail(fileURL, window: windowBytes, previous: snap1, maxPrefixScanBytes: lookbackBudget)
        XCTAssertTrue(snap2.prefixScanBounded, "Oversized distance from checkpoint must fall back to bounded lookback")
        XCTAssertLessThanOrEqual(
            snap2.bytesScanned,
            lookbackBudget + UInt64(windowBytes) + 64 * 1024,
            "bytesScanned (\(snap2.bytesScanned)) must stay bounded near maxPrefixScanBytes instead of rescanning from old checkpoint"
        )

        // Append another 100 KiB with NO newlines -> still stays bounded.
        try appendBytes(Data(repeating: 0x63, count: 100 * 1024), to: fileURL)
        let snap3 = try PreviewFileReader.readTail(fileURL, window: windowBytes, previous: snap2, maxPrefixScanBytes: lookbackBudget)
        XCTAssertTrue(snap3.prefixScanBounded)
        XCTAssertLessThanOrEqual(snap3.bytesScanned, lookbackBudget + UInt64(windowBytes) + 64 * 1024)
    }

    // MARK: - Q-07

    func testQ35_07_ExpiredDocumentOpenDoesNotStartResolutionOrCanonicalizationAfterTimeout() {
        let blocker = DispatchSemaphore(value: 0)
        let allSixEntered = DispatchSemaphore(value: 0)
        let enteredLock = NSLock()
        var enteredCount = 0
        var expiredTargetResolved = false

        let targetURL = isolation.rootDirectory.appendingPathComponent("q35-07-expired.md")
        let dummyURL = isolation.rootDirectory.appendingPathComponent("q35-07-blocker.md")

        DocumentOpenSupport.resolverForTesting = { url in
            if url == targetURL {
                expiredTargetResolved = true
                return .success(url)
            }
            enteredLock.lock()
            enteredCount += 1
            let count = enteredCount
            enteredLock.unlock()
            if count == 6 { allSixEntered.signal() }
            blocker.wait()
            return .success(url)
        }

        // Fill all 6 permits.
        var blockerExps: [XCTestExpectation] = []
        for i in 0..<6 {
            let exp = expectation(description: "blocker-\(i)")
            blockerExps.append(exp)
            DocumentOpenSupport.resolveForOpeningAsync(dummyURL, timeout: 5.0) { _ in exp.fulfill() }
        }
        XCTAssertEqual(allSixEntered.wait(timeout: .now() + 2.0), .success)

        // Queue 7th open with short timeout; wait until it times out.
        let seventhExp = expectation(description: "seventh-timeout")
        DocumentOpenSupport.resolveForOpeningAsync(targetURL, timeout: 0.08) { result in
            if case .failure(let err) = result {
                let ns = err as NSError
                XCTAssertEqual(ns.domain, NSPOSIXErrorDomain)
                XCTAssertEqual(ns.code, Int(ETIMEDOUT))
            } else {
                XCTFail("Expected timeout for queued 7th request")
            }
            seventhExp.fulfill()
        }
        wait(for: [seventhExp], timeout: 2.0)

        // Release all 6 permits AFTER the 7th timed out.
        for _ in 0..<6 { blocker.signal() }
        wait(for: blockerExps, timeout: 3.0)
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertFalse(expiredTargetResolved, "Expired 7th worker must release permit immediately without resolving")

        // Part 2: resolveForOpeningWithCanonicalPathAsync where first resolver finishes AFTER deadline
        // must NOT call canonicalPhysicalPath.
        let slowDone = DispatchSemaphore(value: 0)
        var canonicalCalled = false
        DocumentOpenSupport.resolverForTesting = { url in
            _ = slowDone.wait(timeout: .now() + 2.0)
            return .success(url)
        }
        DocumentOpenSupport.canonicalPathResolverForTesting = { url in
            canonicalCalled = true
            return url.path
        }
        let canonExp = expectation(description: "canon-timeout")
        DocumentOpenSupport.resolveForOpeningWithCanonicalPathAsync(targetURL, timeout: 0.08) { result in
            if case .failure = result { } else { XCTFail("Expected timeout") }
            canonExp.fulfill()
        }
        wait(for: [canonExp], timeout: 2.0)
        slowDone.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertFalse(canonicalCalled, "Expired worker must NOT invoke canonicalPhysicalPath after timeout")
    }

    // MARK: - Q-08

    func testQ35_08_ClassifyOpenFailureAsyncTimesOutCleanlyWhenMetadataLookupStalls() {
        let stall = DispatchSemaphore(value: 0)
        let url = isolation.rootDirectory.appendingPathComponent("q35-08-stalled.md")
        DocumentOpenSupport.classificationTimeoutForTesting = 0.08
        DocumentOpenSupport.failureReasonClassifierForTesting = { _, _ in
            _ = stall.wait(timeout: .now() + 2.0)
            return .resourceUnavailable
        }

        var deliveries: [(FailureKind, IncidentReason)] = []
        let exp = expectation(description: "classify-timeout")
        DocumentOpenSupport.classifyOpenFailureAsync(CocoaError(.fileReadUnknown), for: url) { kind, reason in
            deliveries.append((kind, reason))
            if deliveries.count == 1 { exp.fulfill() }
        }
        wait(for: [exp], timeout: 1.5)
        XCTAssertEqual(deliveries.count, 1)
        XCTAssertEqual(deliveries[0].0, .fileRead)
        XCTAssertEqual(deliveries[0].1, .operationFailed)

        // Releasing stalled metadata lookup later must not double-deliver.
        stall.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertEqual(deliveries.count, 1)
    }

    // MARK: - Q-09

    func testQ35_09_FailedCopyDocumentPathPresentsSelectablePathFallbackInsteadOfFilePicker() {
        let url = isolation.rootDirectory.appendingPathComponent("q35-09-large.md")
        let incident = ErrorIncident(kind: .fileTooLarge, source: .app, phase: .failed)
        var pickerCalled = false
        var fallbackCaptured: (ErrorIncident, String)?

        DocumentPathClipboard.copyOverrideForTesting = { _ in false }
        DocumentFinderReveal.selectablePathFallbackPresenterForTesting = { copyIncident, path, _ in
            fallbackCaptured = (copyIncident, path)
        }

        // Intercept the recovery alert presented when external editor fails and invoke its Copy Document Path action.
        var presentedAlertIncident: ErrorIncident?
        var presentedRecoveryTitle: String?
        let exp = expectation(description: "copy-fallback")
        ErrorFeedback.alertPresenterForTesting = { inc, _, title, recovery in
            presentedAlertIncident = inc
            presentedRecoveryTitle = title
            recovery?()
            exp.fulfill()
        }

        // Run openInExternalEditor against a failing helper path via the exact same recoveryAction pattern.
        let action = DocumentOpenSupport.recoveryAction(for: incident, targetURL: url) {
            pickerCalled = true
        }
        XCTAssertEqual(action.title, "Open in External Editor")
        // Trigger the exact failure path using non-existent target URL so `/usr/bin/open -t` exits nonzero.
        action.action()
        wait(for: [exp], timeout: 5.0)

        XCTAssertFalse(pickerCalled, "Failed Copy Document Path must NOT open Choose Another File picker")
        XCTAssertEqual(presentedRecoveryTitle, "Copy Document Path")
        XCTAssertEqual(presentedAlertIncident?.stage, "external-editor")
        XCTAssertEqual(fallbackCaptured?.0.kind, .copy)
        XCTAssertEqual(fallbackCaptured?.0.stage, "finder-copy-path")
        XCTAssertEqual(fallbackCaptured?.1, url.path)
    }

    // MARK: - Q-10

    func testQ35_10_ExcludingDocumentDuringVerificationClearsPreparingMainStatus() throws {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("q35-10-jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir

        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let draft = IncidentDraft(incident)
        draft.includeDocument = true
        draft.materialContext = FeedbackMaterialContext(
            document: "# Doc\nBody\n",
            sample: nil,
            originalURL: nil,
            provenance: "test",
            displayName: "doc.md",
            sourceFormat: .markdown,
            windowScope: .full
        )

        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        XCTAssertTrue(waitUntil(timeout: 4.0) { !win.isPreparingForTesting && win.isSubmitEnabledForTesting })

        // Hold resource verification worker on a semaphore.
        let verifyGate = DispatchSemaphore(value: 0)
        let verifyEntered = DispatchSemaphore(value: 0)
        var verifyFinishedMain = false
        win.beforeVerifyCompleteForTesting = {
            verifyEntered.signal()
            _ = verifyGate.wait(timeout: .now() + 3.0)
        }
        win.onVerifyMainPathCompletedForTesting = {
            verifyFinishedMain = true
        }

        win.clickSubmitForTesting()
        XCTAssertEqual(verifyEntered.wait(timeout: .now() + 3.0), .success)
        XCTAssertEqual(win.statusTextForTesting, ErrorFeedback.text("Preparing current document…"))

        // Uncheck "Include current document" while verification is still pending.
        win.setIncludeDocumentForTesting(false)
        XCTAssertEqual(win.attachmentInfoTextForTesting, ErrorFeedback.text("Document excluded."))
        XCTAssertTrue(win.isSubmitEnabledForTesting)
        XCTAssertNotEqual(
            win.statusTextForTesting,
            ErrorFeedback.text("Preparing current document…"),
            "Excluding document during verification must clear preparing main status"
        )

        // Releasing cancelled verify worker must keep the clean excluded state intact.
        verifyGate.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { verifyFinishedMain })
        XCTAssertEqual(win.attachmentInfoTextForTesting, ErrorFeedback.text("Document excluded."))
        XCTAssertNotEqual(win.statusTextForTesting, ErrorFeedback.text("Preparing current document…"))
        XCTAssertTrue(win.isSubmitEnabledForTesting)
    }

    // MARK: - Q-11

    func testQ35_11_HostNoticeReviewFeedbackHelpDescribesLocalInspectionAcrossSixLocales() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        var distinctNoDoc = Set<String>()
        var distinctWithDoc = Set<String>()

        for locale in locales {
            LocalizationManager.apply(languageCode: locale)
            let directHelp = ErrorFeedback.reportActionHelp
            let reviewNoDoc = ErrorFeedback.reviewActionHelp(hasCapturedDocument: false)
            let reviewWithDoc = ErrorFeedback.reviewActionHelp(hasCapturedDocument: true)

            XCTAssertNotEqual(reviewNoDoc, directHelp, "Host review help (\(locale)) must not announce direct GitHub launch")
            XCTAssertNotEqual(reviewWithDoc, directHelp, "Host captured-doc review help (\(locale)) must not announce direct GitHub launch")
            XCTAssertNotEqual(reviewNoDoc, reviewWithDoc, "Host review help (\(locale)) must distinguish captured document")
            distinctNoDoc.insert(reviewNoDoc)
            distinctWithDoc.insert(reviewWithDoc)

            let noticeNoDoc = IncidentNotice(draft: IncidentDraft(ErrorIncident(kind: .link, source: .app)), recoveryTitle: "Copy Link", recovery: {})
            let hNo = noticeNoDoc.feedbackControlHelpForTesting
            XCTAssertEqual(hNo.reportToolTip, directHelp)
            XCTAssertEqual(hNo.reportA11yHelp, directHelp)
            XCTAssertEqual(hNo.reviewMenuToolTip, reviewNoDoc)
            XCTAssertEqual(hNo.optionsToolTip, reviewNoDoc)
            XCTAssertEqual(hNo.optionsA11yHelp, reviewNoDoc)

            let draftDoc = IncidentDraft(ErrorIncident(kind: .link, source: .app))
            draftDoc.materialContext = FeedbackMaterialContext(document: "# A", sample: nil, originalURL: nil, provenance: "host", displayName: "a.md", sourceFormat: .markdown)
            let noticeWithDoc = IncidentNotice(draft: draftDoc, recoveryTitle: "Copy Link", recovery: {})
            let hDoc = noticeWithDoc.feedbackControlHelpForTesting
            XCTAssertEqual(hDoc.reviewMenuToolTip, reviewWithDoc)
            XCTAssertEqual(hDoc.optionsToolTip, reviewWithDoc)
            XCTAssertEqual(hDoc.optionsA11yHelp, reviewWithDoc)
        }
        XCTAssertEqual(distinctNoDoc.count, 6)
        XCTAssertEqual(distinctWithDoc.count, 6)
    }

    // MARK: - Q-12

    func testQ35_12_SourceViewTimeoutStageRenderSourceSurvivesCaptureSerializationAndReport() throws {
        let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        let sourceIncident = ErrorIncident(kind: .source, source: .quicklook, phase: .timeout, error: timeoutErr, stage: "render-source")
        let mdIncident = ErrorIncident(kind: .renderer, source: .quicklook, phase: .timeout, error: timeoutErr, stage: "render-markdown")

        XCTAssertEqual(sourceIncident.stage, "render-source")
        XCTAssertEqual(mdIncident.stage, "render-markdown")
        XCTAssertTrue(sourceIncident.report.contains("Stage: render-source"))
        XCTAssertTrue(mdIncident.report.contains("Stage: render-markdown"))

        // Round-trip through JSON & IncidentFeedbackRequest handoff.
        let encoded = try JSONEncoder().encode(sourceIncident)
        let decoded = try JSONDecoder().decode(ErrorIncident.self, from: encoded)
        XCTAssertEqual(decoded.stage, "render-source")

        let req = IncidentFeedbackRequest(incident: sourceIncident, includeDiagnostics: true, notes: "")
        let reqData = try JSONEncoder().encode(req)
        let decodedReq = try XCTUnwrap(IncidentFeedbackRequest.decode(reqData))
        XCTAssertEqual(decodedReq.incident.stage, "render-source")
    }

    // MARK: - Q-13

    func testQ35_13_ExternalEditorNonZeroExitRecordsExternalEditorDomainNotPOSIX() {
        let url = isolation.rootDirectory.appendingPathComponent("q35-13.md")
        let exitExp = expectation(description: "nonzero-exit")
        var observedExitError: NSError?
        DocumentOpenSupport.openInExternalEditor(url, executablePath: "/usr/bin/false", arguments: []) { err in
            observedExitError = err as NSError?
            exitExp.fulfill()
        }
        wait(for: [exitExp], timeout: 5.0)
        XCTAssertEqual(observedExitError?.domain, "com.xykong.Markdown.ExternalEditor")
        XCTAssertEqual(observedExitError?.code, 1)

        let incident = ErrorIncident(kind: .link, source: .app, error: observedExitError, stage: "external-editor")
        XCTAssertEqual(incident.stage, "external-editor")
        XCTAssertEqual(incident.codes.first, IncidentCode(domain: "com.xykong.Markdown.ExternalEditor", code: 1))

        // Launch failure still preserves the real Process.run() error.
        let launchExp = expectation(description: "launch-fail")
        var launchError: NSError?
        DocumentOpenSupport.openInExternalEditor(url, executablePath: "/nonexistent/flux-missing-editor-bin", arguments: []) { err in
            launchError = err as NSError?
            launchExp.fulfill()
        }
        wait(for: [launchExp], timeout: 5.0)
        XCTAssertNotNil(launchError)
        XCTAssertNotEqual(launchError?.domain, "com.xykong.Markdown.ExternalEditor")
    }

    // MARK: - Q-14

    func testQ35_14_FailedQuickLookFindHandoffShowsManualOpenGuidanceNotSearchExpression() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q35-14.md")
        try "# Small doc\nHello world\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.evalScriptRunnerForTesting = { _, done in done(nil, nil) }
        vc.asyncScriptRunnerForTesting = { _, done in done(.success(["status": ["status": "completed"]])) }
        vc.searchDocumentOpener = { _, done in done(false) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        let renderExp = expectation(description: "render")
        vc.renderCurrentModeForTesting { _ in renderExp.fulfill() }
        wait(for: [renderExp], timeout: 5.0)

        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            vc.view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .search }
        })
        let notice = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.first { $0.failureKind == .search })
        XCTAssertEqual(notice.guidanceKeyForTesting, "Double-click the file, then press ⌘F to search.")
        let visibleText = notice.allTextFieldStringsForTesting.joined(separator: " ")
        XCTAssertTrue(visibleText.contains("Double-click the file, then press ⌘F to search."),
                      "Persistent Find launch failure notice must show manual-open guidance, got: \(visibleText)")
        XCTAssertFalse(visibleText.contains("Check the search expression"),
                       "Persistent Find launch failure notice must NOT mention a search expression, got: \(visibleText)")
    }
}
