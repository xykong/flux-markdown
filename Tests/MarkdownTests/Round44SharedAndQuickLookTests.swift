import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class QS44MockURLProtocol: URLProtocol {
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

/// Isolated regression tests for Round 44 Wave R44-2 (Quick Look & Shared Core: F-01..F-10).
final class Round44SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r44-shared")
        QS44MockURLProtocol.setHandler(nil)
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        QS44MockURLProtocol.setHandler(nil)
        for win in openedWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    private func makeAttachmentClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [QS44MockURLProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func makeIncident(kind: FailureKind = .mermaid) -> ErrorIncident {
        ErrorIncident(
            kind: kind,
            source: .app,
            phase: .failed,
            environment: ["appVersion": "1.99.999", "macOS": "15.0"],
            settings: [:]
        )
    }

    private func makeIsolatedController() -> PreviewViewController {
        let vc = PreviewViewController()
        vc.appearancePreferences = isolation.preference
        vc.suppressRendererReadyForTesting = true
        return vc
    }

    // MARK: - F-01 (P1): Language change must preserve verified feedback attachment reuse

    @MainActor
    func testF01_LanguageChangePreservesVerifiedFeedbackAttachmentReuseAndSupportsOptOut() throws {
        // Stage in English with diagnostics enabled, document attached, default auto-generated notes,
        // and an offline upload failure so the verified ZIP + journal remain staged on disk.
        LocalizationManager.apply(languageCode: "en")
        let incident = makeIncident(kind: .mermaid)
        let initialDraft = IncidentDraft(incident)
        initialDraft.includeDiagnostics = true
        initialDraft.includeDocument = true
        initialDraft.prepareDefaultContent()
        initialDraft.materialContext = FeedbackMaterialContext(
            document: "# Cross-Locale Retry\n\n```mermaid\ngraph TD; A-->B;\n```\n",
            sample: nil,
            originalURL: nil,
            provenance: "live",
            displayName: "locale-retry.md"
        )
        XCTAssertTrue(initialDraft.isUsingAutoGeneratedDefaultNotes)
        let stagedEnglishNotes = initialDraft.notes
        XCTAssertTrue(stagedEnglishNotes.contains("1.99.999"))

        let winEN = IncidentReportWindow(draft: initialDraft)
        openedWindows.append(winEN)
        winEN.openFeedback = { _ in }
        QS44MockURLProtocol.setHandler { _ in .failure(URLError(.notConnectedToInternet)) }
        winEN.attachmentClient = { self.makeAttachmentClient() }
        _ = winEN.window

        XCTAssertTrue(waitUntil(timeout: 5.0) { !winEN.isPreparingForTesting && winEN.isSubmitEnabledForTesting })
        winEN.triggerContinueForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            (try? FeedbackAttachmentJob.loadMetadataIfPresent(incident.id)) != nil && !winEN.isUploadingOrDeletingForTesting
        })

        let persisted = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        let originalKey = persisted.key
        let originalSHA = try XCTUnwrap(persisted.zipSHA256)
        XCTAssertEqual(persisted.notesAutoGenerated, true)
        XCTAssertEqual(persisted.notes, stagedEnglishNotes)

        winEN.window?.isReleasedWhenClosed = false
        winEN.close()

        // Switch active UI language to German and restore the persisted job.
        LocalizationManager.apply(languageCode: "de")
        let restoredDraft = persisted.draft()
        XCTAssertEqual(restoredDraft.notes, stagedEnglishNotes, "Restored journal notes must retain exact bytes across language change")
        XCTAssertTrue(restoredDraft.isUsingAutoGeneratedDefaultNotes, "Restored draft must retain auto-generated marker")
        restoredDraft.attachmentURL = persisted.zip
        restoredDraft.attachmentFingerprint = persisted.fingerprint
        restoredDraft.attachmentZipSHA256 = originalSHA
        restoredDraft.attachmentZipVerified = true
        restoredDraft.preparedAttachmentJobKey = originalKey
        restoredDraft.restoredUpload = true

        let originalZipBytes = try persisted.readVerifiedZIP()
        let receipt = FeedbackAttachmentReceipt(
            id: String(repeating: "a", count: 64),
            url: nil,
            size: originalZipBytes.count,
            sha256: originalSHA,
            delete_token: String(repeating: "d", count: 64),
            expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
            visibility: "private",
            schema_version: 2
        )
        let receiptData = try JSONEncoder().encode(receipt)

        var uploadedKeys: [String] = []
        var uploadedSHAs: [String] = []
        var openedDrafts: [IncidentDraft] = []
        QS44MockURLProtocol.setHandler { req in
            let urlStr = req.url?.absoluteString ?? ""
            if urlStr.contains("/feedback/uploads") {
                if req.httpMethod == "GET" {
                    return .success((404, Data()))
                }
                if req.httpMethod == "POST" {
                    uploadedKeys.append(req.value(forHTTPHeaderField: "X-Upload-Key") ?? "")
                    uploadedSHAs.append(req.value(forHTTPHeaderField: "X-Content-SHA256") ?? "")
                    return .success((200, receiptData))
                }
            }
            return .success((404, Data()))
        }

        let winDE = IncidentReportWindow(draft: restoredDraft)
        openedWindows.append(winDE)
        winDE.openFeedback = { openedDrafts.append($0) }
        winDE.attachmentClient = { self.makeAttachmentClient() }
        _ = winDE.window

        XCTAssertTrue(waitUntil(timeout: 5.0) { !winDE.isPreparingForTesting && winDE.isSubmitEnabledForTesting })
        winDE.triggerContinueForTesting()

        XCTAssertTrue(waitUntil(timeout: 5.0) { !openedDrafts.isEmpty && !winDE.isUploadingOrDeletingForTesting })
        let updatedMeta = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        XCTAssertEqual(uploadedKeys, [originalKey], "F-01: Must upload with exact original key")
        XCTAssertEqual(uploadedSHAs, [originalSHA], "F-01: Must upload exact original verified ZIP digest")
        XCTAssertEqual(updatedMeta.key, originalKey, "F-01: Must reuse original attachment key without existingJobConflict")
        XCTAssertEqual(updatedMeta.zipSHA256, originalSHA, "F-01: Must reuse original verified ZIP digest")
        XCTAssertEqual(openedDrafts.count, 1)
        XCTAssertEqual(openedDrafts.first?.preparedAttachmentJobKey, originalKey)

        // Separately turn diagnostics OFF after restoring in German -> generated App version MUST be removed!
        let optOutDraft = persisted.draft()
        XCTAssertTrue(optOutDraft.isUsingAutoGeneratedDefaultNotes)
        optOutDraft.includeDiagnostics = false
        XCTAssertFalse(optOutDraft.notes.contains("1.99.999"), "F-01: Explicit diagnostics opt-out must strip generated App version")
        XCTAssertFalse(optOutDraft.finalReportText.contains("1.99.999"))
    }

    // MARK: - F-02 (P2): Closing the original notice cancels a retried document open

    @MainActor
    func testF02_ClosingOriginalNoticeCancelsRetriedDocumentOpenWithoutDisturbingDiagramWaiter() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f02.md")
        try "Small document\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)

        let retryProbeEntered = DispatchSemaphore(value: 0)
        let releaseRetryProbe = DispatchSemaphore(value: 0)
        var probeCallCount = 0
        var hostLaunchCount = 0
        vc.readingLimitRecheckForTesting = { _ in
            probeCallCount += 1
            if probeCallCount == 1 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            retryProbeEntered.signal()
            _ = releaseRetryProbe.wait(timeout: .now() + 5.0)
            return 128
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

        // 1. Mount document-read Open in FluxMarkdown notice and trigger first probe (which fails).
        vc.attachOpenNoticeForTesting()
        let originalNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first)
        originalNotice.performPrimaryRecoveryForTesting()

        // Wait for the separate `preflight-size` recovery notice to appear.
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            vc.currentAllNoticesForTesting().contains { $0.noticeGroupKey == "preflight-size" }
        })
        let preflightNotice = try XCTUnwrap(
            vc.currentAllNoticesForTesting().first { $0.noticeGroupKey == "preflight-size" }
        )

        // 2. Click Try Again on `preflight-size`, gating the second size probe.
        preflightNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(retryProbeEntered.wait(timeout: .now() + 5.0), .success)

        // 3. Attach an independent diagram waiter sharing the same physical probe.
        var diagramOutcome: DiagramOpenPreflightOutcome?
        vc.runDiagramPreflightForTesting { diagramOutcome = $0 }

        // 4. Close the ORIGINAL Open notice BEFORE releasing the retried probe.
        originalNotice.triggerCloseForTesting()
        releaseRetryProbe.signal()

        XCTAssertTrue(waitUntil(timeout: 3.0) { diagramOutcome != nil })
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))

        XCTAssertEqual(hostLaunchCount, 0, "F-02: Closing original notice must cancel retried host open")
        XCTAssertFalse(
            vc.currentAllNoticesForTesting().contains { $0.noticeGroupKey == "preflight-size" },
            "F-02: Cancelled retry must not mount a replacement preflight error notice"
        )
        if case .allowHost = diagramOutcome {
            // Expected: concurrent diagram waiter unaffected!
        } else {
            XCTFail("F-02: Independent diagram waiter must succeed; got \(String(describing: diagramOutcome))")
        }
    }

    // MARK: - F-03 (P2): Cancelled preference update must not become baseline for later font-only change

    @MainActor
    func testF03_CancelledPreferenceUpdateDoesNotBecomeBaselineForLaterFontChange() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f03.md")
        try "```swift\nlet x = 1\n```\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.renderTimeoutIntervalForTesting = 0.08
        vc.maxSelectionDeferralCyclesForTesting = 1

        var hasSelection = false
        var renderCallCount = 0
        var setFontSizeCallCount = 0
        var lastRenderShowCopyButtons: Bool?
        var lastRenderFontSize: Double?

        vc.evalScriptRunnerForTesting = { script, completion in
            if script.contains("quickLookFollowStatus") {
                completion(["hasSelectionOrCopy": hasSelection, "paused": false], nil)
            } else if script.contains("cancelPendingRender") {
                completion(["cancelled": true, "committed": false], nil)
            } else if script.contains("window.setFontSize(") {
                setFontSizeCallCount += 1
                completion(true, nil)
            } else {
                completion(nil, nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { script, completion in
            if script.contains("window.renderMarkdown(") {
                renderCallCount += 1
                if script.contains("\"showCopyButtons\":false") {
                    lastRenderShowCopyButtons = false
                } else if script.contains("\"showCopyButtons\":true") {
                    lastRenderShowCopyButtons = true
                }
                if let range = script.range(of: "\"fontSize\":") {
                    let tail = script[range.upperBound...]
                    let numStr = String(tail.prefix { $0.isNumber || $0 == "." })
                    lastRenderFontSize = Double(numStr)
                }
                if hasSelection {
                    // Simulate JS deferring the render while text stays selected.
                    return
                }
                completion(.success(["status": ["status": "completed"]]))
                return
            }
            completion(.success(true))
        }

        // 1. Initial committed render with copy buttons ON, fontSize = 16.
        isolation.preference.showCopyButtons = true
        isolation.preference.baseFontSize = 16.0
        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderCallCount == 1 && !vc.isRenderBusyForTesting })
        XCTAssertTrue(vc.effectiveBlockCopyEnabledForTesting)

        // 2. Keep text selected and turn copy buttons OFF in the shared preference store.
        hasSelection = true
        isolation.preference.showCopyButtons = false
        let (copyOffSnap, copyOffRev) = isolation.preference.cachedSharedSnapshotWithRevision()
        vc.triggerReconcileRefreshedPreferencesForTesting(copyOffSnap, revision: copyOffRev)
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderCallCount == 2 })

        // Wait for deadline + cancelPendingRender -> selection-deferred notice, render no longer busy.
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            !vc.isRenderBusyForTesting && vc.currentAllNoticesForTesting().contains {
                $0.incidentForTesting.stage == "selection-deferred"
            }
        })
        XCTAssertTrue(vc.effectiveBlockCopyEnabledForTesting, "Committed DOM still has copy buttons enabled")

        // Repeated poll of the same suppressed revision while selection stays active must NOT spin.
        vc.triggerReconcileRefreshedPreferencesForTesting(copyOffSnap, revision: copyOffRev)
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        XCTAssertEqual(renderCallCount, 2, "Unchanged suppressed preference revision must not retry in a loop")

        // 3. Clear selection and deliver a font-only change (copy buttons STILL false, fontSize = 20).
        hasSelection = false
        isolation.preference.baseFontSize = 20.0
        let (fontChangedSnap, fontChangedRev) = isolation.preference.cachedSharedSnapshotWithRevision()
        vc.triggerReconcileRefreshedPreferencesForTesting(fontChangedSnap, revision: fontChangedRev)

        XCTAssertTrue(waitUntil(timeout: 3.0) { renderCallCount == 3 && !vc.isRenderBusyForTesting })
        XCTAssertEqual(setFontSizeCallCount, 0, "F-03: Must NOT shortcut to window.setFontSize when showCopyButtons is still uncommitted")
        XCTAssertEqual(lastRenderShowCopyButtons, false, "F-03: Full render must apply unapplied showCopyButtons=false")
        XCTAssertEqual(lastRenderFontSize, 20.0, "F-03: Full render must also apply the new fontSize=20")
        XCTAssertFalse(vc.effectiveBlockCopyEnabledForTesting, "F-03: Committed block copy state must reflect copy-off after full render")
    }

    // MARK: - F-04 (P2): HTML export must not succeed with empty <img src=""> when conditional <source> backfill exceeds budget

    func testF04_HTMLExportRejectsConditionalPictureWhenFallbackBackfillExceedsBudget() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f04-pic", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let widePNG = dir.appendingPathComponent("wide.png")
        let smallPNG = dir.appendingPathComponent("small.png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: UInt8(0xAB), count: 64))
        try pngBytes.write(to: widePNG)
        try pngBytes.write(to: smallPNG)

        let wideCanonical = widePNG.standardizedFileURL.resolvingSymlinksInPath()
        let wideKey = "local-md://" + (wideCanonical.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? wideCanonical.path)
        let smallCanonical = smallPNG.standardizedFileURL.resolvingSymlinksInPath()
        let smallKey = "local-md://" + (smallCanonical.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? smallCanonical.path)

        let handler = LocalSchemeHandler()
        handler.allowedFileURLs = [widePNG, smallPNG]
        let snapshot = handler.currentAuthorizedResourcesSnapshot()

        let templateHTML = "<picture><source media=\"(min-width: 800px)\" srcset=\"__S0__\"><img src=\"__S1__\"></picture>"
        let expectedURI = "data:image/png;base64," + pngBytes.base64EncodedString()
        let pkg = HTMLExportPackage(
            html: templateHTML,
            slots: [
                ExportImageSlot(
                    token: "__S0__",
                    attribute: "srcset",
                    required: false,
                    candidates: [ExportImageCandidate(url: wideKey, descriptor: nil, isLocal: true, fragment: nil, selected: true)],
                    groupId: "picture-0"
                ),
                ExportImageSlot(
                    token: "__S1__",
                    attribute: "src",
                    required: true,
                    candidates: [ExportImageCandidate(url: smallKey, descriptor: nil, isLocal: true, fragment: nil, selected: false)],
                    groupId: "picture-0"
                ),
            ]
        )

        let baseWithoutTokens = templateHTML.utf8.count - "__S0__".utf8.count - "__S1__".utf8.count
        let oneCopyCap = baseWithoutTokens + expectedURI.utf8.count + 8
        let twoCopyCap = baseWithoutTokens + (expectedURI.utf8.count * 2) + 8

        let readOnlyWide: (AuthorizedLocalResource, Int, (() -> Bool)?) throws -> Data = { resource, _, _ in
            if resource.canonicalURL == wideCanonical { return pngBytes }
            throw CocoaError(.fileReadNoSuchFile)
        }

        // Budget allows only ONE copy -> MUST fail with .budgetExceeded rather than returning src="".
        let tightRes = HTMLExportAssembler.assemble(
            package: pkg,
            snapshot: snapshot,
            maxTotalOutputBytes: oneCopyCap,
            readResource: readOnlyWide
        )
        if case .failure(.budgetExceeded) = tightRes {
            // Expected!
        } else {
            XCTFail("F-04: Expected .budgetExceeded when conditional <picture> fallback backfill cannot fit; got \(tightRes)")
        }

        // Raising the cap to fit both copies -> MUST succeed with populated unconditional fallback.
        let roomyRes = HTMLExportAssembler.assemble(
            package: pkg,
            snapshot: snapshot,
            maxTotalOutputBytes: twoCopyCap,
            readResource: readOnlyWide
        )
        guard case .success(let html) = roomyRes else {
            return XCTFail("F-04: Expected success when budget fits both copies; got \(roomyRes)")
        }
        XCTAssertTrue(html.contains("srcset=\"\(expectedURI)\""))
        XCTAssertTrue(html.contains("src=\"\(expectedURI)\""), "F-04: Populated fallback must be written when within budget")
    }

    // MARK: - F-05 (P2): Successful browser retry with tracking pending retires stale direct-launch fallback

    @MainActor
    func testF05_SuccessfulBrowserRetryWithTrackingPendingRetiresDirectLaunchFallbackOnly() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = { true }

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        IncidentNotice.setDocumentToken(UUID(), for: hostView)

        let docIncident = ErrorFeedback.capture(.fileRead, stage: "open-doc", useCachedPreferences: true)
        let docNotice = IncidentNotice.attach(
            to: hostView,
            incident: docIncident,
            guidance: "Could not open document.",
            recoveryTitle: "Try Again",
            recovery: {},
            dismissesOnRecovery: false
        )

        // Control: an unrelated failed Review fallback for a different incident must stay intact.
        let controlDraft = IncidentDraft(ErrorFeedback.capture(.mermaid, stage: "review-control", useCachedPreferences: true))
        IncidentNotice.fallback(in: hostView, draft: controlDraft, unconfirmed: false, transport: .hostReview)

        var directCallCount = 0
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, completion in
            directCallCount += 1
            if directCallCount == 1 {
                completion(.failed)
            } else {
                completion(.confirmedTrackingPending)
            }
        }
        var trackingRetryCalls = 0
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = { _, completion in
            trackingRetryCalls += 1
            completion(.confirmed)
        }

        // 1. Direct report fails -> direct-launch failure fallback mounts.
        docNotice.triggerReportForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            hostView.subviews.compactMap { $0 as? IncidentNotice }.contains {
                $0.isFallbackOverlay && !$0.isTrackingPendingOverlay && $0.incidentForTesting.id == docIncident.id
            }
        })
        let directFallback = try XCTUnwrap(
            hostView.subviews.compactMap { $0 as? IncidentNotice }.first {
                $0.isFallbackOverlay && !$0.isTrackingPendingOverlay && $0.incidentForTesting.id == docIncident.id
            }
        )

        // 2. Retry direct report from that fallback -> browser opens, tracking pending!
        directFallback.triggerReportForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            hostView.subviews.compactMap { $0 as? IncidentNotice }.contains {
                $0.isTrackingPendingOverlay && $0.incidentForTesting.id == docIncident.id
            }
        })
        XCTAssertFalse(
            hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0 === directFallback },
            "F-05: Obsolete direct-launch failure fallback must be retired once browser opening succeeds with tracking pending"
        )
        let trackingOverlay = try XCTUnwrap(
            hostView.subviews.compactMap { $0 as? IncidentNotice }.first {
                $0.isTrackingPendingOverlay && $0.incidentForTesting.id == docIncident.id
            }
        )

        // 3. Confirm tracking via Try Again -> ZERO additional browser launches, tracking overlay closes,
        // stale direct-launch failure does NOT resurface, original notice and unrelated review fallback remain!
        trackingOverlay.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            !hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0 === trackingOverlay }
        })
        XCTAssertEqual(directCallCount, 2, "F-05: Tracking retry must not trigger another browser call")
        XCTAssertEqual(trackingRetryCalls, 1)

        let remaining = hostView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertFalse(
            remaining.contains { $0.isFallbackOverlay && !$0.isTrackingPendingOverlay && $0.incidentForTesting.id == docIncident.id },
            "F-05: Stale direct-launch failure must NOT resurface after tracking confirms"
        )
        XCTAssertTrue(
            remaining.contains { $0 === docNotice },
            "F-05: Original document notice must remain available"
        )
        XCTAssertTrue(
            remaining.contains { $0.isFallbackOverlay && !$0.isTrackingPendingOverlay && $0.incidentForTesting.id == controlDraft.incident.id },
            "F-05: Independent review fallback for another incident must remain intact"
        )
    }

    // MARK: - F-06 (P2): Reveal in Finder cancels on notice dismissal and removes notice on success

    @MainActor
    func testF06_HandoffRevealInFinderCancelsOnDismissAndRemovesNoticeOnSuccess() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f06-handoff.md")
        try "# Handoff\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        IncidentNotice.setDocumentToken(UUID(), for: hostView)

        // Case A: Close notice while inspection is pending -> .exists must NOT activate Finder or add notice.
        let gateA = DispatchSemaphore(value: 0)
        var activationsA = 0
        IncidentNotice.revealInspectorForTesting = { _ in
            _ = gateA.wait(timeout: .now() + 5.0)
            return .exists
        }
        IncidentNotice.revealActivateViewerForTesting = { _ in activationsA += 1 }

        let noticeA = IncidentNotice.attachDocumentHandoffFailure(
            to: hostView,
            incident: ErrorFeedback.capture(.fileRead, stage: "open-document", useCachedPreferences: true),
            fileURL: fileURL
        )
        noticeA.performPrimaryRecoveryForTesting()
        noticeA.triggerCloseForTesting()
        gateA.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))

        XCTAssertEqual(activationsA, 0, "F-06: Closing open-document notice must cancel Finder activation")
        XCTAssertTrue(hostView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty)

        // Case B: Close notice while inspection is pending -> .missingFile and timeout must NOT create reveal-finder notice.
        let gateB = DispatchSemaphore(value: 0)
        IncidentNotice.revealInspectorForTesting = { _ in
            _ = gateB.wait(timeout: .now() + 5.0)
            return .missingFile(parentDirectory: fileURL.deletingLastPathComponent(), error: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)))
        }
        let noticeB = IncidentNotice.attachDocumentHandoffFailure(
            to: hostView,
            incident: ErrorFeedback.capture(.fileRead, stage: "open-document", useCachedPreferences: true),
            fileURL: fileURL
        )
        noticeB.performPrimaryRecoveryForTesting()
        noticeB.triggerCloseForTesting()
        gateB.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertTrue(hostView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty, "F-06: Late missingFile after close must not add reveal-finder notice")

        DocumentFinderReveal.defaultTimeoutForTesting = 0.06
        let gateTimeout = DispatchSemaphore(value: 0)
        defer { gateTimeout.signal() }
        IncidentNotice.revealInspectorForTesting = { _ in
            _ = gateTimeout.wait(timeout: .now() + 5.0)
            return .exists
        }
        let noticeTimeout = IncidentNotice.attachDocumentHandoffFailure(
            to: hostView,
            incident: ErrorFeedback.capture(.fileRead, stage: "open-document", useCachedPreferences: true),
            fileURL: fileURL
        )
        noticeTimeout.performPrimaryRecoveryForTesting()
        noticeTimeout.triggerCloseForTesting()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertTrue(hostView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty, "F-06: Late timeout after close must not add reveal-finder notice")

        // Case C: Keep notice open -> .exists activates Finder once and removes ONLY the open-document notice.
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        var activationsC = 0
        IncidentNotice.revealInspectorForTesting = { _ in .exists }
        IncidentNotice.revealActivateViewerForTesting = { _ in activationsC += 1 }

        let underlyingNotice = IncidentNotice.attach(
            to: hostView,
            incident: ErrorFeedback.capture(.images, stage: "images", useCachedPreferences: true),
            guidance: "Underlying image notice.",
            recoveryTitle: "Reload",
            recovery: {},
            dismissesOnRecovery: false,
            preserveOtherKinds: true
        )
        let noticeC = IncidentNotice.attachDocumentHandoffFailure(
            to: hostView,
            incident: ErrorFeedback.capture(.fileRead, stage: "open-document", useCachedPreferences: true),
            fileURL: fileURL
        )
        noticeC.performPrimaryRecoveryForTesting()

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            activationsC == 1 && !hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0 === noticeC }
        }, "F-06: Successful Reveal in Finder must remove obsolete open-document notice")
        XCTAssertEqual(activationsC, 1)
        XCTAssertTrue(hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0 === underlyingNotice })
        XCTAssertFalse(underlyingNotice.isHidden, "F-06: Underlying notice must be revealed after removing open-document notice")
    }

    // MARK: - F-07 (P2): Quick Look routes scheme-relative web links to HTTPS opener

    @MainActor
    func testF07_QuickLookRoutesSchemeRelativeWebLinksToHTTPSOpenerAndRejectsMalformed() {
        let vc = makeIsolatedController()
        _ = vc.view
        defer { vc.viewWillDisappear() }

        var openedURLs: [URL] = []
        vc.externalURLOpenerForTesting = { url in
            openedURLs.append(url)
            return true
        }

        // Valid scheme-relative web link -> normalized to HTTPS and opened directly, no failure notice.
        vc.triggerLinkClickForTesting("//example.org/guide?q=1#part")
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://example.org/guide?q=1#part"])
        XCTAssertFalse(
            vc.currentAllNoticesForTesting().contains { $0.failureKind == .link },
            "F-07: Valid scheme-relative web link must not attach a link failure notice"
        )

        // Malformed scheme-relative links -> never opened, contextual `.link` Copy Link notice attached.
        vc.triggerLinkClickForTesting("///etc/passwd")
        vc.triggerLinkClickForTesting("//[::1")
        XCTAssertEqual(openedURLs.count, 1, "F-07: Malformed scheme-relative URLs must not invoke browser opener")
        XCTAssertTrue(
            vc.currentAllNoticesForTesting().contains { $0.failureKind == .link && $0.incidentForTesting.stage == "open-link" },
            "F-07: Malformed scheme-relative links must surface contextual open-link Copy Link recovery"
        )

        // Genuine local link -> still routes to local-file recovery without calling external opener.
        for n in vc.currentAllNoticesForTesting() { n.removeFromSuperview() }
        vc.triggerLinkClickForTesting("docs/guide.md")
        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.failureKind == .link })
    }

    // MARK: - F-08 (P2): Reload stall backoff uses monotonic elapsed clock, unaffected by wall-clock jumps

    @MainActor
    func testF08_ReloadStallBackoffUsesMonotonicClockForTimeoutsAndUnstableResamples() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f08.md")
        try "line 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.physicalReloadTracker = PreviewViewController.PhysicalReloadSlotTracker()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.fileReadTimeoutIntervalForTesting = 0.08
        vc.evalScriptRunnerForTesting = { script, completion in
            if script.contains("quickLookFollowStatus") {
                completion(["hasSelectionOrCopy": false, "paused": false], nil)
            } else {
                completion(nil, nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { _, completion in
            completion(.success(["status": ["status": "completed"]]))
        }

        var monotonicNow: TimeInterval = 1_000.0
        vc.monotonicTimeProviderForTesting = { monotonicNow }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isRenderBusyForTesting })

        // Enter Follow mode and let initial forced Follow read complete.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isFileReadInFlightForTesting && !vc.isRenderBusyForTesting })

        // Subtest A: Timeout on 1 automatic read sets monotonic backoff (~0.08s = min(readTimeout, 2.0)).
        let stallGate = DispatchSemaphore(value: 0)
        let stallExited = DispatchSemaphore(value: 0)
        var readerCalls = 0
        vc.reloadFileReaderForTesting = { url, _, _, _, _, _, _, _ in
            readerCalls += 1
            if readerCalls == 1 {
                defer { stallExited.signal() }
                _ = stallGate.wait(timeout: .now() + 5.0)
                throw CocoaError(.userCancelled)
            }
            return try PreviewFileReader.readTail(url, window: MarkdownPreviewPolicy.previewLimit)
        }

        let firstOutcome = expectation(description: "timeout")
        var timeoutResult: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome in
            timeoutResult = outcome
            firstOutcome.fulfill()
        }
        wait(for: [firstOutcome], timeout: 3.0)
        XCTAssertEqual(timeoutResult, .failed)
        stallGate.signal()
        XCTAssertEqual(stallExited.wait(timeout: .now() + 3.0), .success)
        // Wait for the released physical slot to clear on the background queue before polling again.
        let pathKey = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            let acquired = vc.physicalReloadTracker.tryAcquire(pathKey: pathKey)
            if acquired { vc.physicalReloadTracker.release(pathKey: pathKey) }
            return acquired
        })

        try "line 1\nline 2\n".write(to: fileURL, atomically: true, encoding: .utf8)

        // While monotonic clock has NOT advanced past backoff, automatic poll is cancelled (normal backoff works).
        let blockedExp = expectation(description: "blocked by backoff")
        var blockedResult: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome in
            blockedResult = outcome
            blockedExp.fulfill()
        }
        wait(for: [blockedExp], timeout: 2.0)
        XCTAssertEqual(blockedResult, .cancelled)
        XCTAssertEqual(readerCalls, 1)

        // Advance ONLY the monotonic clock past the backoff window -> automatic poll immediately succeeds!
        monotonicNow += 3.0
        let recoveredExp = expectation(description: "recovered after monotonic advance")
        var recoveredResult: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome in
            recoveredResult = outcome
            recoveredExp.fulfill()
        }
        wait(for: [recoveredExp], timeout: 3.0)
        XCTAssertEqual(recoveredResult, .succeeded)
        XCTAssertEqual(readerCalls, 2)
        XCTAssertEqual(vc.pendingMarkdownForTesting, "line 1\nline 2\n")

        // Subtest B: Exhaust unstable resamples -> backoff is also monotonic and expires once monotonicNow advances.
        let unstableRev = try PreviewFileReader.revision(at: fileURL)
        var unstableCalls = 0
        vc.reloadFileReaderForTesting = { url, _, _, _, _, _, _, _ in
            unstableCalls += 1
            if unstableCalls <= 4 {
                return PreviewFileReader.Snapshot(
                    content: "torn",
                    isTruncated: false,
                    revision: unstableRev,
                    tailTruncatedOrReplaced: true
                )
            }
            return try PreviewFileReader.readTail(url, window: MarkdownPreviewPolicy.previewLimit)
        }
        let exhaustExp = expectation(description: "unstable exhausted")
        var exhaustResult: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome in
            exhaustResult = outcome
            exhaustExp.fulfill()
        }
        wait(for: [exhaustExp], timeout: 5.0)
        XCTAssertEqual(exhaustResult, .failed)

        // Before monotonic advance, non-forced poll is gated by monotonic backoff.
        let stillBlockedExp = expectation(description: "unstable backoff active")
        var stillBlockedResult: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome in
            stillBlockedResult = outcome
            stillBlockedExp.fulfill()
        }
        wait(for: [stillBlockedExp], timeout: 2.0)
        XCTAssertEqual(stillBlockedResult, .cancelled)

        // Advance monotonic clock past 2s backoff -> automatic poll succeeds cleanly!
        try "line 1\nline 2\nline 3\n".write(to: fileURL, atomically: true, encoding: .utf8)
        monotonicNow += 5.0
        let postUnstableExp = expectation(description: "post-unstable recovered")
        var postUnstableResult: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome in
            postUnstableResult = outcome
            postUnstableExp.fulfill()
        }
        wait(for: [postUnstableExp], timeout: 3.0)
        XCTAssertEqual(postUnstableResult, .succeeded)
        XCTAssertEqual(vc.pendingMarkdownForTesting, "line 1\nline 2\nline 3\n")
    }

    // MARK: - F-09 (P2): Telemetry clamps impossible future deadlines without sliding & uses monotonic broker cooldown

    func testF09_TelemetryClampsFutureDeadlinesOnceAndUsesMonotonicBrokerCooldown() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09-telemetry", isDirectory: true)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [QS44MockURLProtocol.self]

        let baseT = Date(timeIntervalSince1970: 1_780_000_000)
        let aheadT = baseT.addingTimeInterval(48 * 3600)

        // 1. Offline attempt with wall clock 48 hours ahead writes `nextAttempt = baseT + 49h`.
        let offlineAttempted = expectation(description: "offline upload attempt from store1")
        let offlineOnceLock = NSLock()
        var offlineFulfilled = false
        QS44MockURLProtocol.setHandler { _ in
            offlineOnceLock.lock()
            let shouldFulfill = !offlineFulfilled
            offlineFulfilled = true
            offlineOnceLock.unlock()
            if shouldFulfill { offlineAttempted.fulfill() }
            return .failure(URLError(.notConnectedToInternet))
        }
        let store1 = UsageTelemetry(directory: dir, configuration: cfg)
        store1.clockForTesting = { aheadT }
        let snap1 = try XCTUnwrap(store1.readSnapshot())
        store1.record(source: "app", seconds: 10, views: 1, installationID: snap1.installationID, now: aheadT, uploadNow: aheadT)
        wait(for: [offlineAttempted], timeout: 5.0)
        // Drain store1's serial queue after its URLSession task has invoked the offline handler
        // so store1 can never deliver a late request to store2's handler.
        let flushAhead = expectation(description: "offline flush at t+48h")
        store1.flush(now: aheadT) { _ in flushAhead.fulfill() }
        wait(for: [flushAhead], timeout: 5.0)
        store1.drainQueueForTesting()

        // Verify raw persisted state carries the impossible +49h deadline.
        let countersURL = dir.appendingPathComponent("counters.json")
        let rawBefore = try JSONDecoder().decode(UsageTelemetryState.self, from: Data(contentsOf: countersURL))
        XCTAssertGreaterThan(rawBefore.nextAttempt, baseT.addingTimeInterval(48 * 3600))

        // 2. Correct clock back to `baseT` and restart with a fresh UsageTelemetry instance.
        var currentWall = baseT
        var currentUptime: TimeInterval = 500.0
        var brokerWakeCount = 0
        var uploadAttempts = 0
        QS44MockURLProtocol.setHandler { req in
            uploadAttempts += 1
            let bodyData: Data = {
                if let direct = req.httpBody { return direct }
                guard let stream = req.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var collected = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    collected.append(buf, count: n)
                }
                return collected
            }()
            var accepted: [String: Int] = [:]
            var lifecycleAck: [String: Any]?
            if let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                if let snaps = json["snapshots"] as? [[String: Any]] {
                    for s in snaps {
                        if let bid = s["bucket_id"] as? String, let seq = s["sequence"] as? Int {
                            accepted[bid] = seq
                        }
                    }
                }
                if let lc = json["lifecycle"] as? [String: Any], let eid = lc["event_id"] as? String {
                    lifecycleAck = ["event_id": eid, "status": "accepted"]
                }
            }
            var respObj: [String: Any] = ["accepted": accepted]
            if let lifecycleAck { respObj["lifecycle_ack"] = lifecycleAck }
            let respBytes = (try? JSONSerialization.data(withJSONObject: respObj)) ?? Data("{}".utf8)
            return .success((200, respBytes))
        }

        let store2 = UsageTelemetry(directory: dir, configuration: cfg)
        store2.clockForTesting = { currentWall }
        store2.monotonicClockForTesting = { currentUptime }
        store2.brokerFlushHandlerForTesting = { done in
            brokerWakeCount += 1
            done(true)
        }

        // Record at corrected time `baseT` -> clamps persisted `nextAttempt` ONCE to `baseT + 3600s`.
        let snap2 = try XCTUnwrap(store2.readSnapshot())
        store2.record(source: "app", seconds: 5, views: 1, installationID: snap2.installationID, now: currentWall, uploadNow: currentWall)
        store2.drainQueueForTesting()

        let clamped = try JSONDecoder().decode(UsageTelemetryState.self, from: Data(contentsOf: countersURL))
        XCTAssertEqual(clamped.nextAttempt.timeIntervalSince1970, baseT.addingTimeInterval(3600).timeIntervalSince1970, accuracy: 1.0)

        // Repeated checks at t+10m, t+30m, t+59m keep normal 1-hour throttle AND never slide deadline forward!
        for minutes in [10.0, 30.0, 59.0] {
            currentWall = baseT.addingTimeInterval(minutes * 60)
            currentUptime += 120
            store2.wakeUploadBrokerForTesting()
            let checkExp = expectation(description: "flush at +\(Int(minutes))m")
            var ok = true
            store2.flush(now: currentWall) { res in
                ok = res
                checkExp.fulfill()
            }
            wait(for: [checkExp], timeout: 3.0)
            XCTAssertFalse(ok, "F-09: Normal 1-hour throttle must still hold at +\(Int(minutes))m")
            XCTAssertEqual(brokerWakeCount, 0)
            let checkState = try JSONDecoder().decode(UsageTelemetryState.self, from: Data(contentsOf: countersURL))
            XCTAssertEqual(
                checkState.nextAttempt.timeIntervalSince1970,
                baseT.addingTimeInterval(3600).timeIntervalSince1970,
                accuracy: 1.0,
                "F-09: Repeated checks must never slide clamped deadline forward"
            )
        }

        // At t+1h -> broker wake fires AND monotonic cooldown gates immediate duplicate wake even if wall clock moves!
        currentWall = baseT.addingTimeInterval(3600)
        currentUptime += 120
        store2.wakeUploadBrokerForTesting()
        store2.drainQueueForTesting()
        XCTAssertEqual(brokerWakeCount, 1, "F-09: Broker must become due at +1h instead of waiting +49h")

        // Roll wall clock backward slightly, advance monotonic clock 61s -> broker cooldown still expires monotonically!
        currentWall = baseT.addingTimeInterval(3600)
        currentUptime += 30
        store2.wakeUploadBrokerForTesting()
        store2.drainQueueForTesting()
        XCTAssertEqual(brokerWakeCount, 1, "Monotonic 60s broker cooldown still active at +30s")

        currentUptime += 35
        store2.wakeUploadBrokerForTesting()
        store2.drainQueueForTesting()
        XCTAssertEqual(brokerWakeCount, 2, "F-09: Monotonic broker cooldown expires after 60s elapsed")

        // Now flush at t+1h -> uploader succeeds!
        let dueExp = expectation(description: "flush due at +1h")
        var dueResult = false
        store2.flush(now: currentWall) { res in
            dueResult = res
            dueExp.fulfill()
        }
        wait(for: [dueExp], timeout: 5.0)
        XCTAssertTrue(dueResult, "F-09: Upload must succeed once normal 1-hour interval elapses")
        XCTAssertEqual(uploadAttempts, 1)

        // Verify v4RetryAfter clamping directly as well.
        var stateV4 = UsageTelemetryState()
        stateV4.v4RetryAfter = baseT.addingTimeInterval(72 * 3600)
        stateV4.pruneExpired(at: baseT)
        XCTAssertEqual(
            stateV4.v4RetryAfter.timeIntervalSince1970,
            baseT.addingTimeInterval(86400).timeIntervalSince1970,
            accuracy: 1.0
        )
    }

    // MARK: - F-10 (P3): BOM-only tail window preserves YAML front matter while mid-line cut suppresses it

    @MainActor
    func testF10_BOMOnlyTailWindowPreservesFrontMatterWhileMidLineCutSuppressesIt() throws {
        let frontMatter = "---\ntitle: Demo\n---\n# Hello\n"
        let body = String(repeating: "a", count: 512) + "\n"
        let fullText = frontMatter + body

        // UTF-16LE with 2-byte BOM: window == exact encoded payload bytes (excluding 2-byte BOM).
        let utf16URL = isolation.rootDirectory.appendingPathComponent("f10-utf16le.md")
        let utf16Payload = try XCTUnwrap(fullText.data(using: .utf16LittleEndian))
        var utf16FileData = Data([0xFF, 0xFE])
        utf16FileData.append(utf16Payload)
        try utf16FileData.write(to: utf16URL)

        let utf16Snap = try PreviewFileReader.readTail(utf16URL, window: utf16Payload.count)
        XCTAssertEqual(utf16Snap.startByte, 2, "Raw byte offset stays accurate at BOM end")
        XCTAssertEqual(utf16Snap.leadingBOMBytes, 2)
        XCTAssertFalse(utf16Snap.omitsLeadingContent, "F-10: UTF-16LE BOM-only cut omits zero text")
        XCTAssertTrue(utf16Snap.content.hasPrefix(frontMatter))

        // UTF-32LE with 4-byte BOM: window == exact encoded payload bytes (excluding 4-byte BOM).
        let utf32URL = isolation.rootDirectory.appendingPathComponent("f10-utf32le.md")
        let utf32Payload = try XCTUnwrap(fullText.data(using: .utf32LittleEndian))
        var utf32FileData = Data([0xFF, 0xFE, 0x00, 0x00])
        utf32FileData.append(utf32Payload)
        try utf32FileData.write(to: utf32URL)

        let utf32Snap = try PreviewFileReader.readTail(utf32URL, window: utf32Payload.count)
        XCTAssertEqual(utf32Snap.startByte, 4, "Raw byte offset stays accurate at UTF-32 BOM end")
        XCTAssertEqual(utf32Snap.leadingBOMBytes, 4)
        XCTAssertFalse(utf32Snap.omitsLeadingContent, "F-10: UTF-32LE BOM-only cut omits zero text")
        XCTAssertTrue(utf32Snap.content.hasPrefix(frontMatter))

        // UTF-8 with 3-byte BOM: window == exact encoded payload bytes (excluding 3-byte BOM).
        let utf8URL = isolation.rootDirectory.appendingPathComponent("f10-utf8bom.md")
        let utf8Payload = Data(fullText.utf8)
        var utf8FileData = Data([0xEF, 0xBB, 0xBF])
        utf8FileData.append(utf8Payload)
        try utf8FileData.write(to: utf8URL)

        let utf8Snap = try PreviewFileReader.readTail(utf8URL, window: utf8Payload.count)
        XCTAssertEqual(utf8Snap.startByte, 3)
        XCTAssertEqual(utf8Snap.leadingBOMBytes, 3)
        XCTAssertFalse(utf8Snap.omitsLeadingContent, "F-10: UTF-8 BOM-only cut omits zero text")
        XCTAssertTrue(utf8Snap.content.hasPrefix(frontMatter))

        // Negative control: cutting inside a long line 0 (actual text skipped beyond BOM) MUST suppress front matter!
        let longFirstLine = String(repeating: "x", count: 600)
        let midLineURL = isolation.rootDirectory.appendingPathComponent("f10-midline-utf16le.md")
        let midLinePayload = try XCTUnwrap(longFirstLine.data(using: .utf16LittleEndian))
        var midLineData = Data([0xFF, 0xFE])
        midLineData.append(midLinePayload)
        try midLineData.write(to: midLineURL)

        let midLineSnap = try PreviewFileReader.readTail(midLineURL, window: midLinePayload.count - 100)
        XCTAssertEqual(midLineSnap.startLine, 0)
        XCTAssertGreaterThan(midLineSnap.startByte, 2)
        XCTAssertTrue(midLineSnap.omitsLeadingContent, "F-10: Mid-line cut on line 0 must still suppress front matter")

        // Verify PreviewViewController forwards `windowStartsAfterByteZero` accurately for BOM-only vs mid-line cuts!
        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)

        var capturedRenderScripts: [String] = []
        vc.asyncScriptRunnerForTesting = { script, completion in
            if script.contains("window.renderMarkdown(") {
                capturedRenderScripts.append(script)
            }
            completion(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { _, completion in
            completion(["ok": true, "status": "completed"], nil)
        }

        let prepExp = expectation(description: "prepare utf16")
        vc.preparePreviewOfFile(at: utf16URL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedRenderScripts.count == 1 && !vc.isRenderBusyForTesting })

        // Deliver BOM-only UTF-16LE tail snapshot via reload -> must NOT emit `windowStartsAfterByteZero`.
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in utf16Snap }
        let bomReloadExp = expectation(description: "bom-only reload")
        vc.triggerManualReloadForTesting { _ in bomReloadExp.fulfill() }
        wait(for: [bomReloadExp], timeout: 3.0)
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedRenderScripts.count == 2 && !vc.isRenderBusyForTesting })
        XCTAssertFalse(
            capturedRenderScripts[1].contains("\"windowStartsAfterByteZero\":true"),
            "F-10: BOM-only UTF-16LE tail must NOT set windowStartsAfterByteZero"
        )

        // Deliver mid-line UTF-16LE tail snapshot -> MUST emit `windowStartsAfterByteZero:true`.
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in midLineSnap }
        let midReloadExp = expectation(description: "mid-line reload")
        vc.triggerManualReloadForTesting { _ in midReloadExp.fulfill() }
        wait(for: [midReloadExp], timeout: 3.0)
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedRenderScripts.count == 3 && !vc.isRenderBusyForTesting })
        XCTAssertTrue(
            capturedRenderScripts[2].contains("\"windowStartsAfterByteZero\":true"),
            "F-10: Mid-line tail skipping real text on line 0 MUST set windowStartsAfterByteZero:true"
        )
    }
}
