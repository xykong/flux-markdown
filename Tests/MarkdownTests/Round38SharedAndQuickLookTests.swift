import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class QS38AttachmentURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> (Int, Data))?

    static func setHandler(_ handler: ((URLRequest) -> (Int, Data))?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> (Int, Data))? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let (code, data) = handler?(request) ?? (404, Data())
        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: code,
            httpVersion: nil,
            headerFields: [:]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 38 Wave R38-2 (Quick Look Extension, XPC Broker,
/// ShortcutProbe & Shared Core: QS-01..QS-12).
final class Round38SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r38-shared")
        QS38AttachmentURLProtocol.setHandler(nil)
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        ReadingJourneyStore.onSynchronousPathResolveForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        QS38AttachmentURLProtocol.setHandler(nil)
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
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        ReadingJourneyStore.onSynchronousPathResolveForTesting = nil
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

    private func makeIsolatedController(sharedStore: SharedPreferenceStore? = nil) -> (PreviewViewController, AppearancePreference, SharedPreferenceStore) {
        let suite = "com.xykong.Markdown.test.r38.\(UUID().uuidString)"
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
        controller.loadView()
        controller.viewDidLoad()
        return (controller, prefs, store)
    }

    private func makeStubAttachmentClient() -> FeedbackAttachmentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QS38AttachmentURLProtocol.self]
        return FeedbackAttachmentClient(configuration: config)
    }

    // MARK: - QS-01 (P0): Failed PDF replacement preserves displaced concurrent save when rollback & recovery move both fail

    func testQS01_FailedPDFReplacementPreservesDisplacedSaveWhenRollbackAndPreserveMoveFail() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs01", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("report.pdf")
        let staging = dir.appendingPathComponent(".flux-pdf-staging.pdf")
        let originalA = Data("%PDF-1.4 ORIGINAL-A".utf8)
        let concurrentB = Data("%PDF-1.4 CONCURRENT-INDEPENDENT-SAVE-B".utf8)
        let exportedPDF = Data("%PDF-1.4 NEW-EXPORTED-PDF".utf8)

        try originalA.write(to: dest)
        let approvedRev = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: dest))
        try exportedPDF.write(to: staging)

        // Inject concurrent save B right before RENAME_SWAP, and force BOTH rollback swap-back
        // AND preservation move to fail while cleanup itself would succeed if called!
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { dst in
            try? concurrentB.write(to: dst, options: .atomic)
        }
        PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in
            errno = EIO
            return -1
        }
        PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in
            return false
        }

        var cleanupRemovedURLs: [URL] = []
        let cleanupLock = NSLock()
        PDFPrintOperationRunner.removeStagingItemForTesting = { url in
            cleanupLock.withLock { cleanupRemovedURLs.append(url) }
            try? FileManager.default.removeItem(at: url)
        }

        let dummyOp = NSPrintOperation(view: NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100)))
        var runnerOutcome: Bool?
        let runner = PDFPrintOperationRunner(
            stagingURL: staging,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "qs01.io"),
            arbiter: PDFPublicationArbiter(),
            destinationExpectation: .replaceExisting(approvedRev),
            beginCommit: { true },
            completion: { ok in runnerOutcome = ok }
        )
        runner.printOperationDidRun(dummyOp, success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil(timeout: 5.0) { runnerOutcome != nil })
        XCTAssertEqual(runnerOutcome, false, "QS-01: Conflicting replacement must report failure")
        XCTAssertTrue(
            cleanupLock.withLock { cleanupRemovedURLs.isEmpty },
            "QS-01: PDF cleanup hook must NEVER delete staging when it holds displaced save B"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path), "QS-01: Displaced save B must survive on disk")
        XCTAssertEqual(try Data(contentsOf: staging), concurrentB, "QS-01: Displaced save B must survive byte-for-byte")

        // Positive control: an ordinary failed export (mustNotExist conflict before swap) STILL cleans up staging!
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        let staging2 = dir.appendingPathComponent(".flux-pdf-ordinary-fail.pdf")
        try exportedPDF.write(to: staging2)
        var outcome2: Bool?
        let runner2 = PDFPrintOperationRunner(
            stagingURL: staging2,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "qs01.io2"),
            arbiter: PDFPublicationArbiter(),
            destinationExpectation: .mustNotExist,
            beginCommit: { true },
            completion: { ok in outcome2 = ok }
        )
        runner2.printOperationDidRun(dummyOp, success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil(timeout: 5.0) { outcome2 != nil })
        XCTAssertEqual(outcome2, false)
        XCTAssertTrue(
            cleanupLock.withLock { cleanupRemovedURLs.contains(staging2) },
            "QS-01: Ordinary failed export must still clean up its own staging file"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging2.path))
    }

    // MARK: - QS-02 (P1): Disabling diagnostics updates untouched default notes in editor, copy, GitHub URL, review, and Quick Look handoff


    // MARK: - QS-03 (P1): Receipt-less uploaded journal loads as unconfirmed and retires cleanly on Delete


    // MARK: - QS-04 (P2): Search never accepts a superseded size result when retry budget is exhausted

    func testQS04_SearchRejectsSupersededSmallSizeResultWhenRetryBudgetExhaustedInAllThreeBranches() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs04", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("growing.md")
        try "# Small initially\n".write(to: file, atomically: true, encoding: .utf8)
        let oversized = UInt64(BoundedFileReader.documentLimit) + 1_048_576

        // Branch 1: Paused Follow
        do {
            let (vc, _, _) = makeIsolatedController()
            vc.setWebViewLoadedForTesting(true)
            vc.currentURL = file
            vc.setFollowPausedForTesting(enabled: true, paused: true, linesWaiting: false)
            vc.maxSearchSizeRecheckAttemptsForTesting = 0

            var launches = 0
            vc.searchDocumentOutcomeOpener = { _, cb in launches += 1; cb(.confirmed) }
            let probeStarted = DispatchSemaphore(value: 0)
            let releaseProbe = DispatchSemaphore(value: 0)
            defer { releaseProbe.signal() }
            vc.searchSizeRecheckForTesting = { _ in
                probeStarted.signal()
                _ = releaseProbe.wait(timeout: .now() + 5.0)
                return 1024
            }

            vc.triggerSearchRequestForTesting()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + 3.0), .success)
            vc.recordObservedFileSizeForTesting(oversized)
            releaseProbe.signal()

            XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isSearchSizeRecheckInFlightForTesting })
            XCTAssertEqual(launches, 0, "QS-04 (paused Follow): Must NOT launch host Search using superseded 1024-byte result")
            XCTAssertEqual(vc.previewFileSizeForTesting, oversized, "QS-04 (paused Follow): Newer 33 MiB observation must survive")
            vc.viewWillDisappear()
        }

        // Branch 2: Unknown/failed size
        do {
            let (vc, _, _) = makeIsolatedController()
            vc.setWebViewLoadedForTesting(true)
            vc.currentURL = file
            vc.setPreviewFileSizeStateFailedForTesting()
            vc.maxSearchSizeRecheckAttemptsForTesting = 0

            var launches = 0
            vc.searchDocumentOutcomeOpener = { _, cb in launches += 1; cb(.confirmed) }
            let probeStarted = DispatchSemaphore(value: 0)
            let releaseProbe = DispatchSemaphore(value: 0)
            defer { releaseProbe.signal() }
            vc.searchSizeRecheckForTesting = { _ in
                probeStarted.signal()
                _ = releaseProbe.wait(timeout: .now() + 5.0)
                return 512
            }

            vc.triggerSearchRequestForTesting()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + 3.0), .success)
            vc.recordObservedFileSizeForTesting(oversized)
            releaseProbe.signal()

            XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isSearchSizeRecheckInFlightForTesting })
            XCTAssertEqual(launches, 0, "QS-04 (unknown size): Must NOT launch host Search using superseded 512-byte result")
            XCTAssertEqual(vc.previewFileSizeForTesting, oversized, "QS-04 (unknown size): Newer 33 MiB observation must survive")
            vc.viewWillDisappear()
        }

        // Branch 3: Unstable with suppressed content reload failure
        do {
            let (vc, _, _) = makeIsolatedController()
            vc.setWebViewLoadedForTesting(true)
            vc.currentURL = file
            vc.setPreviewFileSizeStateForTesting(
                size: 4096,
                unstable: true,
                suppressedRevision: PreviewFileRevision.syntheticForTesting(size: 4096)
            )
            vc.maxSearchSizeRecheckAttemptsForTesting = 0

            var launches = 0
            vc.searchDocumentOutcomeOpener = { _, cb in launches += 1; cb(.confirmed) }
            let probeStarted = DispatchSemaphore(value: 0)
            let releaseProbe = DispatchSemaphore(value: 0)
            defer { releaseProbe.signal() }
            vc.searchSizeRecheckForTesting = { _ in
                probeStarted.signal()
                _ = releaseProbe.wait(timeout: .now() + 5.0)
                return 256
            }

            vc.triggerSearchRequestForTesting()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + 3.0), .success)
            vc.recordObservedFileSizeForTesting(oversized)
            releaseProbe.signal()

            XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isSearchSizeRecheckInFlightForTesting })
            XCTAssertEqual(launches, 0, "QS-04 (suppressed reload): Must NOT launch host Search using superseded 256-byte result")
            XCTAssertEqual(vc.previewFileSizeForTesting, oversized, "QS-04 (suppressed reload): Newer 33 MiB observation must survive")
            vc.viewWillDisappear()
        }
    }

    // MARK: - QS-05 (P2): Deferred preference change does not flush a non-Follow redraw or clear linesWaiting while paused

    func testQS05_DeferredPreferenceChangeWhileFollowPausesRetainsLinesWaitingWithoutExtraRender() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs05", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("tail.md")
        try "# Line 1\n".write(to: file, atomically: true, encoding: .utf8)

        let (vc, prefs, store) = makeIsolatedController()
        vc.setWebViewLoadedForTesting(true)

        var pendingRenderCallback: ((Result<Any, Error>) -> Void)?
        var renderCallCount = 0
        vc.asyncScriptRunnerForTesting = { _, cb in
            renderCallCount += 1
            if renderCallCount == 1 {
                cb(.success(["status": ["status": "completed"]]))
            } else {
                pendingRenderCallback = cb
            }
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting && renderCallCount == 1 })

        // Enable Follow and kick off an automatic tail update held in `pendingRenderCallback`.
        vc.setFollowPausedForTesting(enabled: true, paused: false, linesWaiting: false)
        try "# Line 1\nLine 2\n".write(to: file, atomically: true, encoding: .utf8)
        vc.triggerAutoPollReloadForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { pendingRenderCallback != nil && renderCallCount == 2 })

        // While automatic tail render is in flight, deliver a refreshed non-font preference snapshot
        // so `pendingPreferenceReRenderNeeded` becomes true!
        store.set(false, forKey: "enableMermaid")
        _ = store.synchronize()
        vc.triggerReconcileRefreshedPreferencesForTesting(store.cachedSnapshot(), revision: 99)

        // Now complete the in-flight automatic tail render with `pausedWhileWaiting: true`!
        let cb = try XCTUnwrap(pendingRenderCallback)
        pendingRenderCallback = nil
        cb(.success(["result": ["pausedWhileWaiting": true]]))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        XCTAssertEqual(renderCallCount, 2, "QS-05: Paused Follow must NOT immediately flush a full preference redraw")
        XCTAssertTrue(vc.isFollowLinesWaitingForTesting, "QS-05: linesWaiting flag must remain set after pausedWhileWaiting")
        XCTAssertTrue(vc.isFollowPausedForTesting, "QS-05: Follow must remain paused")
        _ = prefs
        vc.viewWillDisappear()
    }

    // MARK: - QS-06 (P2): Stale reading-position callback never resolves the next file synchronously on main

    func testQS06_StaleReadingPositionCallbackDoesNotResolveNextFileOnMainThread() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        let prepA = expectation(description: "prepA")
        vc.preparePreviewOfFile(at: fileA) { _ in prepA.fulfill() }
        wait(for: [prepA], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })
        let genA = vc.currentFeedbackScopeForTesting

        // Start preparing B while holding B's metadataLookup off-main so currentURL == B and canonicalPath == nil!
        let lookupStateLock = NSLock()
        var lookupEntered = false
        let releaseLookup = DispatchSemaphore(value: 0)
        defer { releaseLookup.signal() }
        vc.metadataLookupForTesting = { url in
            lookupStateLock.withLock { lookupEntered = true }
            _ = releaseLookup.wait(timeout: .now() + 5.0)
            return (false, url.resolvingSymlinksInPath().path)
        }

        let prepB = expectation(description: "prepB")
        vc.preparePreviewOfFile(at: fileB) { _ in prepB.fulfill() }
        XCTAssertTrue(waitUntil(timeout: 3.0) { lookupStateLock.withLock { lookupEntered } })

        var syncPathResolveCount = 0
        ReadingJourneyStore.onSynchronousPathResolveForTesting = { _ in
            if Thread.isMainThread { syncPathResolveCount += 1 }
        }

        // Deliver a stale readingJourney save callback from A AND a current-gen callback before B's lookup finishes!
        let staleBody: [String: Any] = [
            "action": "save",
            "generation": genA,
            "documentId": ReadingJourneyStore.documentID(canonicalPath: fileA.resolvingSymlinksInPath().path),
            "state": ["scrollY": 120.0, "zoom": 1.0, "progress": 0.5]
        ]
        ReadingJourneyBridge.handleBody(
            staleBody,
            webView: nil,
            url: fileB,
            canonicalPath: nil,
            generation: vc.currentFeedbackScopeForTesting,
            allowNavigation: false,
            allowSave: true,
            allowSynchronousPathResolution: false
        )
        let earlyCurrentBody: [String: Any] = [
            "action": "save",
            "generation": vc.currentFeedbackScopeForTesting,
            "documentId": ReadingJourneyStore.documentID(canonicalPath: fileB.resolvingSymlinksInPath().path),
            "state": ["scrollY": 120.0, "zoom": 1.0, "progress": 0.5]
        ]
        ReadingJourneyBridge.handleBody(
            earlyCurrentBody,
            webView: nil,
            url: fileB,
            canonicalPath: nil,
            generation: vc.currentFeedbackScopeForTesting,
            allowNavigation: false,
            allowSave: true,
            allowSynchronousPathResolution: false
        )
        XCTAssertEqual(syncPathResolveCount, 0, "QS-06: ReadingJourneyBridge must NEVER resolve file B synchronously on the main thread")

        releaseLookup.signal()
        wait(for: [prepB], timeout: 5.0)
        vc.viewWillDisappear()
    }

    // MARK: - QS-07 (P2): Diagram fallback does not resurrect a dismissed file-size notice on compact resize

    func testQS07_DiagramFallbackDoesNotResurrectDismissedFileSizeNoticeOnCompactResize() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs07", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bigFile = dir.appendingPathComponent("huge.md")
        try "# Big\n".write(to: bigFile, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        vc.setWebViewLoadedForTesting(true)
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let beyondAppBytes = UInt64(BoundedFileReader.documentLimit) + 2_097_152
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Big\n",
                isTruncated: true,
                revision: PreviewFileRevision.syntheticForTesting(size: beyondAppBytes)
            )
        }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        let prep = expectation(description: "prep")
        vc.preparePreviewOfFile(at: bigFile) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Dismiss the file-size notice.
        let fileSizeNotice = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.first {
            $0.failureKind == .previewLimitBeyondApp && $0.noticeGroupKey != "diagram-export"
        })
        fileSizeNotice.triggerCloseForTesting()
        XCTAssertTrue(vc.view.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.noticeGroupKey != "diagram-export" }.isEmpty)

        // Mount a diagram-export fallback notice that shares `.previewLimitBeyondApp` with Copy PNG action.
        let diagramIncident = ErrorIncident(kind: .previewLimitBeyondApp, source: .quicklook, stage: "export-diagram")
        let diagramNotice = IncidentNotice(
            draft: IncidentDraft(diagramIncident),
            recoveryTitle: "Copy PNG",
            recovery: {},
            noticeGroupKey: "diagram-export"
        )
        vc.view.addSubview(diagramNotice)

        // Resize into compact mode -> MUST preserve Copy PNG and MUST NOT resurrect dismissed file-size notice!
        vc.triggerCompactModeLimitRefreshForTesting()

        let remainingNotices = vc.view.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(remainingNotices.count, 1, "QS-07: Only the diagram-export fallback notice should be mounted")
        XCTAssertEqual(remainingNotices.first?.noticeGroupKey, "diagram-export")
        XCTAssertEqual(remainingNotices.first?.primaryRecoveryTitleForTesting, "Copy PNG")
        vc.viewWillDisappear()
    }

    // MARK: - QS-08 (P2): Async preference save does not hold cache queue across slow directory probe or probe disk on failure capture

    func testQS08_AsyncPreferenceSaveDoesNotBlockCacheReadsEditsOrRefreshTimeoutDuringSlowDirProbe() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs08", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let suite = "com.xykong.Markdown.test.qs08.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let prefs = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)

        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        store.directoryWritabilityProbeForTesting = { _ in
            probeEntered.signal()
            _ = releaseProbe.wait(timeout: .now() + 5.0)
            return false
        }

        store.set("dark", forKey: "appearanceMode")
        var saveResult: Bool?
        store.synchronizeAsync(timeout: 5.0) { ok in saveResult = ok }
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 3.0), .success)

        // While the directory writability probe is blocked on ioQueue:
        // 1. Cached read completes immediately!
        let snap = store.cachedSnapshot()
        XCTAssertEqual(snap["appearanceMode"] as? String, "dark")
        // 2. A fresh write completes immediately!
        store.set(true, forKey: "enableMermaid")
        XCTAssertEqual(store.cachedSnapshot()["enableMermaid"] as? Bool, true)
        // 3. A fast async refresh completes immediately (without stalling behind ioQueue's directory probe)!
        var fastRefreshDone = false
        store.refreshAsyncWithRevision(timeout: 1.0) { _, _, _, timedOut in
            XCTAssertFalse(timedOut)
            fastRefreshDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 1.0) { fastRefreshDone }, "QS-08: Fast refresh must complete while dir probe is blocked")

        // 4. Even when disk refresh itself stalls, its timeout callback fires on time without hanging behind cache queue!
        let releaseSlowRead = DispatchSemaphore(value: 0)
        defer { releaseSlowRead.signal() }
        store.diskDataReaderForTesting = { _ in
            _ = releaseSlowRead.wait(timeout: .now() + 5.0)
            return Data()
        }
        var refreshTimedOut = false
        store.refreshAsyncWithRevision(timeout: 0.08) { _, _, _, timedOut in
            refreshTimedOut = timedOut
        }
        XCTAssertTrue(waitUntil(timeout: 1.0) { refreshTimedOut }, "QS-08: Slow refresh timeout must complete on time while dir probe is blocked")
        releaseSlowRead.signal()

        // Release probe -> save fails (probe returned false) and dirty writes remain pending!
        releaseProbe.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { saveResult != nil })
        XCTAssertEqual(saveResult, false)
        XCTAssertTrue(store.hasPendingDirtyWrites, "QS-08: Dirty edits must be retained after failed save")

        // Verify failure capture on AppearancePreference uses cached preferences without blocking main thread.
        prefs.recordSyncFailureForTesting()
        XCTAssertNotNil(prefs.lastSaveFailureIncident)
        XCTAssertEqual(prefs.lastSaveFailureIncident?.stage, "preference-save")
    }

    // MARK: - QS-09 (P2): Attachment deletion does not mistake unreadable local metadata for absence


    // MARK: - QS-10 (P2): Unchanged session never rolls back newer same-page follow-up scan progress


    // MARK: - QS-11 (P3): Per-incident bookkeeping stays bounded and rejects stale handoff callbacks


    // MARK: - QS-12 (P3): Documented Quick Look read & image limits match implementation constants

    func testQS12_DocumentedQuickLookLimitsMatchImplementationConstants() throws {
        XCTAssertEqual(MarkdownPreviewPolicy.previewLimit, 2 * 1024 * 1024)
        XCTAssertEqual(PreviewFileReader.previewLimit, 500 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxImageCount, 32)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxImageBytes, 8 * 1024 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxTotalBytes, 8 * 1024 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.hostApp.maxImageCount, 256)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.hostApp.maxImageBytes, 32 * 1024 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.hostApp.maxTotalBytes, 256 * 1024 * 1024)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let arch = try String(contentsOf: repoRoot.appendingPathComponent("docs/dev/ARCHITECTURE.md"), encoding: .utf8)
        let images = try String(contentsOf: repoRoot.appendingPathComponent("docs/features/IMAGES.md"), encoding: .utf8)
        let compat = try String(contentsOf: repoRoot.appendingPathComponent("docs/dev/BUILD_COMPATIBILITY.md"), encoding: .utf8)
        XCTAssertTrue(arch.contains("8 MiB"), "QS-12: ARCHITECTURE.md must document Quick Look 8 MiB image budget")
        XCTAssertTrue(arch.contains("500 KiB"), "QS-12: ARCHITECTURE.md must document Quick Look 500 KiB TSV limit")
        XCTAssertTrue(arch.contains("256 MiB"), "QS-12: ARCHITECTURE.md must document Host App 256 MiB total image budget")
        XCTAssertTrue(images.contains("8 MiB"), "QS-12: IMAGES.md must document Quick Look 8 MiB per-image limit")
        XCTAssertTrue(images.contains("2 MiB"), "QS-12: IMAGES.md must document Quick Look 2 MiB Markdown limit")
        XCTAssertTrue(compat.contains("2,097,152"), "QS-12: BUILD_COMPATIBILITY.md must document exact Markdown read limit")
        XCTAssertTrue(compat.contains("512,000"), "QS-12: BUILD_COMPATIBILITY.md must document exact TSV read limit")
    }
}
