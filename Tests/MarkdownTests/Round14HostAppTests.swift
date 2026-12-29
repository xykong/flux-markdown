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
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.isRestoredAttachmentStillValid = nil
        ErrorFeedback.beforeRestoreJobReadForTesting = nil
        ErrorFeedback.materialPresenter = nil
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.resourceBudgetProbeForTesting = nil
        FeedbackMaterialWindow.resourceBudgetProbeTimeoutForTesting = nil
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
        FeedbackMaterialWindow.choosePlainTextSlotForTesting = nil
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.zipInputLimitForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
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

    @MainActor
    func testH14_01_ProtectedSpillNeverOverwrittenByNewOversizedCloseAndRetryOffersKeepBoth() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h14-01", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4096
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32768
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65536

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let oldText = String(repeating: "OLD_", count: 2048) // 8192 bytes
        let newText = String(repeating: "NEW_", count: 2048) // 8192 bytes
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: "small", originalURL: nil, provenance: "user-edited-sample", mode: "sample")

        // Step 1: Close first window with oversized `oldText` -> writes `<id>.json` asynchronously.
        let win1 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win1.isSpillRestoreInFlightForTesting })
        win1.setSourceTextForTesting(oldText)
        XCTAssertFalse(win1.windowShouldClose(win1.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win1.isSpillSaveInFlightForTesting && win1.isClosedForTesting })

        let primarySpill = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: primarySpill.path))
        let originalBytes = try Data(contentsOf: primarySpill)

        // Step 2: Reopen while primary spill fails to read -> type `newText` (also oversized) and close.
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadUnknown) }
        let win2 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win2.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(win2.hasProtectedUnreadableSpillForTesting)
        win2.setSourceTextForTesting(newText)
        XCTAssertFalse(win2.windowShouldClose(win2.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win2.isSpillSaveInFlightForTesting && win2.isClosedForTesting })

        // Primary spill MUST still have exact `originalBytes`, while new edits wrote to a distinct second file!
        XCTAssertEqual(try Data(contentsOf: primarySpill), originalBytes, "Oversized close must never overwrite protected unreadable primary spill")
        let allSpillsAfterStep2 = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" }
        XCTAssertEqual(allSpillsAfterStep2.count, 2, "New oversized edits should spill to a distinct second file")

        // Step 3: Reopen while primary still fails -> edit -> restore readability -> Retry -> Keep Both!
        let win3 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win3.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(win3.hasProtectedUnreadableSpillForTesting)
        win3.setEditorTextForTesting("fresh fragment typed during outage")
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        var askedConflict = false
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in
            askedConflict = true
            return .keepBoth
        }
        win3.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { askedConflict && !win3.isSpillRestoreInFlightForTesting && win3.hasAlternateSnapshotForTesting })
        XCTAssertEqual(win3.editorTextForTesting, "fresh fragment typed during outage", "Keep Both must preserve newly typed edits")
        XCTAssertEqual(win3.sampleTextForTesting, "fresh fragment typed during outage")
        XCTAssertEqual(win3.alternateSnapshotForTesting?.sampleSlot.text, oldText, "Keep Both must preserve the complete restored copy in alternateSnapshot alongside current edits")
        win3.window?.close()
    }

    // MARK: - H14-02 (P1): Failed spill never deletes another incident's sole saved draft

    @MainActor
    func testH14_02_FailedSpillNeverDeletesAnotherIncidentsSoleSavedDraft() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h14-02", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4096
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 12_000
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 16_000

        let incA = ErrorIncident(kind: .renderer, source: .app)
        let draftA = IncidentDraft(incA)
        draftA.materialContext = FeedbackMaterialContext(document: nil, sample: "a", originalURL: nil, provenance: "user-edited-sample", mode: "sample")
        let winA = FeedbackMaterialWindow(draftA)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !winA.isSpillRestoreInFlightForTesting })
        winA.setSourceTextForTesting(String(repeating: "A", count: 9500))
        XCTAssertFalse(winA.windowShouldClose(winA.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !winA.isSpillSaveInFlightForTesting && winA.isClosedForTesting })

        let spillA = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incA.id.uuidString) && $0.pathExtension == "json" })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillA.path))
        let spillABytes = try Data(contentsOf: spillA)

        // Now open incident B whose spill (~9500 bytes) + A (~9500 bytes) exceeds 16,000 total budget.
        // Because A is NOT in memory or open (sole saved copy on disk), B's close MUST NOT delete A!
        let incB = ErrorIncident(kind: .renderer, source: .app)
        let draftB = IncidentDraft(incB)
        draftB.materialContext = FeedbackMaterialContext(document: nil, sample: "b", originalURL: nil, provenance: "user-edited-sample", mode: "sample")
        let winB = FeedbackMaterialWindow(draftB)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !winB.isSpillRestoreInFlightForTesting })
        winB.setSourceTextForTesting(String(repeating: "B", count: 9500))

        var promptedKeepOpen = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            promptedKeepOpen = true
            return .keepOpen
        }
        // Inject write failure too to verify transactional safety even if writer fails.
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let shouldClose = winB.windowShouldClose(winB.window!)
        XCTAssertFalse(shouldClose, "When disk budget cannot fit B without destroying A's sole copy, window B must stay open")
        XCTAssertTrue(waitUntil(timeout: 3.0) { !winB.isSpillSaveInFlightForTesting && promptedKeepOpen })
        XCTAssertFalse(winB.isClosedForTesting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillA.path), "Incident A's sole saved draft must NEVER be deleted")
        XCTAssertEqual(try Data(contentsOf: spillA), spillABytes)
        winB.window?.close()
    }

    // MARK: - H14-03: Quit defers during active Quick Look repair + durable ledger reconciles interrupted changes

    @MainActor
    func testH14_03_QuitDefersDuringQuickLookRepairAndLedgerReconcilesSafely() throws {
        // Part A: Active GUI repair defers `applicationShouldTerminate` and honors Cancel Quit.
        let started = DispatchSemaphore(value: 0)
        let releaseRepair = DispatchSemaphore(value: 0)
        defer { releaseRepair.signal() }

        let controller = QuickLookRepairController.shared
        controller.repairRunnerForTesting = {
            started.signal()
            _ = releaseRepair.wait(timeout: .now() + 5)
            return QuickLookRepairResult()
        }
        controller.show()
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(controller.hasPendingRepair)

        let delegate = AppDelegate()
        AppDelegate.terminationNeedsFlushOverrideForTesting = (prefs: false, followUp: false, telemetry: false)
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = false
        AppDelegate.terminationNeedsQuickLookRepairFlushOverrideForTesting = true
        AppDelegate.terminationNeedsErrorHistoryClearFlushOverrideForTesting = false
        AppDelegate.terminationFlushTimeoutForTesting = 0.08
        var presentedAlertMessage = ""
        var unexpectedOpenURLs: [URL] = []
        ErrorFeedback.defaultOpenURLForTesting = { url in
            unexpectedOpenURLs.append(url)
            return false
        }
        AppDelegate.terminationWarningAlertPresenterForTesting = { alert, incident in
            presentedAlertMessage = alert.informativeText
            XCTAssertEqual(incident.stage, "quit-save-quicklook-repair")
            return .alertFirstButtonReturn // Cancel Quit (button 1)
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !presentedAlertMessage.isEmpty })
        XCTAssertTrue(presentedAlertMessage.localizedCaseInsensitiveContains("Quick Look"))
        XCTAssertTrue(unexpectedOpenURLs.isEmpty, "Cancel must never invoke browser report flow")

        releaseRepair.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !controller.hasPendingRepair })

        // Part B: Durable ledger written before mutation reconciles hijacked editor & displayOrder
        // while preserving later user third-party choices!
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("interrupted-ql-ledger.json")
        let payload: [String: Any] = [
            "editorsRestored": false,
            "preEditors": [
                "net.daringfireball.markdown": "com.example.OldEditor",
                "public.markdown": "com.example.OtherOldEditor",
            ],
            "hasPreDisplayOrder": true,
            "preDisplayOrder": ["com.other.QL"],
            "wroteDisplayOrder": true,
            "writtenDisplayOrder": [QuickLookRegistration.identifier, "com.other.QL"],
            "wroteUserHasOrdered": false,
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed",
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: ledgerURL)

        var liveEditors: [String: String] = [
            "net.daringfireball.markdown": "com.xykong.Markdown",     // still hijacked -> restore OldEditor
            "public.markdown": "com.example.NewUserChoice",           // user picked new app -> MUST NOT overwrite!
        ]
        var restoredOrderArgs: [String]? = nil
        var liveOrder: [String] = [QuickLookRegistration.identifier, "com.other.QL"]
        let reconciled = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { exec, args in
                if exec == "/usr/bin/defaults" && args.contains("displayOrder") {
                    restoredOrderArgs = args
                    if args.first == "write", let arrayIdx = args.firstIndex(of: "-array") {
                        liveOrder = Array(args[(arrayIdx + 1)...])
                    }
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            currentEditorProvider: { liveEditors[$0] },
            setEditorProvider: { uti, handler in
                liveEditors[uti] = handler
                return noErr
            },
            orderSnapshotProvider: {
                .init(displayOrder: .valid(liveOrder), userHasOrdered: .absent)
            }
        )
        XCTAssertTrue(reconciled)
        XCTAssertEqual(liveEditors["net.daringfireball.markdown"], "com.example.OldEditor", "Hijacked UTI must be restored")
        XCTAssertEqual(liveEditors["public.markdown"], "com.example.NewUserChoice", "Later user editor choice must survive untouched")
        XCTAssertEqual(restoredOrderArgs, ["write", "com.apple.preferences.extensions.QuickLook", "displayOrder", "-array", "com.other.QL"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path), "Ledger retires once reconciled")
    }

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

    @MainActor
    func testH14_05_FailedConfirmedExportDoesNotReportSavedOnQuit() throws {
        let dest = isolation.rootDirectory.appendingPathComponent("failed-export.html")
        let queue = DestinationPublicationQueue.shared
        let writeEntered = DispatchSemaphore(value: 0)
        let releaseFailure = DispatchSemaphore(value: 0)
        defer { releaseFailure.signal() }

        queue.enqueueConfirmedWriteWithOutcome(to: dest) { _, done in
            writeEntered.signal()
            _ = releaseFailure.wait(timeout: .now() + 5)
            done(.failed)
        }
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(queue.hasPendingConfirmedWrites)

        var flushOutcome: Bool?
        queue.flushPendingWritesAsync(timeout: 2.0) { ok in
            flushOutcome = ok
        }
        releaseFailure.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { flushOutcome != nil })
        XCTAssertEqual(flushOutcome, false, "Failed confirmed publication MUST resolve termination barrier as false")

        // Verify AppDelegate interrupts quit and reports `quit-save-publication` when publication fails
        // even when prefs/follow-up/telemetry all succeed!
        let delegate = AppDelegate()
        AppDelegate.terminationNeedsFlushOverrideForTesting = (prefs: false, followUp: false, telemetry: false)
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = true
        AppDelegate.terminationPublicationFlusherForTesting = { _, cb in cb(false) }
        var capturedIncident: ErrorIncident?
        var unexpectedOpenURLs: [URL] = []
        ErrorFeedback.defaultOpenURLForTesting = { url in
            unexpectedOpenURLs.append(url)
            return false
        }
        AppDelegate.terminationWarningAlertPresenterForTesting = { _, incident in
            capturedIncident = incident
            return .alertFirstButtonReturn // Cancel Quit
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedIncident != nil })
        XCTAssertEqual(capturedIncident?.stage, "quit-save-publication")
        XCTAssertTrue(unexpectedOpenURLs.isEmpty, "Cancel must never open a browser report tab")
    }

    // MARK: - H14-06: History-only quit warning NEVER hides a simultaneous file publication failure

    @MainActor
    func testH14_06_HistoryOnlyWarningRequiresPublicationSaved() {
        var openedReportURLs: [URL] = []
        ErrorFeedback.defaultOpenURLForTesting = { url in
            openedReportURLs.append(url)
            return true
        }
        let delegate = AppDelegate()
        AppDelegate.terminationNeedsFlushOverrideForTesting = (prefs: true, followUp: false, telemetry: false)
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = true
        AppDelegate.terminationPrefDetailedFlusherForTesting = { _, cb in
            cb(AppearancePreference.SharedPreferenceFlushResult(
                preferencesSaved: true,
                historySaved: false,
                historyUnreadableOnDisk: true
            ))
        }
        AppDelegate.terminationPublicationFlusherForTesting = { _, cb in cb(false) }

        // Case 1: Combined failure (unreadable history + failed publication) -> MUST show combined warning with saved files & quit-save-multiple!
        var presentedMessage = ""
        var capturedStage: String?
        AppDelegate.terminationWarningAlertPresenterForTesting = { alert, incident in
            presentedMessage = alert.informativeText
            capturedStage = incident.stage
            return .alertFirstButtonReturn // Cancel Quit
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !presentedMessage.isEmpty })
        XCTAssertEqual(capturedStage, "quit-save-multiple")
        XCTAssertTrue(
            presentedMessage.localizedCaseInsensitiveContains("saved files") || presentedMessage.localizedCaseInsensitiveContains("files"),
            "Combined quit warning must mention failed file publication rather than history-only restart text: \(presentedMessage)"
        )
        XCTAssertTrue(openedReportURLs.isEmpty, "Cancel must not invoke browser handoff")

        // Case 2: History-only unreadable failure (publication succeeded) -> MUST show history-only warning & quit-save-history!
        AppDelegate.terminationPublicationFlusherForTesting = { _, cb in cb(true) }
        var historyOnlyTitle = ""
        var historyOnlyStage: String?
        AppDelegate.terminationWarningAlertPresenterForTesting = { alert, incident in
            historyOnlyTitle = alert.messageText
            historyOnlyStage = incident.stage
            return .alertSecondButtonReturn // Report This Problem -> routed to recording opener
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !historyOnlyTitle.isEmpty && !openedReportURLs.isEmpty })
        XCTAssertEqual(historyOnlyStage, "quit-save-history")
        XCTAssertTrue(historyOnlyTitle.localizedCaseInsensitiveContains("diagnostic history"))
        XCTAssertEqual(openedReportURLs.count, 1, "Report This Problem button must route through the injected report opener")
    }

    // MARK: - H14-07: Clear Error History defers termination until persisted clear completes

    @MainActor
    func testH14_07_ClearErrorHistoryTrackedByTerminationDecision() throws {
        let store = ErrorIncidentStore(fileURL: isolation.rootDirectory.appendingPathComponent("incidents-h14-07.json"), asyncPersistence: true)
        store.record(ErrorIncident(kind: .renderer, source: .app))
        // Verify waitForPendingClearsAsync resolves cleanly after clear() finishes.
        store.clear()
        var clearDone: Bool?
        store.waitForPendingClearsAsync(timeout: 2.0) { ok in clearDone = ok }
        XCTAssertTrue(waitUntil(timeout: 2.0) { clearDone != nil })
        XCTAssertEqual(clearDone, true)

        // Verify AppDelegate defers quit when error history clear is pending and surfaces `quit-save-history-clear` on timeout/failure.
        let delegate = AppDelegate()
        AppDelegate.terminationNeedsFlushOverrideForTesting = (prefs: false, followUp: false, telemetry: false)
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = false
        AppDelegate.terminationNeedsQuickLookRepairFlushOverrideForTesting = false
        AppDelegate.terminationNeedsErrorHistoryClearFlushOverrideForTesting = true
        AppDelegate.terminationErrorHistoryClearFlusherForTesting = { _, cb in cb(false) }
        var capturedStage: String?
        var unexpectedOpenURLs: [URL] = []
        ErrorFeedback.defaultOpenURLForTesting = { url in
            unexpectedOpenURLs.append(url)
            return false
        }
        AppDelegate.terminationWarningAlertPresenterForTesting = { _, incident in
            capturedStage = incident.stage
            return .alertFirstButtonReturn // Cancel Quit
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedStage != nil })
        XCTAssertEqual(capturedStage, "quit-save-history-clear")
        XCTAssertTrue(unexpectedOpenURLs.isEmpty, "Cancel must never launch browser report flow")
    }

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

    @MainActor
    func testH14_13_ClosingMaterialsSurvivesConfirmedZIPSaveAndSurfacesDetachedFailure() throws {
        let zipDest = isolation.rootDirectory.appendingPathComponent("confirmed-repro.zip")
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: "# Repro", originalURL: nil, provenance: "user-edited-sample", mode: "sample")
        let package = try FeedbackReproduction.prepare(
            source: "# Repro",
            mode: "sample",
            diagnostics: "",
            incident: incident.id,
            resources: [],
            provenance: "user-edited-sample"
        )

        let writeStarted = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        defer { releaseWrite.signal() }

        let win = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.hasCompletedInitialSpillProbeForTesting })
        var wasCancelled = false
        win.zipWriterWithDigestForTesting = { _, dest, isCancelled, beforeCommit in
            writeStarted.signal()
            _ = releaseWrite.wait(timeout: .now() + 5)
            wasCancelled = isCancelled()
            XCTAssertTrue(beforeCommit(), "Confirmed write must still be allowed to commit after window closes")
            try Data("PK\u{03}\u{04}dummyzip".utf8).write(to: dest)
            return "abc123"
        }

        // Start confirmed ZIP write, wait until writer is running, then close window!
        win.writePackageAsync(to: zipDest, package: package)
        XCTAssertEqual(writeStarted.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(win.windowShouldClose(win.window!))
        win.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win.window!))

        releaseWrite.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { FileManager.default.fileExists(atPath: zipDest.path) })
        XCTAssertFalse(wasCancelled, "Ordinary window close must NOT cancel an already-confirmed ZIP write")

        // Also test failure after window closes -> detached failure presenter receives recovery!
        let failDest = isolation.rootDirectory.appendingPathComponent("failed-repro.zip")
        let failStarted = DispatchSemaphore(value: 0)
        let releaseFail = DispatchSemaphore(value: 0)
        defer { releaseFail.signal() }

        let win2 = FeedbackMaterialWindow(draft)
        var detachedPresented = false
        win2.detachedZIPSaveFailurePresenterForTesting = { inc, dest, _, _ in
            XCTAssertEqual(dest, failDest)
            XCTAssertEqual(inc.stage, "material-package")
            detachedPresented = true
        }
        win2.zipWriterWithDigestForTesting = { _, _, _, _ in
            failStarted.signal()
            _ = releaseFail.wait(timeout: .now() + 5)
            throw CocoaError(.fileWriteNoPermission)
        }
        win2.writePackageAsync(to: failDest, package: package)
        XCTAssertEqual(failStarted.wait(timeout: .now() + 2), .success)
        win2.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win2.window!))
        releaseFail.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { detachedPresented }, "Detached ZIP failure must be surfaced via surviving owner")
    }

    // MARK: - H14-14: Oversized-draft close prompt uses exact package budget (including manifest) and ALWAYS offers Plain Text

    @MainActor
    func testH14_14_ExactPackageBudgetIncludesManifestAndAlwaysOffersPlainText() throws {
        // Exact boundary: text = limit (say 4096 bytes), diagnostics = off -> adding manifest.json exceeds limit!
        let limit = 4096
        let exactText = String(repeating: "X", count: limit)
        XCTAssertFalse(
            FeedbackReproduction.fitsWithinPackageBudget(
                source: exactText,
                mode: "sample",
                diagnostics: "",
                incident: UUID(),
                resources: [],
                limit: limit
            ),
            "Exact `limit` bytes of source text cannot fit once mandatory manifest.json is included"
        )
        XCTAssertTrue(
            FeedbackReproduction.fitsWithinPackageBudget(
                source: String(repeating: "X", count: limit - 1024),
                mode: "sample",
                diagnostics: "",
                incident: UUID(),
                resources: [],
                limit: limit
            )
        )

        // Verify close prompt hides ZIP at the exact boundary and ALWAYS offers Plain Text!
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h14-14", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 2048
        FeedbackMaterialWindow.zipInputLimitForTesting = limit

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: "s", originalURL: nil, provenance: "user-edited-sample", mode: "sample")
        let win = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillRestoreInFlightForTesting })
        win.setIncludeDiagnosticsForTesting(false)
        win.setSourceTextForTesting(exactText) // exceeds spill cap (2048) AND equals zip limit (4096) -> ZIP cannot fit!
        var promptedBoundary = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            promptedBoundary = true
            return .keepOpen
        }
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isSpillSaveInFlightForTesting && promptedBoundary })
        XCTAssertFalse(FeedbackMaterialWindow.lastOversizedCloseOfferedZIPForTesting, "Must not offer ZIP when manifest pushes package past zipInputLimit")
        XCTAssertTrue(FeedbackMaterialWindow.lastOversizedCloseOfferedPlainTextForTesting, "Must ALWAYS offer Save Plain Text escape for populated draft")
        win.window?.close()
    }

    // MARK: - H14-15: Late local-save completion does not claim newer edits saved or clear newer error

    @MainActor
    func testH14_15_LateSaveCompletionPreservesNewerEditsAndNewerFailure() throws {
        // Part A: IncidentReportWindow.saveReport()
        let reportDest = isolation.rootDirectory.appendingPathComponent("report-h14-15.txt")
        let inc = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(inc)
        draft.includeDocument = false
        let repWin = IncidentReportWindow(draft: draft)
        let writeStarted = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        defer { releaseWrite.signal() }

        repWin.saveReportDestinationProviderForTesting = { reportDest }
        repWin.saveReportFileWriterForTesting = { (text: String, dest: URL) throws in
            writeStarted.signal()
            _ = releaseWrite.wait(timeout: .now() + 5)
            try text.write(to: dest, atomically: true, encoding: .utf8)
        }
        repWin.saveReportForTesting()
        XCTAssertEqual(writeStarted.wait(timeout: .now() + 2), .success)

        // Mutate notes while write is in flight!
        repWin.simulateNotesEditForTesting("Updated notes after save began")
        releaseWrite.signal()

        XCTAssertTrue(waitUntil(timeout: 2.0) { repWin.statusTextForTesting.contains("Previous report snapshot saved") })
        XCTAssertFalse(repWin.statusTextForTesting == "Report saved.", "Late save must distinguish previous snapshot from current edits")
        repWin.window?.close()

        // Part B: FeedbackMaterialWindow.savePlainTextDraft() preserves newer operation failure!
        let txtDest = isolation.rootDirectory.appendingPathComponent("draft-h14-15.md")
        let matDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        matDraft.materialContext = FeedbackMaterialContext(document: nil, sample: "v1 text", originalURL: nil, provenance: "user-edited-sample", mode: "sample")
        let matWin = FeedbackMaterialWindow(matDraft)
        let txtStarted = DispatchSemaphore(value: 0)
        let releaseTxt = DispatchSemaphore(value: 0)
        defer { releaseTxt.signal() }

        matWin.savePlainTextDestinationProviderForTesting = { txtDest }
        matWin.plainTextFileWriterForTesting = { text, dest in
            txtStarted.signal()
            _ = releaseTxt.wait(timeout: .now() + 5)
            try text.write(to: dest, atomically: true, encoding: .utf8)
        }
        matWin.savePlainTextDraftForTesting()
        XCTAssertEqual(txtStarted.wait(timeout: .now() + 2), .success)

        // Edit text AND record a newer operation failure while v1 save is in flight!
        matWin.setEditorTextForTesting("v2 text after save began")
        matWin.recordOperationFailureForTesting(ErrorIncident(kind: .source, source: .app))
        releaseTxt.signal()

        XCTAssertTrue(waitUntil(timeout: 2.0) { FileManager.default.fileExists(atPath: txtDest.path) })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(matWin.isReportFailureVisibleForTesting, "Older plain-text save completion must NEVER clear a newer operation failure")
        matWin.window?.close()
    }

    // MARK: - H14-16: Browser-launch failure falls back to native draft window when originating renderer scope is superseded

    @MainActor
    func testH14_16_BrowserLaunchFailureReopensDraftWhenOriginatingScopeSuperseded() throws {
        let inc = ErrorIncident(kind: .images, source: .app)
        let draft = IncidentDraft(inc)
        draft.includeDocument = false

        var fallbackDraftShown = false
        var supplementContinuation: ((ErrorIncident) -> Void)?
        ErrorFeedback.supplementProvider = { incident, done in
            supplementContinuation = done
            _ = incident
        }

        // Simulate originating host surface returning `false` because its scope was superseded by reload!
        ErrorFeedback.report(
            draft,
            onDeliveryFailureHandled: { _, _ in
                return false // originating surface is gone/superseded!
            },
            openURL: { _ in false },
            collectSupplement: true
        )

        // Now complete supplement after reload -> browser open returns false -> fallback MUST open native draft window!
        XCTAssertNotNil(supplementContinuation)
        supplementContinuation?(inc)

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            if let win = ErrorFeedback.windowForTesting(incidentID: inc.id) {
                fallbackDraftShown = !win.isFailureActionsHiddenForTesting
                return fallbackDraftShown
            }
            return false
        }, "Failed browser launch after superseded scope must reopen native IncidentReportWindow with Copy/Save recovery")
        ErrorFeedback.windowForTesting(incidentID: inc.id)?.window?.close()
    }

    // MARK: - H14-17: Report deduplication freezes first browser payload and does not drop explicit review

    @MainActor
    func testH14_17_ReportDedupFreezesFirstPayloadAndHonorsExplicitReview() throws {
        let inc = ErrorIncident(kind: .quickLook, source: .app)
        let draft = IncidentDraft(inc)
        draft.includeDocument = false
        draft.notes = "initial frozen notes"

        var supplementCallback: ((ErrorIncident) -> Void)?
        ErrorFeedback.supplementProvider = { _, done in
            supplementCallback = done
        }

        var openedURLs: [URL] = []
        ErrorFeedback.report(draft, review: false, openURL: { url in
            openedURLs.append(url)
            return true
        }, collectSupplement: true)
        XCTAssertNotNil(supplementCallback)

        // While first report is collecting supplement, mutate draft and request explicit `review: true`!
        let reviewDraft = IncidentDraft(inc)
        reviewDraft.includeDocument = false
        reviewDraft.notes = "changed notes during collection"
        ErrorFeedback.report(reviewDraft, review: true, openURL: { _ in true }, collectSupplement: false)

        // Explicit review MUST open immediately (never dropped by in-flight browser dedup)!
        XCTAssertNotNil(ErrorFeedback.windowForTesting(incidentID: inc.id), "Explicit review: true must not be suppressed by pending browser launch")

        // Now finish first report's supplement -> opened URL MUST carry the frozen original notes, NOT mutated notes!
        supplementCallback?(inc)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !openedURLs.isEmpty })
        let query = openedURLs.first?.query?.removingPercentEncoding ?? ""
        XCTAssertTrue(query.contains("initial frozen notes"), "First browser launch must use frozen pre-collection notes: \(query)")
        XCTAssertFalse(query.contains("changed notes during collection"), "Subsequent review edits must not mutate first action's frozen payload")

        // Immediately after browser launch (within 1s guard), another explicit `review: true` still works!
        ErrorFeedback.windowForTesting(incidentID: inc.id)?.window?.close()
        ErrorFeedback.report(reviewDraft, review: true, openURL: { _ in true }, collectSupplement: false)
        XCTAssertNotNil(ErrorFeedback.windowForTesting(incidentID: inc.id), "1s post-open dedup guard must not suppress explicit review")
        ErrorFeedback.windowForTesting(incidentID: inc.id)?.window?.close()
    }

    // MARK: - H14-18: Startup restore skips an attachment job deleted while a sibling job is being read

    @MainActor
    func testH14_18_StartupRestoreSkipsJobDeletedDuringSiblingHydration() throws {
        let zipA = isolation.rootDirectory.appendingPathComponent("a.zip")
        let zipB = isolation.rootDirectory.appendingPathComponent("b.zip")
        try Data("PK\u{03}\u{04}zipA".utf8).write(to: zipA)
        try Data("PK\u{03}\u{04}zipB".utf8).write(to: zipB)

        let incA = ErrorIncident(kind: .renderer, source: .app)
        let incB = ErrorIncident(kind: .renderer, source: .app)
        let draftA = IncidentDraft(incA)
        draftA.notes = "secret A"
        draftA.includeDocument = true
        let draftB = IncidentDraft(incB)
        draftB.notes = "valid B"
        draftB.includeDocument = true

        let jobA = try FeedbackAttachmentJob.prepare(draftA, zip: zipA)
        let jobB = try FeedbackAttachmentJob.prepare(draftB, zip: zipB)
        _ = (jobA, jobB)

        var readOrder: [UUID] = []
        let deletedFlagLock = NSLock()
        var deletedID: UUID? = nil

        ErrorFeedback.beforeRestoreJobReadForTesting = { currentID in
            readOrder.append(currentID)
            if readOrder.count == 2 {
                // While reading the 2nd job, delete the 1st job (simulating My Feedback deletion)!
                let firstID = readOrder[0]
                try? FileManager.default.removeItem(at: FeedbackAttachmentJob.root.appendingPathComponent(firstID.uuidString))
                deletedFlagLock.lock()
                deletedID = firstID
                deletedFlagLock.unlock()
            }
        }
        ErrorFeedback.isRestoredAttachmentStillValid = { id, _ in
            deletedFlagLock.lock()
            let wasDeleted = (id == deletedID)
            deletedFlagLock.unlock()
            return !wasDeleted
        }

        var restoreFinished = false
        ErrorFeedback.restorePendingUploads {
            restoreFinished = true
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { restoreFinished })
        XCTAssertEqual(readOrder.count, 2)
        let deletedFirst = readOrder[0]
        let keptSecond = readOrder[1]
        XCTAssertNil(ErrorFeedback.windowForTesting(incidentID: deletedFirst), "Deleted attachment draft must NEVER reopen at startup")
        XCTAssertNotNil(ErrorFeedback.windowForTesting(incidentID: keptSecond), "Remaining untouched attachment draft should still restore")
        ErrorFeedback.windowForTesting(incidentID: keptSecond)?.window?.close()
    }

    // MARK: - H14-19: Truncated valid-UTF8 diagnostics sidecar fails digest verification and is excluded by default

    func testH14_19_TruncatedDiagnosticsSidecarExcludedByDefaultAndRequiresReview() throws {
        let zipFile = isolation.rootDirectory.appendingPathComponent("diag.zip")
        try Data("PK\u{03}\u{04}diagzip".utf8).write(to: zipFile)
        let inc = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(inc)
        draft.notes = "user notes"
        draft.includeDiagnostics = true
        draft.customDiagnostics = "Full verified diagnostic summary line 1\nline 2\nline 3"
        let savedJob = try FeedbackAttachmentJob.prepare(draft, zip: zipFile)
        let savedMeta = try XCTUnwrap(FeedbackAttachmentJob.loadMetadataIfPresent(inc.id))
        XCTAssertNotNil(savedMeta.customDiagnosticsSHA256)

        // Truncate `diagnostics.txt` to a shorter valid UTF-8 string!
        try Data("Truncated valid UTF-8".utf8).write(to: savedJob.folder.appendingPathComponent("diagnostics.txt"), options: .atomic)
        let restored = savedMeta.draft()
        XCTAssertFalse(restored.includeDiagnostics, "Tampered/truncated diagnostics sidecar must be excluded by default")
        XCTAssertTrue(restored.requiresDiagnosticsReview, "Mismatched diagnostics digest must require explicit review")
        XCTAssertNil(restored.customDiagnostics, "Truncated sidecar text must NOT pass into GitHub prefill")
        XCTAssertFalse(restored.finalReportText.contains("Truncated valid UTF-8"))
    }

    // MARK: - H14-20: Failed notification click brings My Feedback forward focused on failed reply and preserves unread state

    @MainActor
    func testH14_20_FailedNotificationClickOpensMyFeedbackFocusedAndPreservesUnread() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h14-20.json")
        let defaults = makeIsolatedDefaults(label: "h14-20")
        let inc = UUID()
        let issue = FeedbackIssue(number: 77, title: "Test", body: "", author: "alice", createdAt: Date(timeIntervalSince1970: 1000))
        let reply = FeedbackReply(id: 501, author: "maintainer", body: "Please check", createdAt: Date(timeIntervalSince1970: 2000), updatedAt: nil)
        var state = FeedbackFollowUpState()
        state.register(incident: inc, date: Date(timeIntervalSince1970: 900))
        try state.associate(incident: inc, candidates: [issue], manual: true)
        state.merge(number: 77, replies: [reply])
        try state.save(to: file)

        var allowOpen = false
        var showCount = 0
        let ctrl = FeedbackFollowUpController(file: file, session: makeMockSession(), openURL: { _ in allowOpen }, defaults: defaults)
        ctrl.showMyFeedbackHookForTesting = { showCount += 1 }

        let targetID = try XCTUnwrap(ctrl.state.unread.first?.id)
        ctrl.handleNotificationClick(replyID: targetID)
        XCTAssertEqual(showCount, 1, "Failed live notification click must bring My Feedback forward")
        XCTAssertEqual(ctrl.focusedReplyID, targetID, "My Feedback must focus the failed reply row")
        XCTAssertEqual(ctrl.state.unread.count, 1, "Failed open must preserve unread state")
        XCTAssertNotNil(ctrl.scopedFailures[.replyOpen(targetID)])

        // Now retry opening with browser succeeding -> clears unread state and focusedReplyID!
        allowOpen = true
        let item = try XCTUnwrap(ctrl.state.unread.first)
        XCTAssertTrue(ctrl.open(item))
        XCTAssertTrue(ctrl.state.unread.isEmpty)
        XCTAssertNil(ctrl.focusedReplyID)
        await ctrl.waitForPersistenceForTesting()

        // Also test startup queued click with failing openURL!
        try state.save(to: file)
        let loadGate = DispatchSemaphore(value: 0)
        let releaseLoad = DispatchSemaphore(value: 0)
        defer { releaseLoad.signal() }
        var startupShowCount = 0
        let ctrl2 = FeedbackFollowUpController(
            file: file,
            session: makeMockSession(),
            openURL: { _ in false },
            defaults: makeIsolatedDefaults(label: "h14-20-boot"),
            deferInitialLoad: true,
            beforeInitialLoadHook: {
                loadGate.signal()
                _ = releaseLoad.wait(timeout: .now() + 5)
            }
        )
        ctrl2.showMyFeedbackHookForTesting = { startupShowCount += 1 }
        XCTAssertEqual(loadGate.wait(timeout: .now() + 2), .success)
        ctrl2.handleNotificationClick(replyID: targetID)
        releaseLoad.signal()
        let loadedBoot = await waitUntilAsync(timeout: 3.0) { !ctrl2.isLoadingInitialHistory && startupShowCount == 1 }
        XCTAssertTrue(loadedBoot)
        XCTAssertEqual(ctrl2.focusedReplyID, targetID, "Queued startup click that fails to open must surface My Feedback focused on the reply")
        XCTAssertEqual(ctrl2.state.unread.count, 1)
    }

    // MARK: - H14-21: Higher earlier reply ID does not suppress newer notification failure; inverse late callback still suppressed

    @MainActor
    func testH14_21_AttemptSequenceOrderingAllowsFailureForReply10AfterReply11Succeeded() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h14-21.json")
        let defaults = makeIsolatedDefaults(label: "h14-21")
        let inc = UUID()
        let issue = FeedbackIssue(number: 88, title: "Notify test", body: "", author: "alice", createdAt: Date(timeIntervalSince1970: 1000))
        let r10 = FeedbackReply(id: 10, author: "maintainer", body: "First reply", createdAt: Date(timeIntervalSince1970: 2000), updatedAt: nil)
        let r11 = FeedbackReply(id: 11, author: "maintainer", body: "Second reply", createdAt: Date(timeIntervalSince1970: 2100), updatedAt: nil)
        var state = FeedbackFollowUpState()
        state.register(incident: inc, date: Date(timeIntervalSince1970: 900))
        try state.associate(incident: inc, candidates: [issue], manual: true)
        state.merge(number: 88, replies: [r10, r11])
        try state.save(to: file)

        let ctrl = FeedbackFollowUpController(file: file, session: makeMockSession(), openURL: { _ in true }, defaults: defaults)
        var deliveredRequests: [(replyID: String, done: (Error?) -> Void)] = []
        ctrl.notificationAdder = { req, done in
            let id = req.content.userInfo["reply"] as? String ?? ""
            deliveredRequests.append((id, done))
        }

        // Step 1: notifyNewReplies targets 11 (newest) and succeeds!
        ctrl.notifyNewReplies()
        XCTAssertEqual(deliveredRequests.count, 1)
        XCTAssertTrue(deliveredRequests[0].replyID.hasSuffix(":11"), "Got: \(deliveredRequests[0].replyID)")
        deliveredRequests[0].done(nil)
        let ok11 = await waitUntilAsync(timeout: 2.0) { ctrl.scopedFailures[.notificationDelivery] == nil }
        XCTAssertTrue(ok11)

        // Step 2: Open reply 11 -> leaves reply 10 unread -> triggers notification attempt 2 for reply 10 -> FAILS!
        let item11 = try XCTUnwrap(ctrl.state.unread.first { $0.reply.id == 11 })
        XCTAssertTrue(ctrl.open(item11))
        XCTAssertEqual(deliveredRequests.count, 2)
        XCTAssertTrue(deliveredRequests[1].replyID.hasSuffix(":10"), "Got: \(deliveredRequests[1].replyID)")
        deliveredRequests[1].done(NSError(domain: "TestNotif", code: 42))

        let failed10 = await waitUntilAsync(timeout: 2.0) { ctrl.scopedFailures[.notificationDelivery] != nil }
        XCTAssertTrue(failed10,
                      "Newer delivery failure for reply 10 must NOT be suppressed just because higher ID 11 succeeded earlier")

        // Step 3: Inverse ordering — late failure from an older attempt stays suppressed after newer acceptance!
        deliveredRequests.removeAll()
        let r12 = FeedbackReply(id: 12, author: "maintainer", body: "Third", createdAt: Date(timeIntervalSince1970: 2200), updatedAt: nil)
        var state2 = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: file))
        state2.merge(number: 88, replies: [r12])
        try state2.save(to: file)
        await ctrl.waitForPersistenceForTesting()
        let ctrlInv = FeedbackFollowUpController(file: file, session: makeMockSession(), openURL: { _ in true }, defaults: makeIsolatedDefaults(label: "h14-21-inv"))
        var invReqs: [(String, (Error?) -> Void)] = []
        ctrlInv.notificationAdder = { req, done in
            invReqs.append((req.content.userInfo["reply"] as? String ?? "", done))
        }
        ctrlInv.notifyNewReplies() // targets 12 (attempt 1)
        XCTAssertEqual(invReqs.count, 1)
        let item12 = try XCTUnwrap(ctrlInv.state.unread.first { $0.reply.id == 12 })
        XCTAssertTrue(ctrlInv.open(item12)) // triggers attempt 2 for 10 while attempt 1 is still pending!
        XCTAssertEqual(invReqs.count, 2)
        invReqs[1].1(nil) // attempt 2 succeeds!
        let invCleared = await waitUntilAsync(timeout: 2.0) { ctrlInv.scopedFailures[.notificationDelivery] == nil }
        XCTAssertTrue(invCleared)
        invReqs[0].1(NSError(domain: "LateFailure", code: 99)) // late failure from older attempt 1!
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertNil(ctrlInv.scopedFailures[.notificationDelivery], "Late failure from older attempt must stay suppressed after newer acceptance")
    }

    // MARK: - H14-22: Fair round-robin across repeated rate limits prevents starving later linked reports & discovery/comments

    @MainActor
    func testH14_22_FairRoundRobinCoversAllLinkedReportsUnderRepeatedRateLimits() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h14-22.json")
        let defaults = makeIsolatedDefaults(label: "h14-22")
        let id1 = UUID(), id2 = UUID(), id3 = UUID()
        var state = FeedbackFollowUpState()
        state.register(incident: id1, date: Date(timeIntervalSince1970: 1000))
        state.register(incident: id2, date: Date(timeIntervalSince1970: 1010))
        state.register(incident: id3, date: Date(timeIntervalSince1970: 1020))
        try state.associate(incident: id1, candidates: [FeedbackIssue(number: 101, title: "I1", body: "", author: "a", createdAt: Date(timeIntervalSince1970: 1000))], manual: true)
        try state.associate(incident: id2, candidates: [FeedbackIssue(number: 102, title: "I2", body: "", author: "a", createdAt: Date(timeIntervalSince1970: 1010))], manual: true)
        try state.associate(incident: id3, candidates: [FeedbackIssue(number: 103, title: "I3", body: "", author: "a", createdAt: Date(timeIntervalSince1970: 1020))], manual: true)
        try state.save(to: file)

        // Allow 2 requests per refresh period, 3rd returns 429! Issue #103 has a reply waiting!
        let budgetLock = NSLock()
        var remainingInBudget = 2
        var requestedIssues: [Int] = []
        R14GitHubURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            budgetLock.lock()
            let allowed = remainingInBudget > 0
            if allowed { remainingInBudget -= 1 }
            budgetLock.unlock()
            if !allowed {
                return (429, ["Content-Type": "application/json", "Retry-After": "0"], Data("{}".utf8))
            }
            if path.contains("/issues/101/comments") {
                requestedIssues.append(101)
                return (200, ["Content-Type": "application/json"], Data("[]".utf8))
            } else if path.contains("/issues/102/comments") {
                requestedIssues.append(102)
                return (200, ["Content-Type": "application/json"], Data("[]".utf8))
            } else if path.contains("/issues/103/comments") {
                requestedIssues.append(103)
                let body = """
                [{"id":9001,"user":{"login":"maintainer"},"body":"Found on run 2!","created_at":"2026-01-01T00:00:00Z"}]
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        var nowDate = Date(timeIntervalSince1970: 10_000)
        let ctrl = FeedbackFollowUpController(file: file, session: makeMockSession(), openURL: { _ in true }, now: { nowDate }, defaults: defaults)

        // Run 1: covers 101 and 102, hits 429 on 103!
        ctrl.refresh(force: true)
        let run1Done = await waitUntilAsync(timeout: 3.0) { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(run1Done)
        XCTAssertEqual(requestedIssues, [101, 102])
        XCTAssertTrue(ctrl.state.unread.isEmpty)

        // Advance clock past backoff, reset allowance to 2 requests -> Run 2 MUST start at 103!
        nowDate = nowDate.addingTimeInterval(3600)
        budgetLock.lock(); remainingInBudget = 2; budgetLock.unlock()
        ctrl.refresh(force: true)
        let run2Done = await waitUntilAsync(timeout: 3.0) { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(run2Done)
        XCTAssertTrue(requestedIssues.contains(103), "Run 2 must resume at rate-limited Issue #103 instead of starving it: \(requestedIssues)")
        XCTAssertEqual(ctrl.state.unread.first?.issue.number, 103)
        XCTAssertEqual(ctrl.state.unread.first?.reply.id, 9001)
        await ctrl.waitForPersistenceForTesting()
    }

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
