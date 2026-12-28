import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

final class Round24SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r24-shared")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        SafePasteboard.writerOverride = nil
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
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        SafePasteboard.writerOverride = nil
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.tests.r24.\(UUID().uuidString)"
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
        vc.view.layoutSubtreeIfNeeded()
        return vc
    }

    private func waitUntil(timeout: TimeInterval = 3.0, condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return condition()
    }

    // MARK: - Q24-01: Selection-deferred render cancels JS pending swap and reconciles commit races

    @MainActor
    func testQ24_01_DeferredRenderCancellationSignalsJSAndReconcilesCommitRace() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q24-01.md")
        try "# Version A\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.currentURL = doc
        vc.setPreviewModeForTesting(.expanded)
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        vc.setPendingMarkdownForTesting("# Version A\n")
        let eA = expectation(description: "commit A")
        vc.triggerPreviewRenderForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            eA.fulfill()
        }
        wait(for: [eA], timeout: 3.0)
        let scopeA = vc.currentFeedbackScopeForTesting
        let copyGenA = vc.activeCopyGenerationForTesting

        // Case 1: B exceeds selection deferral cycles -> Swift calls window.cancelPendingRender(genB);
        // JS confirms { cancelled: true, committed: false } -> A stays active across copy & feedback.
        vc.renderTimeoutIntervalForTesting = 0.05
        vc.selectionProbeTimeoutForTesting = 0.2
        vc.maxSelectionDeferralCyclesForTesting = 1
        vc.setPendingMarkdownForTesting("# Version B\n")
        vc.asyncScriptRunnerForTesting = { _, _ in /* stays waiting on selection */ }
        var cancelScripts: [String] = []
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(["active": false, "paused": false, "selected": true, "copying": false], nil)
            } else if script.contains("cancelPendingRender") {
                cancelScripts.append(script)
                done(["cancelled": true, "committed": false], nil)
            } else {
                done(nil, nil)
            }
        }
        let eCancelled = expectation(description: "deferred B cancelled")
        var outcomes1: [QuickLookReloadOutcome] = []
        vc.triggerPreviewRenderForTesting { outcome in
            outcomes1.append(outcome)
            eCancelled.fulfill()
        }
        wait(for: [eCancelled], timeout: 3.0)
        XCTAssertEqual(outcomes1, [.cancelled])
        XCTAssertEqual(cancelScripts.count, 1, "Swift must cancel JS pending deferred render before discarding staging")
        XCTAssertEqual(vc.currentFeedbackScopeForTesting, scopeA)
        XCTAssertEqual(vc.activeCopyGenerationForTesting, copyGenA)
        XCTAssertFalse(vc.hasActiveRenderOwnerForTesting)
        XCTAssertNil(vc.stagedFeedbackGenerationForTesting)
        // Verify A's copy generation still accepts copy operations.
        let pb = NSPasteboard(name: NSPasteboard.Name("r24-q01-\(UUID().uuidString)"))
        pb.clearContents()
        XCTAssertTrue(vc.handleBlockCopyBodyForTesting(["id": "1", "generation": copyGenA, "text": "Version A"], pasteboard: pb))
        XCTAssertEqual(pb.string(forType: .string), "Version A")

        // Case 2: B wins the race and already committed before cancelPendingRender runs -> Swift reconciles B.
        vc.setPendingMarkdownForTesting("# Version C\n")
        var stagedGenC: String?
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                stagedGenC = vc.stagedFeedbackGenerationForTesting
                done(["active": false, "paused": false, "selected": true, "copying": false], nil)
            } else if script.contains("cancelPendingRender") {
                done(["cancelled": false, "committed": true], nil)
            } else {
                done(nil, nil)
            }
        }
        let eRaced = expectation(description: "raced C reconciled")
        var outcomes2: [QuickLookReloadOutcome] = []
        vc.triggerPreviewRenderForTesting { outcome in
            outcomes2.append(outcome)
            eRaced.fulfill()
        }
        wait(for: [eRaced], timeout: 3.0)
        XCTAssertEqual(outcomes2, [.succeeded])
        XCTAssertNotNil(stagedGenC)
        XCTAssertEqual(vc.currentFeedbackScopeForTesting, stagedGenC)
        XCTAssertEqual(vc.activeCopyGenerationForTesting, stagedGenC)
    }

    // MARK: - Q24-02: Follow stays enabled during first tail read with valid fallback/nil replies; malformed still trips 3 strikes

    @MainActor
    func testQ24_02_FollowSurvivesFirstLoadAndMalformedRepliesStillTripThreeStrikes() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q24-02.md")
        try "line 1\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.currentURL = doc
        vc.setPreviewModeForTesting(.expanded)
        vc.setWebViewLoadedForTesting(true)

        let releaseRead = DispatchSemaphore(value: 0)
        let readEntered = DispatchSemaphore(value: 0)
        vc.reloadFileReaderForTesting = { url, limit, _, _, _, _, _, _ in
            readEntered.signal()
            _ = releaseRead.wait(timeout: .now() + 3.0)
            return try PreviewFileReader.read(url, limit: limit)
        }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }

        // First test actual fallback reply shape (active, paused, selected, copying) across 3 ticks.
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(["active": true, "paused": false, "selected": false, "copying": false], nil)
            } else {
                done(nil, nil)
            }
        }
        vc.startFollowingForTesting()
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)

        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
            XCTAssertTrue(waitUntil(timeout: 1.0) { !vc.isFollowPollBusyForTesting })
        }
        // Also verify nil/NSNull before first commit while read is in flight does NOT count as failure.
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(NSNull(), nil)
            } else {
                done(nil, nil)
            }
        }
        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
            XCTAssertTrue(waitUntil(timeout: 1.0) { !vc.isFollowPollBusyForTesting })
        }

        XCTAssertTrue(vc.isFollowEnabledForTesting, "Follow must stay enabled during first tail read")
        releaseRead.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { vc.hasCommittedUsableRenderForTesting })
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        // Separately verify genuinely malformed replies still trip the 3-failure suspension limit.
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(["paused": false, "selected": "not-a-bool"], nil)
            } else {
                done(nil, nil)
            }
        }
        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
            XCTAssertTrue(waitUntil(timeout: 1.0) { !vc.isFollowPollBusyForTesting })
        }
        XCTAssertFalse(vc.isFollowEnabledForTesting, "Three genuinely malformed Follow status replies must suspend Follow")
    }

    // MARK: - Q24-03: In-flight automatic tail read cannot replace a paused preview

    @MainActor
    func testQ24_03_InFlightAutomaticTailReadPreservesPausedPreviewAndMarksLinesWaiting() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q24-03.md")
        try "initial window\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.currentURL = doc
        vc.setPreviewModeForTesting(.expanded)
        vc.setWebViewLoadedForTesting(true)

        var renderedPayloads: [String] = []
        vc.asyncScriptRunnerForTesting = { script, done in
            renderedPayloads.append(script)
            done(.success(["status": ["status": "completed"]]))
        }

        let rev1 = PreviewFileRevision.syntheticForTesting(size: 100, modifiedSec: 1, inode: 100)
        let rev2 = PreviewFileRevision.syntheticForTesting(size: 5_000_000, modifiedSec: 2, inode: 100)
        let snap1 = PreviewFileReader.Snapshot(
            content: "window-one",
            isTruncated: false,
            revision: rev1,
            startByte: 0,
            startLine: 0,
            tailCheckpoint: nil
        )
        let snap2 = PreviewFileReader.Snapshot(
            content: "window-two-nonoverlapping",
            isTruncated: false,
            revision: rev2,
            startByte: 3_000_000,
            startLine: 50_000,
            tailCheckpoint: nil
        )

        var callIndex = 0
        let inFlightEntered = DispatchSemaphore(value: 0)
        let releaseInFlight = DispatchSemaphore(value: 0)
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            callIndex += 1
            if callIndex == 1 { return snap1 }
            if callIndex == 2 {
                inFlightEntered.signal()
                _ = releaseInFlight.wait(timeout: .now() + 3.0)
                return snap2
            }
            return snap2
        }

        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderedPayloads.count == 1 })
        XCTAssertEqual(vc.displayedWindowStartByteForTesting, 0)
        XCTAssertEqual(vc.previewRevisionForTesting, rev1)

        // Start automatic poll tick #1 -> enters in-flight read #2 (non-paused).
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(["active": true, "paused": false, "selected": false, "copying": false], nil)
            } else {
                done(nil, nil)
            }
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertEqual(inFlightEntered.wait(timeout: .now() + 2.0), .success)

        // While read #2 is in flight, user scrolls upward -> status poll reports paused = true.
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(["active": true, "paused": true, "selected": false, "copying": false], nil)
            } else {
                done(nil, nil)
            }
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { vc.isFollowPausedForTesting })

        // Release in-flight automatic tail read #2 -> MUST NOT replace displayed window or advance revision.
        releaseInFlight.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { vc.isFollowLinesWaitingForTesting })
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(renderedPayloads.count, 1, "Paused preview must NOT be replaced by in-flight automatic tail read")
        XCTAssertEqual(vc.displayedWindowStartByteForTesting, 0)
        XCTAssertEqual(vc.previewRevisionForTesting, rev1)
        XCTAssertEqual(vc.pendingMarkdownForTesting, "window-one")

        // Explicit Resume Following re-reads and renders the new window.
        vc.resumeFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderedPayloads.count == 2 })
        XCTAssertEqual(vc.displayedWindowStartByteForTesting, 3_000_000)
        XCTAssertEqual(vc.previewRevisionForTesting, rev2)
    }

    // MARK: - Q24-04: Source View explicit failure never reports success even when domCommitted arrived first

    @MainActor
    func testQ24_04_SourceViewExplicitFailureNeverSucceedsAfterDOMCommitted() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q24-04.md")
        try "# Source\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.currentURL = doc
        vc.setPreviewModeForTesting(.expanded)
        vc.setWebViewLoadedForTesting(true)
        vc.setPendingMarkdownForTesting("# Source 1\n")

        // Initial successful Source render.
        vc.evalScriptRunnerForTesting = { _, done in
            done(["ok": true, "status": "completed"], nil)
        }
        let eInit = expectation(description: "initial source render")
        vc.triggerSourceRenderForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            eInit.fulfill()
        }
        wait(for: [eInit], timeout: 3.0)

        // Reload Source: deliver domCommitted FIRST, then explicit { ok: false, status: "failed" }.
        vc.setPendingMarkdownForTesting("# Source 2\n")
        vc.evalScriptRunnerForTesting = { _, done in
            if let staged = vc.stagedFeedbackGenerationForTesting {
                vc.handleDOMCommittedForTesting(generation: staged)
            }
            done(["ok": false, "status": "failed"], nil)
        }
        let eFail1 = expectation(description: "source failure after domCommitted")
        var outcomes1: [QuickLookReloadOutcome] = []
        vc.triggerSourceRenderForTesting { outcome in
            outcomes1.append(outcome)
            eFail1.fulfill()
        }
        wait(for: [eFail1], timeout: 3.0)
        XCTAssertEqual(outcomes1, [.failed], "Explicit ok:false/status:failed must ALWAYS fail even after domCommitted")
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.failureKind == .source })

        // Reversed order: explicit failure first, then late domCommitted.
        vc.setPendingMarkdownForTesting("# Source 3\n")
        var capturedGen: String?
        vc.evalScriptRunnerForTesting = { _, done in
            capturedGen = vc.stagedFeedbackGenerationForTesting
            done(["ok": false, "status": "failed"], nil)
        }
        let eFail2 = expectation(description: "source failure before domCommitted")
        var outcomes2: [QuickLookReloadOutcome] = []
        vc.triggerSourceRenderForTesting { outcome in
            outcomes2.append(outcome)
            eFail2.fulfill()
        }
        wait(for: [eFail2], timeout: 3.0)
        if let capturedGen {
            vc.handleDOMCommittedForTesting(generation: capturedGen)
        }
        XCTAssertEqual(outcomes2, [.failed])
    }

    // MARK: - Q24-05: Late preference refresh updates preview content and coalesces identical refreshes

    @MainActor
    func testQ24_05_LatePreferenceRefreshReconcilesPreviewContentAndSkipsIdenticalRefresh() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q24-05-prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let vc = makeIsolatedPreviewController(store: store)
        defer { vc.viewWillDisappear() }

        let doc = isolation.rootDirectory.appendingPathComponent("q24-05.md")
        try "# Prefs\n".write(to: doc, atomically: true, encoding: .utf8)

        // Seed initial prefs: English + showCopyButtons = true.
        let initialDict: [String: Any] = [
            "uiLanguage": "en",
            "showCopyButtons": true,
            "baseFontSize": 16.0,
            "finderPaneFontSize": 13.0,
        ]
        try PropertyListSerialization.data(fromPropertyList: initialDict, format: .binary, options: 0)
            .write(to: plistURL, options: .atomic)
        _ = store.snapshot()

        vc.setWebViewLoadedForTesting(true)
        var renderCalls: [String] = []
        vc.asyncScriptRunnerForTesting = { script, done in
            renderCalls.append(script)
            done(.success(["status": ["status": "completed"]]))
        }

        // Write updated prefs on disk directly (simulating host app changing language + copy buttons).
        let updatedDict: [String: Any] = [
            "uiLanguage": "zh-Hans",
            "showCopyButtons": false,
            "baseFontSize": 16.0,
            "finderPaneFontSize": 13.0,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: updatedDict, format: .binary, options: 0)
        try plistData.write(to: plistURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: plistURL.path)

        // Block refreshAsync disk reader until after initial render has submitted with the old cached settings.
        let gate = DispatchSemaphore(value: 0)
        let refreshStarted = DispatchSemaphore(value: 0)
        store.diskDataReaderForTesting = { url in
            refreshStarted.signal()
            _ = gate.wait(timeout: .now() + 3.0)
            return try Data(contentsOf: url)
        }

        let ePrep = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { _ in ePrep.fulfill() }
        wait(for: [ePrep], timeout: 3.0)
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderCalls.count == 1 })
        XCTAssertEqual(vc.lastSubmittedRenderingPreferencesForTesting?.uiLanguage, "en")
        XCTAssertEqual(vc.lastSubmittedRenderingPreferencesForTesting?.showCopyButtons, true)
        XCTAssertEqual(refreshStarted.wait(timeout: .now() + 2.0), .success)

        // Release late preference refresh -> must reconcile preview with new language & copy button flag!
        store.diskDataReaderForTesting = nil
        gate.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderCalls.count == 2 })
        XCTAssertEqual(vc.lastSubmittedRenderingPreferencesForTesting?.uiLanguage, "zh-Hans")
        XCTAssertEqual(vc.lastSubmittedRenderingPreferencesForTesting?.showCopyButtons, false)
        XCTAssertTrue(renderCalls[1].contains("\"uiLanguage\":\"zh-Hans\""))
        XCTAssertTrue(renderCalls[1].contains("\"showCopyButtons\":false"))

        // An identical refresh via manual reload with unchanged settings must NOT add an extra re-render.
        let countBefore = renderCalls.count
        let eReload = expectation(description: "reload unchanged prefs")
        vc.triggerManualReloadForTesting { _ in eReload.fulfill() }
        wait(for: [eReload], timeout: 3.0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(renderCalls.count, countBefore + 1, "Identical refreshed preferences must not schedule an extra render")
    }

    // MARK: - Q24-06: Diagnostic capture on main thread uses cached preferences without blocking on disk

    @MainActor
    func testQ24_06_MainThreadDiagnosticCaptureDoesNotBlockOnStalledPreferenceStore() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q24-06-prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let d = makeIsolatedDefaults()
        let prefs = AppearancePreference(sharedStore: store, localStore: d, migrateFromAppGroup: false)
        let initialData = try PropertyListSerialization.data(
            fromPropertyList: ["uiLanguage": "fr", "showLineNumbers": true],
            format: .binary,
            options: 0
        )
        try initialData.write(to: plistURL, options: .atomic)
        _ = store.snapshot()

        let previousProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { prefs }
        defer { ErrorFeedback.preferenceProvider = previousProvider }

        // Rewrite on disk to bump mtime so a synchronous reloadIfNeeded() would enter disk read.
        let bumpedData = try PropertyListSerialization.data(fromPropertyList: ["uiLanguage": "de"], format: .binary, options: 0)
        try bumpedData.write(to: plistURL, options: .atomic)
        let future = Date().addingTimeInterval(2)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: plistURL.path)

        let blocker = DispatchSemaphore(value: 0)
        var diskReadAttempted = false
        store.diskDataReaderForTesting = { url in
            diskReadAttempted = true
            _ = blocker.wait(timeout: .now() + 2.0)
            return try Data(contentsOf: url)
        }
        defer {
            store.diskDataReaderForTesting = nil
            blocker.signal()
        }

        let start = CFAbsoluteTimeGetCurrent()
        let incident = ErrorFeedback.capture(
            .renderer,
            phase: .started,
            settingsOverrides: ["showLineNumbers": true],
            useCachedPreferences: true
        )
        let registry = RendererErrorRegistry()
        _ = registry.nativeFailure(.renderer, stage: "test-main-thread")
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertFalse(diskReadAttempted, "Main-thread cached diagnostic capture must not touch disk")
        XCTAssertLessThan(elapsed, 0.5, "Main-thread diagnostic capture must not block")
        XCTAssertEqual(incident.environment["languagePreference"], "fr")
        XCTAssertEqual(incident.settings["showLineNumbers"], "true")
    }

    // MARK: - Q24-07: Literal backticks in link titles do not mask intervening local images

    func testQ24_07_BackticksInLinkTitlesDoNotHideInterveningLocalImages() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q24-07", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let png = dir.appendingPathComponent("plot.png")
        let pngBytes = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82,
        ])
        try pngBytes.write(to: png)
        let md = dir.appendingPathComponent("doc.md")
        let markdown = "[first](a.md \"`\") ![plot](plot.png) [last](b.md \"`\")\n"
        try markdown.write(to: md, atomically: true, encoding: .utf8)

        let analysis = MarkdownImageDataCollector.analyze(
            from: md,
            content: markdown,
            limits: .default,
            includeInlinePayload: true,
            readableRoots: [isolation.rootDirectory]
        )
        XCTAssertEqual(analysis.authorizedResources.count, 1, "Intervening local image must be extracted")
        XCTAssertEqual(analysis.authorizedResources.first?.canonicalURL.lastPathComponent, "plot.png")
        XCTAssertFalse(analysis.inlinePayload.assets.isEmpty)

        // Control: actual inline code span containing image syntax must stay masked.
        let codeControl = "`![plot](plot.png)`\n"
        let controlAnalysis = MarkdownImageDataCollector.analyze(
            from: md,
            content: codeControl,
            limits: .default,
            includeInlinePayload: true,
            readableRoots: [isolation.rootDirectory]
        )
        XCTAssertTrue(controlAnalysis.authorizedResources.isEmpty, "Real inline code span must remain masked")
    }

    // MARK: - Q24-08: Restored staged attachment preserves provenance and repairs missing ZIP

    func testQ24_08_RestoredStagedAttachmentPreservesProvenanceAndRepairsMissingZIP() throws {
        // Case 1: New staged job persists provenance and repairs missing ZIP under the original key.
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let docText = "# Repro\nHello world\n"
        let originalProvenance = "selected-at-report-time"
        let initialDraft = IncidentDraft(incident)
        initialDraft.notes = "repro notes"
        initialDraft.includeDiagnostics = false
        initialDraft.includeDocument = true
        initialDraft.shareAttachment = false
        initialDraft.materialContext = FeedbackMaterialContext(
            document: docText,
            sample: nil,
            originalURL: nil,
            provenance: originalProvenance,
            displayName: "repro.md",
            startLineOffset: 0,
            mode: "document"
        )
        let tmpAttDir = isolation.rootDirectory.appendingPathComponent("q24-08-tmp", isDirectory: true)
        let firstZip = try initialDraft.prepareDocumentAttachment(in: tmpAttDir)
        let savedJob = try FeedbackAttachmentJob.prepare(initialDraft, zip: firstZip)
        XCTAssertEqual(savedJob.provenance, originalProvenance)
        try FileManager.default.removeItem(at: savedJob.zip)
        XCTAssertFalse(FileManager.default.fileExists(atPath: savedJob.zip.path))

        // Restore draft (simulating restorePendingUploads where missing ZIP clears attachmentFingerprint).
        let reloaded = try XCTUnwrap(FeedbackAttachmentJob.loadIfPresent(incident.id))
        XCTAssertEqual(reloaded.provenance, originalProvenance)
        let restoredDraft = reloaded.draft()
        XCTAssertEqual(restoredDraft.materialContext?.provenance, originalProvenance)
        restoredDraft.attachmentFingerprint = nil

        let rebuiltZip = try restoredDraft.prepareDocumentAttachment(in: tmpAttDir)
        XCTAssertEqual(restoredDraft.attachmentFingerprint, savedJob.fingerprint, "Persisted provenance must produce the identical package fingerprint")
        let repairedJob = try FeedbackAttachmentJob.prepare(restoredDraft, zip: rebuiltZip)
        XCTAssertEqual(repairedJob.key, savedJob.key)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repairedJob.zip.path))

        // Case 2: Legacy staged job (provenance == nil) missing ZIP also repairs cleanly under its original key.
        let legacyIncident = ErrorIncident(kind: .renderer, source: .app)
        let legacyKey = String(repeating: "d", count: 64)
        let legacyJob = FeedbackAttachmentJob(
            incident: legacyIncident,
            notes: "legacy notes",
            includeDiagnostics: false,
            document: docText,
            displayName: "legacy.md",
            fingerprint: "legacy-old-fingerprint",
            key: legacyKey,
            sharePublic: false,
            zipSHA256: String(repeating: "0", count: 64),
            zipSize: 128,
            uploadState: .staged,
            revision: 1,
            mode: "document",
            provenance: nil
        )
        try FileManager.default.createDirectory(at: legacyJob.folder, withIntermediateDirectories: true)
        try Data(docText.utf8).write(to: legacyJob.documentFile)
        try JSONEncoder().encode(legacyJob).write(to: legacyJob.metadataFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyJob.zip.path))

        let legacyReloaded = try XCTUnwrap(FeedbackAttachmentJob.loadIfPresent(legacyIncident.id))
        let legacyDraft = legacyReloaded.draft()
        legacyDraft.attachmentFingerprint = nil
        let legacyZip = try legacyDraft.prepareDocumentAttachment(in: tmpAttDir)
        let legacyRepaired = try FeedbackAttachmentJob.prepare(legacyDraft, zip: legacyZip)
        XCTAssertEqual(legacyRepaired.key, legacyKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyRepaired.zip.path))

        // Control: uploaded job with missing ZIP must NEVER be replaced locally (must throw .existingJobConflict).
        let uploadedIncident = ErrorIncident(kind: .renderer, source: .app)
        let uploadedKey = String(repeating: "e", count: 64)
        let uploadedJob = FeedbackAttachmentJob(
            incident: uploadedIncident,
            notes: "uploaded notes",
            includeDiagnostics: false,
            document: docText,
            displayName: "uploaded.md",
            fingerprint: "different-uploaded-fp",
            key: uploadedKey,
            sharePublic: false,
            zipSHA256: String(repeating: "1", count: 64),
            zipSize: 128,
            uploadState: .uploaded,
            revision: 1,
            mode: "document",
            provenance: nil
        )
        try FileManager.default.createDirectory(at: uploadedJob.folder, withIntermediateDirectories: true)
        try Data(docText.utf8).write(to: uploadedJob.documentFile)
        try JSONEncoder().encode(uploadedJob).write(to: uploadedJob.metadataFile)
        let uploadedDraft = try XCTUnwrap(FeedbackAttachmentJob.loadIfPresent(uploadedIncident.id)).draft()
        uploadedDraft.attachmentFingerprint = "changed-fp"
        XCTAssertThrowsError(try FeedbackAttachmentJob.prepare(uploadedDraft, zip: legacyZip)) { err in
            XCTAssertEqual(err as? FeedbackAttachmentError, .existingJobConflict)
        }
    }

    // MARK: - Q24-09: Stalled Finder reveal does not block B and late A never activates Finder

    func testQ24_09_StalledFinderRevealIsolatesConcurrentRevealAndBlocksStaleActivation() {
        let urlA = isolation.rootDirectory.appendingPathComponent("stalled-A.md")
        let urlB = isolation.rootDirectory.appendingPathComponent("fast-B.md")
        let urlC = isolation.rootDirectory.appendingPathComponent("stalled-C.md")
        let releaseA = DispatchSemaphore(value: 0)
        let enteredA = DispatchSemaphore(value: 0)
        var activeDoc = "A"
        var activatedURLs: [URL] = []
        var outcomeA: DocumentFinderReveal.Outcome?
        let lock = NSLock()

        DocumentFinderReveal.defaultTimeoutForTesting = 0.15

        DocumentFinderReveal.revealAsync(
            urlA,
            isCurrent: { activeDoc == "A" },
            inspector: { _ in
                enteredA.signal()
                _ = releaseA.wait(timeout: .now() + 2.0)
                return .exists
            },
            activateFileViewer: { urls in
                lock.lock()
                activatedURLs.append(contentsOf: urls)
                lock.unlock()
            },
            completion: { outcome in
                outcomeA = outcome
            }
        )

        XCTAssertEqual(enteredA.wait(timeout: .now() + 1.0), .success)
        activeDoc = "B"

        let expB = expectation(description: "B completes while A is stalled")
        var outcomeB: DocumentFinderReveal.Outcome?
        DocumentFinderReveal.revealAsync(
            urlB,
            isCurrent: { activeDoc == "B" },
            inspector: { _ in .exists },
            activateFileViewer: { urls in
                lock.lock()
                activatedURLs.append(contentsOf: urls)
                lock.unlock()
            },
            completion: { outcome in
                outcomeB = outcome
                expB.fulfill()
            }
        )

        wait(for: [expB], timeout: 3.0)
        XCTAssertEqual(outcomeB, .revealed)

        // Release stalled inspector A after document moved to B -> A must NEVER activate Finder or callback.
        releaseA.signal()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        lock.lock()
        let recordedAfterAB = activatedURLs
        lock.unlock()
        XCTAssertEqual(recordedAfterAB, [urlB], "Finder must be activated ONLY for current document B")
        XCTAssertNil(outcomeA, "Retired reveal A must not deliver a stale outcome after switching to B")

        // Stalled reveal C on the current document must time out with ETIMEDOUT and ignore late completion.
        let releaseC = DispatchSemaphore(value: 0)
        let expC = expectation(description: "C times out boundedly")
        var outcomeC: DocumentFinderReveal.Outcome?
        DocumentFinderReveal.revealAsync(
            urlC,
            isCurrent: { true },
            inspector: { _ in
                _ = releaseC.wait(timeout: .now() + 2.0)
                return .exists
            },
            activateFileViewer: { urls in
                lock.lock()
                activatedURLs.append(contentsOf: urls)
                lock.unlock()
            },
            completion: { outcome in
                outcomeC = outcome
                expC.fulfill()
            }
        )
        wait(for: [expC], timeout: 2.0)
        if case .unreadable(let err) = outcomeC {
            XCTAssertEqual((err as NSError).code, Int(ETIMEDOUT))
        } else {
            XCTFail("Expected stalled reveal C to time out with ETIMEDOUT, got \(String(describing: outcomeC))")
        }
        releaseC.signal()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        lock.lock()
        let recordedFinal = activatedURLs
        lock.unlock()
        XCTAssertEqual(recordedFinal, [urlB], "Late return after timeout must never activate Finder")
    }

    // MARK: - Q24-10: DestinationPublicationQueue reserves ticket synchronously without main-thread lstat

    func testQ24_10_PublicationQueueProbesDestinationOffMainWithBoundedTimeoutAndOrdering() throws {
        let queue = DestinationPublicationQueue()
        let dest = isolation.rootDirectory.appendingPathComponent("q24-10-out.txt")

        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        queue.expectationCaptureTimeoutForTesting = 0.12
        queue.destinationExpectationProviderForTesting = { _ in
            probeEntered.signal()
            _ = releaseProbe.wait(timeout: .now() + 2.0)
            return .mustNotExist
        }

        // Reserving ticket on main thread MUST return immediately without waiting for probe.
        let t0 = CFAbsoluteTimeGetCurrent()
        let ticket = queue.reserveTicket(for: dest)
        let reserveElapsed = CFAbsoluteTimeGetCurrent() - t0
        XCTAssertLessThan(reserveElapsed, 0.05, "reserveTicket must not block the UI thread")
        XCTAssertTrue(queue.hasPendingTicketsForTesting, "Ticket must enter pending set immediately")
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 1.0), .success)

        // Publish while probe is blocked -> must receive .captureTimedOut, fail with ETIMEDOUT, and write nothing.
        let expTimeout = expectation(description: "publish fails on timed-out expectation")
        var observedExpectation: DestinationExpectation?
        var thrownError: Error?
        queue.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: dest) { _, expectation, _, done in
            observedExpectation = expectation
            do {
                try PrivateFileWriter.writeAtomicWithExpectation(Data("hello".utf8), to: dest, expectation: expectation)
                done(.succeeded, nil)
            } catch {
                thrownError = error
                done(.failed, nil)
            }
            expTimeout.fulfill()
        }
        wait(for: [expTimeout], timeout: 2.0)
        XCTAssertEqual(observedExpectation, .captureTimedOut)
        XCTAssertEqual((thrownError as NSError?)?.code, Int(ETIMEDOUT))
        releaseProbe.signal()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))

        // Verify confirmation ordering: newer ticket t2 supersedes older ticket t1 when enqueued first,
        // and sequential t3 -> t4 both run in order leaving the latest confirmation on disk.
        queue.expectationCaptureTimeoutForTesting = nil
        queue.destinationExpectationProviderForTesting = nil
        let orderDest = isolation.rootDirectory.appendingPathComponent("q24-10-ordered.txt")
        let t1 = queue.reserveTicket(for: orderDest)
        let t2 = queue.reserveTicket(for: orderDest)
        var t1Superseded = false
        let e1 = expectation(description: "t1")
        let e2 = expectation(description: "t2")
        queue.enqueueConfirmedWriteWithExpectation(ticket: t2, to: orderDest) { isSuperseded, exp, selfPub, done in
            guard !isSuperseded() else { done(.superseded, nil); e2.fulfill(); return }
            let rev = try? PrivateFileWriter.writeAtomicWithExpectation(
                Data("second".utf8),
                to: orderDest,
                expectation: exp,
                selfPublishedRevision: selfPub
            )
            done(.succeeded, rev)
            e2.fulfill()
        }
        queue.enqueueConfirmedWriteWithExpectation(ticket: t1, to: orderDest) { isSuperseded, exp, selfPub, done in
            if isSuperseded() {
                t1Superseded = true
                done(.superseded, nil)
                e1.fulfill()
                return
            }
            let rev = try? PrivateFileWriter.writeAtomicWithExpectation(
                Data("first".utf8),
                to: orderDest,
                expectation: exp,
                selfPublishedRevision: selfPub
            )
            done(.succeeded, rev)
            e1.fulfill()
        }
        wait(for: [e1, e2], timeout: 2.0)
        XCTAssertTrue(t1Superseded, "Older ticket arriving after newer confirmation must be superseded")
        XCTAssertEqual(try String(contentsOf: orderDest, encoding: .utf8), "second")
    }

    // MARK: - Q24-11: Renderer error reports surface reply-tracking warning bound to document epoch

    @MainActor
    func testQ24_11_RendererErrorReportSurfacesTrackingPendingWarningAndIsolatesDocumentSwitch() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        let doc1 = isolation.rootDirectory.appendingPathComponent("q24-11-a.md")
        let doc2 = isolation.rootDirectory.appendingPathComponent("q24-11-b.md")
        try "# A\n".write(to: doc1, atomically: true, encoding: .utf8)
        try "# B\n".write(to: doc2, atomically: true, encoding: .utf8)

        let ePrep1 = expectation(description: "prep doc 1")
        vc.preparePreviewOfFile(at: doc1) { _ in ePrep1.fulfill() }
        wait(for: [ePrep1], timeout: 3.0)

        let gen1 = vc.currentFeedbackScopeForTesting
        var capturedCallback: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, done in
            capturedCallback = done
        }

        vc.handleErrorFeedbackForTesting([
            "action": "record",
            "kind": "mermaid",
            "generation": gen1,
            "id": "1",
        ])
        vc.handleErrorFeedbackForTesting([
            "action": "report",
            "kind": "mermaid",
            "generation": gen1,
            "id": "1",
        ])
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedCallback != nil })
        XCTAssertNotNil(capturedCallback)
        capturedCallback?(.confirmedTrackingPending)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            vc.currentAllNoticesForTesting().contains { $0.isFallbackOverlay && $0.fallbackActionTitleKeyForTesting == "Open My Feedback" }
        }, "Renderer report with .confirmedTrackingPending must show inline tracking warning")

        // Switch documents while a second report is in flight -> stale tracking warning must NOT mount on doc 2.
        capturedCallback = nil
        vc.handleErrorFeedbackForTesting([
            "action": "record",
            "kind": "mermaid",
            "generation": gen1,
            "id": "2",
        ])
        vc.handleErrorFeedbackForTesting([
            "action": "report",
            "kind": "mermaid",
            "generation": gen1,
            "id": "2",
        ])
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedCallback != nil })
        let staleCallback = try XCTUnwrap(capturedCallback)
        let ePrep2 = expectation(description: "prep doc 2")
        vc.preparePreviewOfFile(at: doc2) { _ in ePrep2.fulfill() }
        wait(for: [ePrep2], timeout: 3.0)

        staleCallback(.confirmedTrackingPending)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(
            vc.currentAllNoticesForTesting().contains { $0.fallbackActionTitleKeyForTesting == "Open My Feedback" },
            "Stale tracking warning from prior document must not appear on the new document"
        )
    }

    // MARK: - Q24-12: Retrying reply tracking uses marker-only path and never opens a second browser tab

    func testQ24_12_RetryReplyTrackingNeverOpensSecondBrowserFormAfterTTLExpiryOrRestart() throws {
        var browserOpenCount = 0
        var persistAttempts = 0
        var currentNow = Date()
        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        let request = IncidentFeedbackRequest(
            incident: incident,
            includeDiagnostics: false,
            notes: "",
            review: false,
            operationID: UUID(),
            trackReplies: true
        )
        let reqData = try JSONEncoder().encode(request)

        let launcher1 = DirectFeedbackIssueLauncher()
        launcher1.markerWaitTimeoutForTesting = 0.2

        let expFirst = expectation(description: "initial open with failed marker write")
        var firstStatus: BrokerLaunchStatus?
        launcher1.launchWithStatus(
            requestData: reqData,
            opener: { _ in
                browserOpenCount += 1
                return true
            },
            persistMarker: { _ in
                persistAttempts += 1
                return false
            },
            reply: { status in
                firstStatus = status
                expFirst.fulfill()
            }
        )
        wait(for: [expFirst], timeout: 2.0)
        XCTAssertEqual(firstStatus, .confirmedTrackingPending)
        XCTAssertEqual(browserOpenCount, 1)
        XCTAssertEqual(persistAttempts, 1)

        // Construct a brand-new launcher instance (simulating broker restart / expired TTL cache).
        let launcher2 = DirectFeedbackIssueLauncher()
        launcher2.markerWaitTimeoutForTesting = 0.2
        let reg = PendingDirectFeedbackRegistration(incidentID: incident.id, date: incident.date, createdAt: Date())
        let regData = try JSONEncoder().encode(reg)

        let expRetry = expectation(description: "marker-only retry succeeds")
        var retryStatus: BrokerLaunchStatus?
        launcher2.registerTrackingOnlyWithStatus(
            registrationData: regData,
            persistMarker: { decoded in
                XCTAssertEqual(decoded.incidentID, incident.id)
                persistAttempts += 1
                return true
            },
            reply: { status in
                retryStatus = status
                expRetry.fulfill()
            }
        )
        wait(for: [expRetry], timeout: 2.0)
        XCTAssertEqual(retryStatus, .confirmed)
        XCTAssertEqual(browserOpenCount, 1, "Retrying reply tracking must NEVER open a second browser form")

        // Verify Quick Look ErrorFeedback.retryReplyTracking routes through the marker-only transport.
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        var receivedTrackingData: Data?
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = { data, done in
            receivedTrackingData = data
            done(.confirmed)
        }
        let expQLRetry = expectation(description: "QL tracking retry confirmed")
        ErrorFeedback.retryReplyTracking(IncidentDraft(incident), onConfirmed: { _ in expQLRetry.fulfill() })
        wait(for: [expQLRetry], timeout: 2.0)
        XCTAssertEqual(PendingDirectFeedbackRegistration.decode(try XCTUnwrap(receivedTrackingData))?.incidentID, incident.id)
    }

    // MARK: - Q24-13: Review Feedback failure/timeout after clipboard failure updates same overlay

    @MainActor
    func testQ24_13_ClipboardFallbackReviewFeedbackSurfacesFailureAndUnconfirmedTimeout() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        IncidentNotice.copyReportWriter = { _ in false }
        IncidentNotice.saveReportDestinationProvider = nil

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let token = UUID()
        IncidentNotice.setDocumentToken(token, for: host)
        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        let draft = IncidentDraft(incident)

        IncidentNotice.fallback(in: host, draft: draft)
        let notice = try XCTUnwrap(host.subviews.compactMap { $0 as? IncidentNotice }.first)

        func allButtons(in view: NSView) -> [NSButton] {
            var list: [NSButton] = []
            for sub in view.subviews {
                if let b = sub as? NSButton { list.append(b) }
                list.append(contentsOf: allButtons(in: sub))
            }
            return list
        }
        func allLabels(in view: NSView) -> [String] {
            var list: [String] = []
            for sub in view.subviews {
                if let tf = sub as? NSTextField { list.append(tf.stringValue) }
                list.append(contentsOf: allLabels(in: sub))
            }
            return list
        }
        func allTextViews(in view: NSView) -> [NSTextView] {
            var list: [NSTextView] = []
            for sub in view.subviews {
                if let tv = sub as? NSTextView { list.append(tv) }
                list.append(contentsOf: allTextViews(in: sub))
            }
            return list
        }

        // Trigger Copy Report -> fails -> shows Quick Look-specific message & Review Feedback button.
        let copyBtn = try XCTUnwrap(allButtons(in: notice).first { $0.title == ErrorFeedback.text("Copy Report") })
        copyBtn.performClick(nil)
        XCTAssertTrue(
            allLabels(in: notice).contains { $0.contains("choose Review Feedback") },
            "Quick Look clipboard fallback must describe Review Feedback rather than unavailable Save"
        )
        let textView = try XCTUnwrap(allTextViews(in: notice).first)
        XCTAssertEqual(textView.string, draft.finalReportText)

        // Click Review Feedback -> simulate .failed.
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, done in
            done(.failed)
        }
        let reviewBtn = try XCTUnwrap(allButtons(in: notice).first { $0.title == ErrorFeedback.text("Review Feedback…") })
        reviewBtn.performClick(nil)
        XCTAssertTrue(
            allLabels(in: notice).contains { $0.contains("Could not open FluxMarkdown to review this report") },
            "Failed Review Feedback handoff must update the same overlay"
        )
        XCTAssertEqual(textView.string, draft.finalReportText)

        // Click Review Feedback again -> simulate .unconfirmedTimeout.
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, done in
            done(.unconfirmedTimeout)
        }
        reviewBtn.performClick(nil)
        XCTAssertTrue(
            allLabels(in: notice).contains { $0.contains("did not confirm opening this report in time") },
            "Timed-out Review Feedback handoff must distinguish unconfirmed status"
        )
        XCTAssertEqual(textView.string, draft.finalReportText)
    }

    // MARK: - Q24-14: ShortcutProbe classifies initial Finder accessibility errors separately from no-focused-window

    func testQ24_14_InitialFocusedWindowClassificationSeparatesTimeoutFromConfirmedAbsence() {
        XCTAssertEqual(
            QuickLookShortcutProbeScanner.classifyInitialFocusedWindow(
                errorCode: AXError.cannotComplete.rawValue,
                hasAXElementValue: false
            ),
            .inconclusiveReadError(axErrorCode: AXError.cannotComplete.rawValue)
        )
        XCTAssertEqual(
            QuickLookShortcutProbeScanner.classifyInitialFocusedWindow(
                errorCode: AXError.noValue.rawValue,
                hasAXElementValue: false
            ),
            .noFocusedWindow
        )
        XCTAssertEqual(
            QuickLookShortcutProbeScanner.classifyInitialFocusedWindow(
                errorCode: AXError.attributeUnsupported.rawValue,
                hasAXElementValue: false
            ),
            .noFocusedWindow
        )
        XCTAssertEqual(
            QuickLookShortcutProbeScanner.classifyInitialFocusedWindow(
                errorCode: AXError.success.rawValue,
                hasAXElementValue: false
            ),
            .inconclusiveUnexpectedType
        )
        XCTAssertEqual(
            QuickLookShortcutProbeScanner.classifyInitialFocusedWindow(
                errorCode: AXError.success.rawValue,
                hasAXElementValue: true
            ),
            .proceed
        )
    }

    // MARK: - W24-02 / W24-03 / W24-10 / W24-12: Native diagram export ack, retry signal, empty-SVG rejection & frontmatterTruncated

    func testW24_02_03_10_12_NativeDiagramBridgeAndFrontmatterTruncatedContract() {
        // W24-12: empty or whitespace SVG must be rejected during decode.
        XCTAssertNil(DiagramExportRequest.decode([
            "id": "1",
            "generation": "g1",
            "action": "copy",
            "svg": "   ",
        ], generation: "g1"))
        XCTAssertNotNil(DiagramExportRequest.decode([
            "id": "1",
            "generation": "g1",
            "action": "copy",
            "svg": "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'></svg>",
        ], generation: "g1"))

        // W24-03: RendererExportPreparation decodes frontmatterTruncated strictly.
        XCTAssertEqual(
            RendererExportPreparation.decode(["status": "frontmatterTruncated"]),
            .frontmatterTruncated
        )
        XCTAssertNil(
            RendererExportPreparation.decode(["status": "frontmatterTruncated", "extra": 1])
        )

        // W24-02: saveSVG emits "acknowledged" immediately BEFORE Save panel returns.
        let bridge = DiagramExportBridge()
        var recordedStatuses: [String] = []
        bridge.replyObserver = { _, _, status in
            recordedStatuses.append(status)
        }
        var sawAckBeforeSavePanel = false
        bridge.saveDestinationProviderForTesting = { _ in
            sawAckBeforeSavePanel = recordedStatuses.contains("acknowledged")
            return nil // user cancelled
        }
        let req = DiagramExportRequest(
            id: "2",
            generation: "g2",
            action: "svg",
            svg: "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'></svg>"
        )
        let wv = WKWebView(frame: .zero)
        bridge.handleRequest(
            req,
            webView: wv,
            generation: "g2",
            fileURL: nil,
            quickLook: false,
            noticeHostView: nil,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertTrue(sawAckBeforeSavePanel, "saveSVG must emit acknowledged before opening Save panel")
        XCTAssertEqual(recordedStatuses, ["acknowledged", "cancelled"])
    }
}
