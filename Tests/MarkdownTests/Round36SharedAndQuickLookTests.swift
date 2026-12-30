import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Custom URLProtocol mock for isolated Round 36 attachment upload/delete concurrency tests (QS-01, QS-02, QS-05).
private final class R36AttachmentMockProtocol: URLProtocol {
    private static let lock = NSLock()
    static var handler: ((URLRequest) -> (status: Int, body: Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
        guard let fn else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, body) = fn(req)
            let response = HTTPURLResponse(
                url: req.url ?? URL(string: "https://t.xykong.cc")!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 36 Wave R36-2 (Quick Look Extension, XPC Broker,
/// ShortcutProbe & Shared Core: QS-01..QS-19 + WR-02 native recovery routing).
final class Round36SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r36-shared")
        R36AttachmentMockProtocol.handler = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
        ErrorFeedback.alertPresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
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
        R36AttachmentMockProtocol.handler = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
        ErrorFeedback.alertPresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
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

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func waitSemaphoreAsync(_ semaphore: DispatchSemaphore, timeout: TimeInterval = 5.0) async -> DispatchTimeoutResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: semaphore.wait(timeout: .now() + timeout))
            }
        }
    }

    private func makeIsolatedController(sharedStore: SharedPreferenceStore? = nil) -> (PreviewViewController, AppearancePreference, SharedPreferenceStore) {
        let suite = "com.xykong.Markdown.test.r36.\(UUID().uuidString)"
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

    private func makeMockClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R36AttachmentMockProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func hexID(_ digit: String) -> String {
        String(repeating: digit, count: 64)
    }

    private func makeReceiptJSON(id: String, zipBytes: Data, visibility: String = "private") throws -> (FeedbackAttachmentReceipt, Data) {
        let sha = FeedbackAttachmentClient.digest(zipBytes)
        let token = String(repeating: "a", count: 64)
        let obj: [String: Any] = [
            "schema_version": 2,
            "id": id,
            "visibility": visibility,
            "size": zipBytes.count,
            "sha256": sha,
            "delete_token": token,
            "url": visibility == "public" ? "https://t.xykong.cc/feedback/files/\(id).zip" : NSNull(),
            "expires_at": 1_893_456_000,
        ]
        let data = try JSONSerialization.data(withJSONObject: obj)
        let receipt = try JSONDecoder().decode(FeedbackAttachmentReceipt.self, from: data)
        return (receipt, data)
    }


    // MARK: - QS-01 (P1): Completed DELETE(R1) must NOT discard replacement receipt R2


    // MARK: - QS-02 (P1): Suspended sender cannot POST after delete, and active send lease prevents premature discard


    // MARK: - QS-03 (P1): Closing busy report must NOT overwrite newer merged notes


    // MARK: - QS-04 (P2): Cached draft invalidates receipt after deletion through My Feedback


    // MARK: - QS-05 (P2): Post-upload inspection rejects conflicted/staged same-key metadata


    // MARK: - QS-06 (P2): Reopening verified ZIP via cached keyless draft preserves restoredSourceDocumentMissing


    // MARK: - QS-07 (P2): Second Find does NOT reuse stale search probe across size epoch drift

    @MainActor
    func testQS07_SecondFindAfterNewerOversizedObservationDoesNotReuseStaleSmallProbe() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("qs07.md")
        try "Small initial\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)

        var probeCount = 0
        let firstProbeEntered = DispatchSemaphore(value: 0)
        let releaseFirstProbe = DispatchSemaphore(value: 0)
        var launchedHost = 0

        vc.readingLimitRecheckForTesting = { _ in
            probeCount += 1
            if probeCount == 1 {
                firstProbeEntered.signal()
                _ = releaseFirstProbe.wait(timeout: .now() + 5)
                return 100 // stale small observation
            }
            return UInt64(BoundedFileReader.documentLimit) + 4096 // fresh oversized observation
        }
        vc.searchDocumentOutcomeOpener = { _, done in
            launchedHost += 1
            done(.confirmed)
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()

        // Pause Follow so Find triggers a paused-Follow size probe.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isFileReadInFlightForTesting })
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)

        // 1. Trigger Find #1 -> blocks in probe #1 (which will return stale small 100 bytes).
        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(firstProbeEntered.wait(timeout: .now() + 5), .success)

        // 2. Simulate an external oversized size observation advancing previewSizeObservationEpoch.
        vc.recordObservedFileSizeForTesting(UInt64(BoundedFileReader.documentLimit) + 4096)

        // 3. Trigger Find #2 -> MUST NOT attach to stale probe #1; must launch fresh probe #2.
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { probeCount >= 2 })
        releaseFirstProbe.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))

        XCTAssertEqual(launchedHost, 0, "QS-07: Stale small probe must NOT launch host app after newer oversized observation")
        XCTAssertTrue(vc.isObservedBeyondAppLimitForTesting)
    }

    // MARK: - QS-08 (P2): Diagram Save preflight enforces ONE monotonic deadline across epoch retries

    @MainActor
    func testQS08_DiagramPreflightEnforcesSingleMonotonicDeadlineAcrossRetries() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("qs08.md")
        try "```mermaid\ngraph TD\nA-->B\n```\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.fileReadTimeoutIntervalForTesting = 0.25

        var attempts = 0
        vc.readingLimitRecheckForTesting = { _ in
            attempts += 1
            // Each probe takes 0.18s (< 0.25s individually, but 2 probes = 0.36s > 0.25s total!).
            Thread.sleep(forTimeInterval: 0.18)
            if attempts == 1 {
                // Bump size epoch before probe #1 returns to force an epoch-drift retry.
                DispatchQueue.main.sync { vc.recordObservedFileSizeForTesting(200) }
            }
            return 200
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isFileReadInFlightForTesting })
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)

        var outcome: DiagramOpenPreflightOutcome?
        let exp = expectation(description: "diagram preflight")
        vc.runDiagramPreflightForTesting { res in
            outcome = res
            exp.fulfill()
        }
        wait(for: [exp], timeout: 4.0)

        if case .failed(let err) = outcome {
            XCTAssertEqual((err as NSError).code, Int(ETIMEDOUT),
                           "QS-08: Combined retries exceeding stage budget must fail with ETIMEDOUT, not allowHost")
        } else {
            XCTFail("QS-08: Expected ETIMEDOUT when combined probes exceed single stage deadline; got \(String(describing: outcome))")
        }
    }

    // MARK: - QS-09 (P2): Dismissing Open notice cancels its pending size check without disturbing diagram waiter

    @MainActor
    func testQS09_DismissingOpenNoticeCancelsItsPendingSizeCheck() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("qs09.md")
        try "Small doc\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)

        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        var hostLaunchCount = 0
        vc.readingLimitRecheckForTesting = { _ in
            probeEntered.signal()
            _ = releaseProbe.wait(timeout: .now() + 5)
            return 100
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

        // Mount an Open in FluxMarkdown notice, click its recovery (starts paused size probe),
        // then dismiss the notice BEFORE the probe finishes.
        vc.attachOpenNoticeForTesting()
        let notice = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.first)
        notice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 5), .success)

        // Attach a concurrent diagram preflight sharing the same physical probe; dismissing the
        // Open notice must cancel ONLY the open-reading waiter, preserving the diagram waiter!
        var diagramOutcome: DiagramOpenPreflightOutcome?
        vc.runDiagramPreflightForTesting { diagramOutcome = $0 }

        notice.triggerCloseForTesting()
        releaseProbe.signal()

        XCTAssertTrue(waitUntil(timeout: 3.0) { diagramOutcome != nil })
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        XCTAssertEqual(hostLaunchCount, 0, "QS-09: Late size result after notice dismissal must NOT launch host app")
        if case .allowHost = diagramOutcome {
            // Expected: diagram waiter survived dismissal of the unrelated Open notice!
        } else {
            XCTFail("QS-09: Independent diagram waiter must remain intact; got \(String(describing: diagramOutcome))")
        }
    }

    // MARK: - QS-10 (P2): Remote-only Markdown classifies as .none (not .confirmedLocal)

    func testQS10_ClassifyLocalImageCandidateFiltersNonLocalSchemes() {
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "![chart](https://example.org/chart.png)"),
            .none
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "![inline](data:image/png;base64,AA==)"),
            .none
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "<img src=\"http://example.org/a.png\">"),
            .none
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "![local](images/plot.png)\n![remote](https://example.org/a.png)"),
            .confirmedLocal
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.classifyLocalImageCandidate(in: "![abs](/tmp/plot.png)"),
            .confirmedLocal
        )
        // > 512 KiB remains .inconclusive
        let huge = "![chart](https://example.org/chart.png)\n" + String(repeating: "a", count: 520 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.classifyLocalImageCandidate(in: huge), .inconclusive)
    }

    // MARK: - QS-11 (P2): Paused Follow refreshes shared UI language labels without committing waiting tail content

    @MainActor
    func testQS11_PausedFollowRefreshesToolbarLanguageWithoutCommittingWaitingLines() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("qs11-prefs.plist")
        try (["uiLanguage": "en"] as NSDictionary).write(to: prefsURL)
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: true)

        let fileURL = isolation.rootDirectory.appendingPathComponent("qs11.md")
        try "Line 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController(sharedStore: store)
        defer { vc.viewWillDisappear() }
        vc.suppressRendererReadyForTesting = true
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.preferencePollMinIntervalForTesting = 0

        var renderedPayloads: [String] = []
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done([
                    "active": kCFBooleanTrue!,
                    "paused": kCFBooleanTrue!,
                    "selected": kCFBooleanFalse!,
                    "copying": kCFBooleanFalse!,
                ], nil)
            } else {
                done(nil, nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { script, done in
            renderedPayloads.append(script)
            done(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.webView?.stopLoading()

        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isFileReadInFlightForTesting })
        vc.setWebViewLoadedForTesting(true)
        let renderExp = expectation(description: "initial render")
        vc.renderCurrentModeForTesting { _ in renderExp.fulfill() }
        wait(for: [renderExp], timeout: 4.0)
        vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)

        // Append waiting line AND change shared UI language on disk to zh-Hans!
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        handle.write(Data("WAITING_LINE_MUST_NOT_COMMIT\n".utf8))
        try handle.synchronize()

        let countBefore = renderedPayloads.count
        // Advance mtime explicitly so fingerprint detects the external preference write.
        try (["uiLanguage": "zh-Hans"] as NSDictionary).write(to: prefsURL)
        vc.triggerFollowPollTickForTesting()

        XCTAssertTrue(waitUntil(timeout: 4.0) {
            LocalizationManager.activeLanguage == "zh-Hans"
        }, "QS-11: Paused Follow must pick up external UI language change without requiring resume/reload")
        XCTAssertEqual(renderedPayloads.count, countBefore,
                       "QS-11: Paused Follow preference refresh must NOT commit waiting tail content")
    }

    // MARK: - QS-12 (P2): FeedbackReproduction rejects mid-read modified files

    func testQS12_FeedbackReproductionRejectsShortOrConcurrentRewrite() throws {
        // Stable read succeeds cleanly.
        let fileURL = isolation.rootDirectory.appendingPathComponent("qs12-stable.md")
        try "Stable content\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let snap = try FeedbackReproduction.document(fileURL)
        XCTAssertEqual(snap.source, "Stable content\n")

        // Verify BoundedFileReader.readWithRevision detects same-length in-place rewrite via beforeFinalStat.
        let mutatingURL = isolation.rootDirectory.appendingPathComponent("qs12-mutate.md")
        try "AAAA1111\n".write(to: mutatingURL, atomically: true, encoding: .utf8)
        let res = try BoundedFileReader.readWithRevision(
            mutatingURL,
            maxBytes: FeedbackReproduction.inputLimit,
            rejectSymlink: true,
            beforeFinalStat: {
                let h = try? FileHandle(forWritingTo: mutatingURL)
                try? h?.seek(toOffset: 0)
                h?.write(Data("BBBB2222\n".utf8))
                try? h?.synchronize()
                try? h?.close()
                // Bump mtime by +2s so same-second filesystems still observe revision change.
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(2)],
                    ofItemAtPath: mutatingURL.path
                )
            }
        )
        XCTAssertTrue(res.changedDuringRead, "QS-12: In-place rewrite during read must be flagged as changedDuringRead")
    }

    // MARK: - QS-13 (P2): Permission/I/O error after .absent transitions to .unavailable (trackReplies == false)

    func testQS13_PermissionErrorAfterAbsentReportsUnavailableNotVerifiedMissing() throws {
        let lockedDir = isolation.rootDirectory.appendingPathComponent("qs13-locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDir.path) }

        let plistURL = lockedDir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)

        // 1. Genuine missing file -> .verifiedMissing.
        XCTAssertEqual(store.verifiedBool(forKey: "feedbackFollowRepliesEnabled"), .verifiedMissing)

        // 2. Host writes opt-out, then directory becomes unreadable (chmod 000 -> EACCES on stat & open).
        try (["feedbackFollowRepliesEnabled": false] as NSDictionary).write(to: plistURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)

        // Guard against running as root where chmod 000 does not return EACCES.
        if geteuid() != 0 {
            XCTAssertEqual(store.verifiedBool(forKey: "feedbackFollowRepliesEnabled"), .unavailable,
                           "QS-13: EACCES after .absent must return .unavailable, never .verifiedMissing")

            let suite = "com.xykong.Markdown.test.qs13.\(UUID().uuidString)"
            isolatedDefaultSuites.append(suite)
            let prefs = AppearancePreference(sharedStore: store, localStore: UserDefaults(suiteName: suite)!, migrateFromAppGroup: false)
            let exp = expectation(description: "async follow-replies preference")
            var resolved: Bool?
            prefs.resolveFeedbackFollowRepliesEnabledAsync(timeout: 1.0) { val in
                resolved = val
                exp.fulfill()
            }
            wait(for: [exp], timeout: 3.0)
            XCTAssertEqual(resolved, false, "QS-13: Unverifiable preference must map to trackReplies == false")
        }
    }

    // MARK: - QS-14 & QS-15 (P2): Host handoff failure preserves replyTrackingPending, and stale host failure ignores superseded attempts


    // MARK: - QS-16 (P2): Appearance change performs ZERO synchronous disk reads

    func testQS16_SetAppearancePerformsZeroSynchronousDiskReads() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("qs16-prefs.plist")
        try (["preferredAppearanceMode": "system"] as NSDictionary).write(to: prefsURL)
        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false)
        let suite = "com.xykong.Markdown.test.qs16.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let history = SettingsHistoryStore(fileURL: isolation.rootDirectory.appendingPathComponent("qs16-history.json"))
        let prefs = AppearancePreference(
            sharedStore: store,
            localStore: UserDefaults(suiteName: suite)!,
            migrateFromAppGroup: false,
            history: history,
            reportSaveFailures: false
        )

        // Inject a stalled disk reader that would block if any synchronous disk reload were invoked.
        var syncReadTriggered = false
        store.diskDataReaderForTesting = { _ in
            syncReadTriggered = true
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        // Touch file mtime so any `snapshot()` call WOULD trigger `diskDataReaderForTesting`.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)],
            ofItemAtPath: prefsURL.path
        )

        prefs.setAppearance(.dark, source: .toolbar)
        XCTAssertEqual(prefs.currentMode, .dark)
        XCTAssertFalse(syncReadTriggered, "QS-16: setAppearance must perform ZERO synchronous disk reads on the caller thread")
    }

    // MARK: - QS-17 (P3): Concurrent feedbackURLWithMetadata builds synchronize urlBuildCountForTesting


    // MARK: - QS-18 (P3): ShortcutProbe flags malformed AX values on .success as inconclusive (exit 5)

    func testQS18_ShortcutProbeFlagsMalformedAXAttributeAndActionValuesAsErrors() {
        // Valid strings & actions
        let okRole = QuickLookShortcutProbeScanner.decodeStringAttribute(errorCode: 0, rawValue: "AXButton")
        XCTAssertEqual(okRole.value, "AXButton")
        XCTAssertFalse(okRole.axError)

        // Explicit absence (.noValue = -25212, .attributeUnsupported = -25205) is NOT an error
        XCTAssertFalse(QuickLookShortcutProbeScanner.decodeStringAttribute(errorCode: -25212, rawValue: nil).axError)
        XCTAssertFalse(QuickLookShortcutProbeScanner.decodeStringAttribute(errorCode: -25205, rawValue: nil).axError)
        XCTAssertFalse(QuickLookShortcutProbeScanner.decodeActionNames(errorCode: -25212, rawActions: nil).axError)

        // .success (0) with malformed non-string identifier or non-[String] action array MUST flag axError
        let badID = QuickLookShortcutProbeScanner.decodeStringAttribute(errorCode: 0, rawValue: NSNumber(value: 123))
        XCTAssertTrue(badID.axError, "QS-18: Non-string AX identifier on .success must flag axError")
        let badActions = QuickLookShortcutProbeScanner.decodeActionNames(errorCode: 0, rawActions: [1, 2, 3])
        XCTAssertTrue(badActions.axError, "QS-18: Non-[String] AX actions on .success must flag axError")

        // End-to-end scanner report returns inconclusive-scan (exit 5)
        let report = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 16,
            maxDepth: 4,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            checkFocus: { .unchanged },
            inspectNode: { _, _ in
                QuickLookShortcutProbeScanner.NodeResult(role: "AXButton", identifier: "", axErrorOccurred: badID.axError)
            },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )
        XCTAssertEqual(report.status, "inconclusive-scan")
        XCTAssertEqual(report.exitCode, 5)
        XCTAssertEqual(report.axErrorCount, 1)
    }

    // MARK: - QS-19 (P3): Fixed-width UTF-16 & UTF-32 tails invoke beforePostReadStabilityCheckForTesting

    func testQS19_FixedWidthUTFTailsInvokePostReadStabilityHookAndDetectRewrite() throws {
        for (label, bom, encoding) in [
            ("utf16le", Data([0xFF, 0xFE]), String.Encoding.utf16LittleEndian),
            ("utf32le", Data([0xFF, 0xFE, 0x00, 0x00]), String.Encoding.utf32LittleEndian),
        ] {
            let url = isolation.rootDirectory.appendingPathComponent("qs19-\(label).md")
            let body = String(repeating: "Line of text for tail stability check\n", count: 80)
            var encoded = bom
            encoded.append(try XCTUnwrap(body.data(using: encoding)))
            try encoded.write(to: url)

            var hookCalls = 0
            let snap = try PreviewFileReader.readTail(
                url,
                window: 256,
                rejectSymlink: true,
                beforePostReadStabilityCheckForTesting: {
                    hookCalls += 1
                    try? FileManager.default.setAttributes(
                        [.modificationDate: Date().addingTimeInterval(3)],
                        ofItemAtPath: url.path
                    )
                }
            )
            XCTAssertEqual(hookCalls, 1, "QS-19: \(label) tail reader must invoke beforePostReadStabilityCheckForTesting exactly once")
            XCTAssertTrue(snap.changedDuringRead, "QS-19: \(label) tail reader must detect revision drift injected by post-read hook")
        }
    }

    // MARK: - WR-02 Native Side: RendererErrorRegistry preserves immutable recoveryAction & rejects invalid values

    func testWR02_RendererErrorRegistryRecordsImmutableRecoveryActionAndRejectsInvalidValues() {
        let registry = RendererErrorRegistry()
        let gen = registry.scope.uuidString

        // 1. Ambiguous image recoveryAction = openDocument is frozen on record.
        let recOpen = registry.receive([
            "action": "record",
            "kind": "images",
            "generation": gen,
            "id": "1",
            "reason": "resourceUnavailable",
            "recoveryAction": "openDocument",
        ])
        XCTAssertEqual(recOpen?.incident.recoveryAction, .openDocument)

        // 2. Folder-eligible image recoveryAction = chooseImageFolder is frozen on record.
        let recFolder = registry.receive([
            "action": "record",
            "kind": "images",
            "generation": gen,
            "id": "2",
            "reason": "resourceUnavailable",
            "recoveryAction": "chooseImageFolder",
        ])
        XCTAssertEqual(recFolder?.incident.recoveryAction, .chooseImageFolder)

        // 3. Unknown recoveryAction is rejected by bridge validation.
        let recInvalid = registry.receive([
            "action": "record",
            "kind": "images",
            "generation": gen,
            "id": "3",
            "reason": "resourceUnavailable",
            "recoveryAction": "arbitraryShellCommand",
        ])
        XCTAssertNil(recInvalid)
    }
}
