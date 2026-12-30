import AppKit
import Foundation
import UniformTypeIdentifiers
import UserNotifications
import WebKit
import XCTest

private final class R14GitHubURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
        guard let fn else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let (status, headers, body) = fn(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round14HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r14-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Markdown", isDirectory: true)
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        R14GitHubURLProtocol.reset()
        resetAllTestingHooks()
    }

    override func tearDown() {
        resetAllTestingHooks()
        R14GitHubURLProtocol.reset()
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllTestingHooks() {
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.isRestoredAttachmentStillValid = nil
        ErrorFeedback.materialPresenter = nil
        QuickLookRegistration.defaultLedgerURLForTesting = nil
        QuickLookRepairController.shared.repairRunnerForTesting = nil
        QuickLookRepairController.shared.startupReconcilerForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsQuickLookRepairFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsErrorHistoryClearFlushOverrideForTesting = nil
        AppDelegate.terminationPrefFlusherForTesting = nil
        AppDelegate.terminationPrefDetailedFlusherForTesting = nil
        AppDelegate.terminationPublicationFlusherForTesting = nil
        AppDelegate.terminationQuickLookRepairFlusherForTesting = nil
        AppDelegate.terminationErrorHistoryClearFlusherForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        AppDelegate.terminationWarningAlertPresenterForTesting = nil
        DestinationPublicationQueue.shared.canonicalPathResolverForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        DocumentOpenSupport.resolutionTimeoutForTesting = nil
        DocumentFinderReveal.selectablePathFallbackPresenterForTesting = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        PDFPrintOperationRunner.stagingCleanupWaitTimeoutForTesting = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        WebRendererHost.beforePDFExportPreflightHook = nil
        WebRendererHost.beforePDFDestinationProbeHook = nil
        MarkdownWebView.Coordinator.pdfDocumentOpenerForTesting = nil
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R14GitHubURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func makeIsolatedDefaults(label: String) -> UserDefaults {
        let suite = "com.xykong.Markdown.r14.\(label).\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func makeFakeApp(in dir: URL) throws -> (app: URL, ext: URL) {
        let app = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return (app, ext)
    }

    // MARK: - H14-01 (P1): Unreadable original spill protected from new oversized close AND Retry conflict offers Keep Both


    // MARK: - H14-02 (P1): Failed spill never deletes another incident's sole saved draft


    // MARK: - H14-03: Quit defers during active Quick Look repair + durable ledger reconciles interrupted changes


    // MARK: - H14-04: Quick Look repair refuses success when post-enable readback stays absent or disabled

    func testH14_04_QuickLookRepairRequiresUniqueEnabledPostReadback() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledger = isolation.rootDirectory.appendingPathComponent("ql-h14-04.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledger
        let priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        defer {
            if let priorLedgerEnv {
                setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
            } else {
                unsetenv("FLUX_QL_CHANGE_LEDGER")
            }
        }
        let failSetEditor: (String, String) -> OSStatus = { uti, handler in
            XCTFail("Isolated Quick Look repair test must never write LaunchServices handler \(uti)=\(handler)")
            return noErr
        }

        // Case 1: 3 empty election queries before `-e use`, `-e use` exits 0, post-enable queries stay empty -> MUST FAIL!
        let emptyResult = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: [:],
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            setEditorProvider: failSetEditor,
            orderSnapshotProvider: { .init(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true)) },
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") }
        )
        XCTAssertFalse(emptyResult.succeeded, "Empty post-enable readback must NOT claim repair succeeded")
        XCTAssertEqual(emptyResult.failureStage, "extension-enable-unconfirmed")

        // Case 2: Exact-path row marked `-` (disabled) after `-e use` exits 0 -> MUST FAIL!
        let disabledRow = "-    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        let disabledResult = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: [:],
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            setEditorProvider: failSetEditor,
            orderSnapshotProvider: { .init(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: disabledRow)
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(disabledResult.succeeded, "Disabled `-` exact-path row must NOT pass post-enable readback")
        XCTAssertEqual(disabledResult.failureStage, "extension-enable-unconfirmed")
        let pres = QuickLookRepairController.failurePresentation(for: disabledResult, retry: {})
        XCTAssertEqual(pres.recoveryTitle, "Repair Quick Look")
        XCTAssertEqual(pres.incident.stage, "extension-enable-unconfirmed")
    }

    // MARK: - H14-05: Failed confirmed export interrupts Quit instead of treating empty queue as saved


    // MARK: - H14-06: History-only quit warning NEVER hides a simultaneous file publication failure


    // MARK: - H14-07: Clear Error History defers termination until persisted clear completes


    // MARK: - H14-08: Failed PDF commit removes staging file BEFORE invoking terminal callback

    @MainActor
    func testH14_08_FailedPDFCommitRemovesStagingFileBeforeTerminalCallback() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h14-08", isDirectory: true)
        let roDestDir = dir.appendingPathComponent("readonly-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: roDestDir, withIntermediateDirectories: true)
        let dest = roDestDir.appendingPathComponent("out.pdf")
        let staging = dir.appendingPathComponent(".flux-pdf-\(UUID().uuidString).pdf")
        try Data("%PDF-1.4\nbody".utf8).write(to: staging)

        // Make destination directory read-only so moveItem throws EACCES while `staging` stays removable in `dir`.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDestDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDestDir.path) }
        PDFPrintOperationRunner.stagingCleanupWaitTimeoutForTesting = 1.0

        var stagingExistedAtCallback: Bool?
        var settledOK: Bool?
        let done = expectation(description: "commit settled")
        let arbiter = PDFPublicationArbiter()
        let runner = PDFPrintOperationRunner(
            stagingURL: staging,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "test.h14.08", attributes: .concurrent),
            arbiter: arbiter,
            beginCommit: { true },
            onCommitSettledOffMain: { ok in
                stagingExistedAtCallback = FileManager.default.fileExists(atPath: staging.path)
                settledOK = ok
                done.fulfill()
            },
            completion: { _ in }
        )
        runner.printOperationDidRun(NSPrintOperation(), success: true, contextInfo: nil)

        wait(for: [done], timeout: 3.0)
        XCTAssertEqual(settledOK, false)
        XCTAssertEqual(stagingExistedAtCallback, false, "Staging PDF MUST be removed BEFORE terminal failure callback runs (so CLI exit(1) leaves zero orphan staging files)")
    }

    // MARK: - H14-09: Stalled PDF commit releases WebView and never blocks an unrelated healthy PDF export

    @MainActor
    func testH14_09_StalledPDFCommitReleasesWebViewAndDoesNotBlockUnrelatedExport() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h14-09", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stalledDest = dir.appendingPathComponent("stalled.pdf")
        let healthyDest = dir.appendingPathComponent("healthy.pdf")
        let stalledStaging = dir.appendingPathComponent(".flux-pdf-stalled.pdf")
        let healthyStaging = dir.appendingPathComponent(".flux-pdf-healthy.pdf")
        try Data("%PDF-1.4\nstalled".utf8).write(to: stalledStaging)
        try Data("%PDF-1.4\nhealthy".utf8).write(to: healthyStaging)

        let stallEntered = DispatchSemaphore(value: 0)
        let releaseStall = DispatchSemaphore(value: 0)
        defer { releaseStall.signal() }

        let hookLock = NSLock()
        var hookCalls = 0
        WebRendererHost.beforePDFReplaceItemHook = {
            hookLock.lock()
            hookCalls += 1
            let isFirst = (hookCalls == 1)
            hookLock.unlock()
            if isFirst {
                stallEntered.signal()
                _ = releaseStall.wait(timeout: .now() + 5)
            }
        }

        // Start stalled PDF commit on disk 1 using the REAL production `WebRendererHost.pdfExportIOQueueForTesting` (B15-48)!
        var captureReleased = false
        let stalledDone = expectation(description: "stalled export settled after release")
        let productionIOQueue = WebRendererHost.pdfExportIOQueueForTesting
        let stalledRunner = PDFPrintOperationRunner(
            stagingURL: stalledStaging,
            destinationURL: stalledDest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: productionIOQueue,
            arbiter: PDFPublicationArbiter(),
            beginCommit: { true },
            onPrintCaptureCompleted: { captureReleased = true },
            completion: { _ in stalledDone.fulfill() }
        )
        stalledRunner.printOperationDidRun(NSPrintOperation(), success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { captureReleased }, "WebView print capture must release immediately after print capture completes")
        XCTAssertEqual(stallEntered.wait(timeout: .now() + 2), .success)

        // While stalled.pdf is blocked inside replaceItemAt, an unrelated export to healthy.pdf MUST finish!
        let healthyDone = expectation(description: "healthy export completed")
        var healthyOK = false
        let healthyRunner = PDFPrintOperationRunner(
            stagingURL: healthyStaging,
            destinationURL: healthyDest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: productionIOQueue,
            arbiter: PDFPublicationArbiter(),
            beginCommit: { true },
            completion: { ok in
                healthyOK = ok
                healthyDone.fulfill()
            }
        )
        healthyRunner.printOperationDidRun(NSPrintOperation(), success: true, contextInfo: nil)
        wait(for: [healthyDone], timeout: 3.0)
        XCTAssertTrue(healthyOK, "Unrelated healthy PDF export must NOT be head-of-line blocked by a stalled volume commit")
        XCTAssertTrue(FileManager.default.fileExists(atPath: healthyDest.path))

        // Release and await stalledRunner cleanly BEFORE fixture teardown (B15-48).
        releaseStall.signal()
        wait(for: [stalledDone], timeout: 3.0)

        // Negative control: a serial queue blocks the second export behind the first!
        let serialQueue = DispatchQueue(label: "test.h14.09.serial.negative-control")
        let serialStallEntered = DispatchSemaphore(value: 0)
        let releaseSerialStall = DispatchSemaphore(value: 0)
        defer { releaseSerialStall.signal() }
        let serialStaging1 = dir.appendingPathComponent(".flux-pdf-serial1.pdf")
        let serialStaging2 = dir.appendingPathComponent(".flux-pdf-serial2.pdf")
        let serialDest1 = dir.appendingPathComponent("serial1.pdf")
        let serialDest2 = dir.appendingPathComponent("serial2.pdf")
        try Data("%PDF-1.4\ns1".utf8).write(to: serialStaging1)
        try Data("%PDF-1.4\ns2".utf8).write(to: serialStaging2)
        var serialCalls = 0
        WebRendererHost.beforePDFReplaceItemHook = {
            hookLock.lock(); serialCalls += 1; let first = (serialCalls == 1); hookLock.unlock()
            if first {
                serialStallEntered.signal()
                _ = releaseSerialStall.wait(timeout: .now() + 5)
            }
        }
        let s1Done = expectation(description: "serial 1 finished")
        var s1CaptureReleased = false
        var s2Finished = false
        let s2Done = expectation(description: "serial 2 finished")
        let s1 = PDFPrintOperationRunner(stagingURL: serialStaging1, destinationURL: serialDest1, protectedInputURLs: [], protectedInputIdentity: nil, ioQueue: serialQueue, arbiter: PDFPublicationArbiter(), beginCommit: { true }, onPrintCaptureCompleted: { s1CaptureReleased = true }, completion: { _ in s1Done.fulfill() })
        let s2 = PDFPrintOperationRunner(stagingURL: serialStaging2, destinationURL: serialDest2, protectedInputURLs: [], protectedInputIdentity: nil, ioQueue: serialQueue, arbiter: PDFPublicationArbiter(), beginCommit: { true }, completion: { _ in s2Finished = true; s2Done.fulfill() })
        s1.printOperationDidRun(NSPrintOperation(), success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { s1CaptureReleased })
        XCTAssertEqual(serialStallEntered.wait(timeout: .now() + 2), .success)
        s2.printOperationDidRun(NSPrintOperation(), success: true, contextInfo: nil)
        _ = waitUntil(timeout: 0.12) { s2Finished }
        XCTAssertFalse(s2Finished, "Serial-queue negative control must head-of-line block second export")
        releaseSerialStall.signal()
        wait(for: [s1Done, s2Done], timeout: 3.0)
    }

    // MARK: - H14-10: Blocked file resolution times out without blocking unrelated local file open

    @MainActor
    func testH14_10_BlockedResolutionDoesNotBlockUnrelatedLocalDocument() throws {
        let stalledURL = isolation.rootDirectory.appendingPathComponent("stalled-mount.md")
        let healthyURL = isolation.rootDirectory.appendingPathComponent("local-doc.md")
        try Data("# local".utf8).write(to: healthyURL)

        let releaseStalled = DispatchSemaphore(value: 0)
        defer { releaseStalled.signal() }

        DocumentOpenSupport.resolutionTimeoutForTesting = 0.2
        DocumentOpenSupport.resolverForTesting = { url in
            if url.lastPathComponent == "stalled-mount.md" {
                _ = releaseStalled.wait(timeout: .now() + 5)
                return .success(url)
            }
            return .success(url)
        }

        var stalledResult: Result<URL, Error>?
        var healthyResult: Result<URL, Error>?
        var stalledCallbacks = 0

        DocumentOpenSupport.resolveForOpeningAsync(stalledURL) { result in
            stalledCallbacks += 1
            stalledResult = result
        }
        DocumentOpenSupport.resolveForOpeningAsync(healthyURL) { result in
            healthyResult = result
        }

        // Healthy local file MUST complete promptly while stalled mount is still blocked!
        XCTAssertTrue(waitUntil(timeout: 1.5) { healthyResult != nil })
        if case .success(let resolved) = healthyResult {
            XCTAssertEqual(resolved.lastPathComponent, "local-doc.md")
        } else {
            XCTFail("Expected healthy local document resolution to succeed: \(String(describing: healthyResult))")
        }

        // Stalled mount MUST settle with ETIMEDOUT and ignore late completion!
        XCTAssertTrue(waitUntil(timeout: 1.5) { stalledResult != nil })
        if case .failure(let err as NSError) = stalledResult {
            XCTAssertEqual(err.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(err.code, Int(ETIMEDOUT))
        } else {
            XCTFail("Expected ETIMEDOUT for stalled mount, got: \(String(describing: stalledResult))")
        }

        // Now release stalled thread -> late callback MUST be ignored (still exactly 1 callback)!
        releaseStalled.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(stalledCallbacks, 1, "Late completion after timeout must be ignored")
    }

    // MARK: - H14-11 & B16-24: First render passes initialZoom and writes only the isolated markdownZoomLevel key

    @MainActor
    func testH14_11_FirstRenderPassesInitialZoomOptionWhenNoSnapshotExists() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("zoom-test.md")
        try Data("# Zoom Test".utf8).write(to: docURL)

        let zoomKey = "markdownZoomLevel"
        let priorStandardZoom = UserDefaults.standard.object(forKey: zoomKey) as? Double
        isolation.preference.zoomLevel = 1.5
        XCTAssertEqual(
            isolation.defaults.double(forKey: zoomKey),
            1.5,
            accuracy: 0.0001,
            "Zoom setter must write the real markdownZoomLevel key to the injected isolated store"
        )

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        var capturedJS: String?
        coordinator.renderJavaScriptEvaluatorForTesting = { js, completion in
            capturedJS = js
            completion(.success(true))
        }
        coordinator.triggerRenderForTesting(content: "# Zoom Test", in: webView, fileURL: docURL)
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedJS != nil })

        let js = try XCTUnwrap(capturedJS)
        XCTAssertTrue(js.contains("\"initialZoom\":1.5") || js.contains("\"initialZoom\": 1.5"),
                      "First render without snapshot must carry initialZoom: 1.5 in render options: \(js)")
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: zoomKey) as? Double,
            priorStandardZoom,
            "Isolated zoom test must never mutate UserDefaults.standard[\(zoomKey)]"
        )

        // Negative control (B16-24): confirm a recording store detects writes to `markdownZoomLevel`.
        let controlSuite = "com.markdownquicklook.b16-24.\(UUID().uuidString)"
        let controlStore = UserDefaults(suiteName: controlSuite)!
        defer { controlStore.removePersistentDomain(forName: controlSuite) }
        let controlPrefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: isolation.rootDirectory.appendingPathComponent("b16-24-control.plist"), alwaysReload: false),
            localStore: controlStore,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        controlPrefs.zoomLevel = 1.75
        XCTAssertEqual(controlStore.double(forKey: zoomKey), 1.75, accuracy: 0.0001)
    }

    // MARK: - H14-12: Find recovery stays actionable after a same-file rerender

    @MainActor
    func testH14_12_FindRecoveryStaysActionableAfterSameFileRerender() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("find-reload.md")
        try Data("# Hello".utf8).write(to: docURL)
        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        // Complete an initial committed render first so `lastCommittedContentByURL` & committed scope exist (B15-47).
        var evalCount = 0
        coordinator.renderJavaScriptEvaluatorForTesting = { _, completion in
            evalCount += 1
            completion(.success(true))
        }
        coordinator.triggerRenderForTesting(content: "# Hello", in: webView, fileURL: docURL)
        XCTAssertTrue(waitUntil(timeout: 2.0) { evalCount == 1 && coordinator.stagedDOMFileURLCountForTesting == 0 })
        let initialScope = coordinator.errorRegistry.scope

        // Trigger missing-heading search notice, then perform a same-file rerender promoting a new scope.
        coordinator.positionNavigatorForTesting = { _, completion in
            completion(.success(false))
        }
        coordinator.navigateToExplicitPosition(.anchor("missing-section"), in: webView, for: docURL, canonicalPath: docURL.standardizedFileURL.path, pendingID: nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { webView.subviews.contains { $0 is IncidentNotice } })

        // Same-file reload commits a distinct new scope!
        coordinator.triggerRenderForTesting(content: "# Hello Updated", in: webView, fileURL: docURL)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            evalCount == 2 && coordinator.errorRegistry.scope != initialScope && coordinator.stagedDOMFileURLCountForTesting == 0
        })

        // Clicking Find on the surviving notice AFTER scope transition MUST still invoke search!
        var searchOpened = false
        coordinator.searchExplicitlyOpenedHookForTesting = { searchOpened = true }
        let survivingNotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.first(where: { $0.failureKind == .search }))
        survivingNotice.performRecoveryForTesting()
        XCTAssertTrue(searchOpened, "Find recovery action must remain functional after a same-file rerender")
    }

    // MARK: - H14-13: Closing Materials after destination confirmation does not cancel ZIP save & detached failures remain recoverable


    // MARK: - H14-14: Oversized-draft close prompt uses exact package budget (including manifest) and ALWAYS offers Plain Text


    // MARK: - H14-15: Late local-save completion does not claim newer edits saved or clear newer error


    // MARK: - H14-16: Browser-launch failure falls back to native draft window when originating renderer scope is superseded


    // MARK: - H14-17: Report deduplication freezes first browser payload and does not drop explicit review


    // MARK: - H14-18: Startup restore skips an attachment job deleted while a sibling job is being read


    // MARK: - H14-19: Truncated valid-UTF8 diagnostics sidecar fails digest verification and is excluded by default


    // MARK: - H14-20: Failed notification click brings My Feedback forward focused on failed reply and preserves unread state


    // MARK: - H14-21: Higher earlier reply ID does not suppress newer notification failure; inverse late callback still suppressed


    // MARK: - H14-23: Discarded failed renders clean up `stagedDOMFileURLByGeneration` without leaking

    @MainActor
    func testH14_23_DiscardedFailedRendersDoNotLeakGenerationMap() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("leak-test.md")
        try Data("# Test".utf8).write(to: docURL)
        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        // Commit an initial document first so subsequent same-URL renders stage into `stagedDOMFileURLByGeneration` (B15-46).
        var initialDone = false
        coordinator.renderJavaScriptEvaluatorForTesting = { _, completion in
            completion(.success(true))
            initialDone = true
        }
        coordinator.triggerRenderForTesting(content: "# Initial", in: webView, fileURL: docURL)
        XCTAssertTrue(waitUntil(timeout: 2.0) { initialDone && coordinator.stagedDOMFileURLCountForTesting == 0 })

        // Trigger 5 consecutive failing renders sequentially, verifying each stages an entry and cleans it up on failure!
        var failureCallbacks = 0
        var stagedDuringEvalCounts: [Int] = []
        for i in 0..<5 {
            var pendingCompletion: ((Result<Any, Error>) -> Void)?
            coordinator.renderJavaScriptEvaluatorForTesting = { _, completion in
                stagedDuringEvalCounts.append(coordinator.stagedDOMFileURLCountForTesting)
                pendingCompletion = completion
            }
            coordinator.triggerRenderForTesting(content: "# Fail \(i)", in: webView, fileURL: docURL)
            XCTAssertTrue(waitUntil(timeout: 2.0) { pendingCompletion != nil }, "Render \(i) must reach JS evaluator")
            pendingCompletion?(.failure(NSError(domain: "WKErrorDomain", code: 4)))
            failureCallbacks += 1
            XCTAssertTrue(waitUntil(timeout: 2.0) { coordinator.stagedDOMFileURLCountForTesting == 0 },
                          "Failed render \(i) must remove its staged generation from stagedDOMFileURLByGeneration")
        }
        XCTAssertEqual(failureCallbacks, 5)
        XCTAssertEqual(stagedDuringEvalCounts, [1, 1, 1, 1, 1], "Each same-document render must have staged an entry before failing")

        // Succeeding render also cleans up cleanly!
        var successDone = false
        coordinator.renderJavaScriptEvaluatorForTesting = { _, completion in
            XCTAssertEqual(coordinator.stagedDOMFileURLCountForTesting, 1)
            completion(.success(true))
            successDone = true
        }
        coordinator.triggerRenderForTesting(content: "# Success", in: webView, fileURL: docURL)
        XCTAssertTrue(waitUntil(timeout: 2.0) { successDone && coordinator.stagedDOMFileURLCountForTesting == 0 })
    }

    // MARK: - H14-24: Final Finder copy fallback identifies copy failure, exposes safe incident controls, never leaks path

    @MainActor
    func testH14_24_SelectablePathFallbackCapturesSafeCopyIncidentWithoutPathLeak() throws {
        let secretURL = URL(fileURLWithPath: "/Users/alice-secret/PrivateFolder/confidential-notes.md")
        var capturedIncident: ErrorIncident?
        var capturedAlert: NSAlert?
        var capturedPath: String?
        DocumentFinderReveal.selectablePathFallbackPresenterForTesting = { incident, path, alert in
            capturedIncident = incident
            capturedPath = path
            capturedAlert = alert
        }

        DocumentFinderReveal.presentSelectablePathFallback(for: secretURL)

        let incident = try XCTUnwrap(capturedIncident)
        let alert = try XCTUnwrap(capturedAlert)
        XCTAssertEqual(capturedPath, secretURL.path)
        XCTAssertEqual(incident.kind, .copy)
        XCTAssertEqual(incident.stage, "finder-copy-path")
        XCTAssertTrue(alert.informativeText.contains("Could not copy the document path"), "Fallback dialog must state that automatic copying failed")
        XCTAssertTrue(alert.buttons.contains { $0.title == ErrorFeedback.text("Report This Problem") })
        XCTAssertNotNil(alert.accessoryView)
        // Verify neither report nor diagnostic summary contains the private file path!
        let reportText = IncidentDraft(incident).finalReportText
        XCTAssertFalse(reportText.contains("alice-secret"))
        XCTAssertFalse(reportText.contains("confidential-notes.md"))
        XCTAssertFalse(incident.report.contains("alice-secret"))
    }

    // MARK: - H14-25: `cli-validate-arguments` and `quit-save-publication` survive ErrorIncident allowlist and report formatting

    func testH14_25_AllowedStagesSurviveIncidentCaptureAndReportFormatting() {
        var cliIncident = ErrorIncident(kind: .general, source: .app, stage: "cli-validate-arguments")
        cliIncident.reason = .invalidInput
        XCTAssertEqual(cliIncident.stage, "cli-validate-arguments")
        XCTAssertTrue(IncidentDraft(cliIncident).finalReportText.contains("cli-validate-arguments"))

        let pubIncident = ErrorIncident(kind: .general, source: .app, stage: "quit-save-publication")
        XCTAssertEqual(pubIncident.stage, "quit-save-publication")
        XCTAssertTrue(IncidentDraft(pubIncident).finalReportText.contains("quit-save-publication"))

        let qlIncident = ErrorIncident(kind: .quickLook, source: .app, stage: "extension-enable-unconfirmed")
        XCTAssertEqual(qlIncident.stage, "extension-enable-unconfirmed")
        XCTAssertTrue(IncidentDraft(qlIncident).finalReportText.contains("extension-enable-unconfirmed"))
    }

    // MARK: - H14-26: Precomputed localized CLI commit-timeout guidance warns about uncertain destination across all 6 locales

    func testH14_26_CLICommitPublicationTimeoutGuidanceLocalizedInAllSixLocales() {
        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        for loc in locales {
            let pre = CLIErrorGuidance.precomputeTimeoutStrings(languagePreference: loc)
            XCTAssertFalse(pre.commitTimeoutNextStep.isEmpty, "Missing commitTimeoutNextStep for \(loc)")
            XCTAssertNotEqual(pre.commitTimeoutNextStep, pre.nextStep,
                              "Commit publication timeout guidance must differ from ordinary render timeout guidance in \(loc)")
            if loc != "en" {
                XCTAssertNotEqual(pre.commitTimeoutNextStep, CLIErrorGuidance.commitPublicationTimeoutGuidanceKey,
                                  "Commit publication timeout guidance must be translated in \(loc)")
            }
            let summary = CLIErrorGuidance.summary(
                kind: .exportPDF,
                stage: .printPDF,
                reason: .operationFailed,
                languagePreference: loc,
                fastInMemory: true,
                precomputedTimeoutStrings: pre,
                isCommitPublicationTimeout: true
            )
            XCTAssertTrue(summary.contains(pre.commitTimeoutNextStep),
                          "Failure summary for stalled commit-pdf must emit precomputed commitTimeoutNextStep in \(loc)")
        }
    }
}
