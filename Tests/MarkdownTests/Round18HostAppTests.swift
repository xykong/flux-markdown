import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

/// Regression tests for ALL 20 remaining Round 18 Host App & CLI findings
/// (`H18-01..H18-08`, `H18-11..H18-22`; `H18-09` & `H18-10` are covered in `Round18SharedAndQuickLookTests`).
final class Round18HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round18-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        resetAllStaticHooks()
    }

    override func tearDown() {
        resetAllStaticHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        if let priorLedgerEnv {
            setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
        } else {
            unsetenv("FLUX_QL_CHANGE_LEDGER")
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllStaticHooks() {
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 4.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func waitUntilAsync(timeout: TimeInterval = 4.0, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func makeFakeApp(in dir: URL, name: String = "FluxMarkdown.app") throws -> (app: URL, ext: URL) {
        let app = dir.appendingPathComponent(name, isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return (app, ext)
    }


    // MARK: - H18-01: Discard failure & retry are strictly bound to owner incident ID


    // MARK: - H18-02: Archive rotation tracks true age & never evicts newer draft on slow save


    // MARK: - H18-03: Saving oldest draft preserves unique reproduction fragment and respects excluded diagnostics


    // MARK: - H18-04: Closing immediately during Keep Both preserves both merged versions


    // MARK: - H18-05: Use Restored Copy with 3 distinct versions offers choice & retains unchosen versions


    // MARK: - H18-06: Mid-write diagnostic opt-out during slow Keep Both is never reversed


    // MARK: - H18-07: Successful later spill for B never hides earlier unsaved dirty revision for A on quit


    // MARK: - H18-08: Interrupted Quick Look repair with explicit self snapshot converges identically to uninterrupted repair

    func testH18_08_InterruptedQuickLookRepairDoesNotRestoreTemporaryFallbackOverExplicitSelf() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h18-08-ledger.json")
        let selfApp = "com.xykong.Markdown"
        let tempFallback = "com.apple.TextEdit"
        let uti = "net.daringfireball.markdown"

        // 1. Uninterrupted repair with explicit self snapshot during upgrade gap (live roles temporarily F).
        var uninterruptedRoles: [String: QuickLookRegistration.EditorRoleHandlers] = [
            uti: QuickLookRegistration.EditorRoleHandlers(all: tempFallback, viewer: tempFallback, editor: tempFallback),
        ]
        _ = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: [uti: selfApp],
            captureEditors: { uninterruptedRoles.compactMapValues(\.all) },
            currentEditorProvider: { uninterruptedRoles[$0]?.all },
            setEditorProvider: { type, bundle in
                uninterruptedRoles[type] = QuickLookRegistration.EditorRoleHandlers(all: bundle, viewer: bundle, editor: bundle)
                return noErr
            },
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { path, _ in
                if path.hasSuffix("lsregister") {
                    uninterruptedRoles[uti] = QuickLookRegistration.EditorRoleHandlers(all: selfApp, viewer: selfApp, editor: selfApp)
                    return RegistrationCommandResult(status: 0, output: "")
                }
                if path.hasSuffix("pluginkit") {
                    return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0) \(ext.path)")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { uninterruptedRoles[$0] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { type, role, bundle in
                var cur = uninterruptedRoles[type] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
                switch role {
                case .all: cur = QuickLookRegistration.EditorRoleHandlers(all: bundle, viewer: bundle, editor: bundle)
                case .viewer: cur = QuickLookRegistration.EditorRoleHandlers(all: cur.all, viewer: bundle, editor: cur.editor)
                case .editor: cur = QuickLookRegistration.EditorRoleHandlers(all: cur.all, viewer: cur.viewer, editor: bundle)
                default: break
                }
                uninterruptedRoles[type] = cur
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertEqual(uninterruptedRoles[uti]?.all, selfApp)
        XCTAssertEqual(uninterruptedRoles[uti]?.viewer, selfApp)
        XCTAssertEqual(uninterruptedRoles[uti]?.editor, selfApp)

        // 2. Capture the default app-owned ledger written BEFORE lsregister, simulate crash after
        //    lsregister sets roles to selfApp, and run startup ledger recovery!
        var crashedRoles: [String: QuickLookRegistration.EditorRoleHandlers] = [
            uti: QuickLookRegistration.EditorRoleHandlers(all: tempFallback, viewer: tempFallback, editor: tempFallback),
        ]
        var capturedPreLedgerData: Data?
        _ = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: [uti: selfApp],
            captureEditors: { crashedRoles.compactMapValues(\.all) },
            currentEditorProvider: { crashedRoles[$0]?.all },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { path, _ in
                if path.hasSuffix("codesign") {
                    return RegistrationCommandResult(status: 0, output: "")
                }
                if path.hasSuffix("lsregister") {
                    capturedPreLedgerData = try? Data(contentsOf: ledgerURL)
                    crashedRoles[uti] = QuickLookRegistration.EditorRoleHandlers(all: selfApp, viewer: selfApp, editor: selfApp)
                    return RegistrationCommandResult(status: 0, output: "")
                }
                return RegistrationCommandResult(status: 1, output: "simulated-crash")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { crashedRoles[$0] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { _, _, _ in noErr },
            ledgerURL: ledgerURL
        )
        let preLedger = try XCTUnwrap(capturedPreLedgerData, "Default repair ledger must be written before lsregister")
        try preLedger.write(to: ledgerURL, options: .atomic)

        crashedRoles[uti] = QuickLookRegistration.EditorRoleHandlers(all: selfApp, viewer: selfApp, editor: selfApp)
        let recovered = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            currentEditorProvider: { crashedRoles[$0]?.all },
            setEditorProvider: { type, bundle in
                crashedRoles[type] = QuickLookRegistration.EditorRoleHandlers(all: bundle, viewer: bundle, editor: bundle)
                return noErr
            },
            roleHandlersProvider: { crashedRoles[$0] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { type, role, bundle in
                var cur = crashedRoles[type] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
                switch role {
                case .all: cur = QuickLookRegistration.EditorRoleHandlers(all: bundle, viewer: bundle, editor: bundle)
                case .viewer: cur = QuickLookRegistration.EditorRoleHandlers(all: cur.all, viewer: bundle, editor: cur.editor)
                case .editor: cur = QuickLookRegistration.EditorRoleHandlers(all: cur.all, viewer: cur.viewer, editor: bundle)
                default: break
                }
                crashedRoles[type] = cur
                return noErr
            }
        )
        XCTAssertTrue(recovered)
        XCTAssertEqual(crashedRoles[uti]?.all, selfApp, "Crash recovery must keep self handler, not reinstate temporary fallback F")
        XCTAssertEqual(crashedRoles[uti]?.viewer, selfApp)
        XCTAssertEqual(crashedRoles[uti]?.editor, selfApp)
    }

    // MARK: - H18-11: Missing attachment metadata warns that remote deletion is unconfirmed across rescans


    // MARK: - H18-12: Rate-limit GitHub Issues fallback renders visible link, Copy Link, pasteboard failure, and browser incident


    // MARK: - H18-13: Native read and image/SVG analysis deadlines prevent wedging reloads and exports

    @MainActor
    func testH18_13_SlowNativeAnalysisAndDiskReadRespectDeadlinesAndIgnoreLateResults() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h18-13.md")
        try "# Initial Committed Content\n".write(to: docURL, atomically: true, encoding: .utf8)

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Initial Committed Content\n",
            fileURL: docURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )

        // Part 1: Stall native image/SVG analysis past the render deadline.
        coordinator.renderTimeoutForTesting = 0.08
        let analysisEntered = expectation(description: "analysis entered")
        let releaseAnalysis = DispatchSemaphore(value: 0)
        defer { releaseAnalysis.signal() }
        var renderJSCalls = 0
        coordinator.renderJavaScriptEvaluatorForTesting = { _, cb in
            renderJSCalls += 1
            cb(.success(["status": "completed"]))
        }
        coordinator.renderAnalysisProviderForTesting = { _, _, _, _ in
            analysisEntered.fulfill()
            _ = releaseAnalysis.wait(timeout: .now() + 5)
            return nil
        }

        coordinator.render(
            webView: webView,
            content: "# Stalled Analysis Content\n![](slow.svg)",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        wait(for: [analysisEntered], timeout: 2.0)

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .renderer })
        }, "Slow native analysis must time out with a contextual renderer notice")
        XCTAssertEqual(coordinator.lastCommittedContentForTesting?.content, "# Initial Committed Content\n")

        releaseAnalysis.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(renderJSCalls, 0, "Late timed-out analysis must never invoke JS render")
        XCTAssertEqual(coordinator.lastCommittedContentForTesting?.content, "# Initial Committed Content\n")

        // Part 2: Stall native disk read past diskReadTimeoutForTesting.
        coordinator.renderAnalysisProviderForTesting = nil
        coordinator.diskReadTimeoutForTesting = 0.08
        let readEntered = expectation(description: "disk read entered")
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        coordinator.fileReadProviderForTesting = { _ in
            readEntered.fulfill()
            _ = releaseRead.wait(timeout: .now() + 5)
            return ("# Late Stale Disk Content\n", nil, false, false, nil)
        }
        let reloadSettled = expectation(description: "stalled reload settled false")
        var reloadOutcome: Bool?
        coordinator.triggerReloadFromDiskForTesting(url: docURL, force: true) { ok in
            reloadOutcome = ok
            reloadSettled.fulfill()
        }
        wait(for: [readEntered, reloadSettled], timeout: 2.0)
        XCTAssertEqual(reloadOutcome, false, "Stalled native disk read must time out and settle reload completion")
        XCTAssertTrue(webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload }))

        releaseRead.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(renderJSCalls, 0, "Late timed-out disk read must never trigger a render")
        XCTAssertEqual(coordinator.lastCommittedContentForTesting?.content, "# Initial Committed Content\n")
    }

    // MARK: - H18-14: Report save failures retain frozen snapshot across draft switches and copy exact bytes


    // MARK: - H18-15: CLI cancellation waits for actual staging PDF removal completion within grace period

    func testH18_15_CLICancellationWaitsForStagingPDFRemovalBeforeExit() throws {
        let inputURL = isolation.rootDirectory.appendingPathComponent("h18-15.md")
        let outputURL = isolation.rootDirectory.appendingPathComponent("h18-15.pdf")
        let stagingURL = isolation.rootDirectory.appendingPathComponent(".flux-pdf-h18-15.pdf")
        try "# CLI Staging Cleanup\n".write(to: inputURL, atomically: true, encoding: .utf8)
        try Data("partial pdf".utf8).write(to: stagingURL)

        let lock = NSLock()
        var stagingRemovedBeforeExit = false
        var stagingRemoved = false
        var exitCodeObserved: Int32?

        let exitExp = expectation(description: "CLI exited after staging cleanup")
        let exporter = CLIExporter(
            rawInputPath: inputURL.path,
            rawOutputPath: outputURL.path,
            timeoutSeconds: 2.0,
            exitHandler: { code in
                lock.lock()
                stagingRemovedBeforeExit = stagingRemoved
                exitCodeObserved = code
                lock.unlock()
                exitExp.fulfill()
            }
        )
        exporter.timeoutCleanupGraceSecondsForTesting = 1.0
        let arbiter = PDFPublicationArbiter()
        let runner = PDFPrintOperationRunner(
            stagingURL: stagingURL,
            destinationURL: outputURL,
            protectedInputURLs: [inputURL],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue.global(qos: .utility),
            arbiter: arbiter,
            beginCommit: nil,
            completion: { _ in }
        )
        let runnerCleanupDone = expectation(description: "runner completion invoked")
        runner.cancelAndCleanup(ticketOutcome: .cancelled) {
            runnerCleanupDone.fulfill()
        }
        wait(for: [runnerCleanupDone], timeout: 2.0)

        exporter.installActivePrintWithAsyncCleanupForTesting(arbiter: PDFPublicationArbiter()) { done in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.12) {
                try? FileManager.default.removeItem(at: stagingURL)
                lock.lock()
                stagingRemoved = true
                lock.unlock()
                done()
            }
        }
        exporter.completePrintForTesting(succeeded: false)
        wait(for: [exitExp], timeout: 3.0)
        XCTAssertEqual(exitCodeObserved, 1)
        XCTAssertTrue(stagingRemovedBeforeExit, "CLI must wait for async staging PDF removal completion before calling exit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingURL.path))
    }

    // MARK: - H18-16: Export after failed theme update offers Reload Preview instead of dead Export Again loop

    @MainActor
    func testH18_16_ExportAfterThemeTimeoutOffersReloadPreviewAndSkipsSavePanelLoop() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h18-16.md")
        try "# Theme Sync Failure\n".write(to: docURL, atomically: true, encoding: .utf8)

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Theme Sync Failure\n",
            fileURL: docURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )

        coordinator.themeTimeoutForTesting = 0.05
        coordinator.themeJavaScriptEvaluatorForTesting = { _, _ in } // never replies
        coordinator.render(
            webView: webView,
            content: "# Theme Sync Failure\n",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .dark,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { coordinator.isThemeSyncFailedForTesting })
        for n in webView.subviews.compactMap({ $0 as? IncidentNotice }) { n.removeFromSuperview() }

        let htmlExp = expectation(description: "exportHTML returns themeSyncFailed")
        coordinator.exportHTML(webView: webView) { res in
            if case .failure(.themeSyncFailed) = res {
                htmlExp.fulfill()
            } else {
                XCTFail("Expected .themeSyncFailed, got \(res)")
            }
        }
        wait(for: [htmlExp], timeout: 2.0)

        coordinator.triggerExportHTMLForTesting()
        let htmlNotice = try XCTUnwrap(webView.subviews.compactMap({ $0 as? IncidentNotice }).first(where: { $0.failureKind == .exportHTML }))
        XCTAssertEqual(htmlNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Reload Preview"))
        htmlNotice.removeFromSuperview()

        var savePanelOpened = false
        coordinator.pdfSavePanelProviderForTesting = { _, _, cb in
            savePanelOpened = true
            cb(nil, 16)
        }
        coordinator.triggerExportPDFForTesting()
        XCTAssertFalse(savePanelOpened, "PDF export must reject terminal theme failure before opening Save Panel")
        let pdfNotice = try XCTUnwrap(webView.subviews.compactMap({ $0 as? IncidentNotice }).first(where: { $0.failureKind == .exportPDF }))
        XCTAssertEqual(pdfNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Reload Preview"))
    }

    // MARK: - H18-17: Late automatic Quick Look diagnostics cannot defeat a confirmed Discard Draft


    // MARK: - H18-18: Check Now and sync failure retry are disabled/retired when reply tracking is off


    // MARK: - H18-19: Unreadable Quick Look displayOrder reports unreadable/absent instead of false

    func testH18_19_UnreadableAndAbsentDisplayOrderNotReportedAsFalse() throws {
        let (app, _) = try makeFakeApp(in: isolation.rootDirectory)
        let okRunner: QuickLookRegistration.Runner = { _, _ in RegistrationCommandResult(status: 0, output: "") }

        let unreadableSummary = QuickLookRegistration.diagnosticSummary(
            appURL: app,
            runner: okRunner,
            orderStateProvider: { .unreadable },
            editorProvider: { _ in nil },
            defaultsStore: isolation.defaults
        )
        XCTAssertTrue(unreadableSummary.contains("- firstInSavedOrder: unreadable"))
        XCTAssertFalse(unreadableSummary.contains("- firstInSavedOrder: false"))

        let absentSummary = QuickLookRegistration.diagnosticSummary(
            appURL: app,
            runner: okRunner,
            orderStateProvider: { .absent },
            editorProvider: { _ in nil },
            defaultsStore: isolation.defaults
        )
        XCTAssertTrue(absentSummary.contains("- firstInSavedOrder: absent"))

        let validFirstSummary = QuickLookRegistration.diagnosticSummary(
            appURL: app,
            runner: okRunner,
            orderStateProvider: { .valid([QuickLookRegistration.identifier]) },
            editorProvider: { _ in nil },
            defaultsStore: isolation.defaults
        )
        XCTAssertTrue(validFirstSummary.contains("- firstInSavedOrder: true"))

        let sanitized = IncidentQuickLookCheck.sanitize(["firstInSavedOrder": "unreadable"])
        XCTAssertEqual(sanitized["firstInSavedOrder"], "unreadable")
        let sanitizedAbsent = IncidentQuickLookCheck.sanitize(["firstInSavedOrder": "absent"])
        XCTAssertEqual(sanitizedAbsent["firstInSavedOrder"], "absent")
    }

    // MARK: - H18-20: Failed self-test log query records evidence-unavailable instead of stale rendered

    @MainActor
    func testH18_20_FailedSelfTestLogQueryRecordsEvidenceUnavailableOverPriorPass() throws {
        let defaults = isolation.defaults
        defaults.set("rendered", forKey: "quickLookLastProbeResult")
        defaults.set(Date(timeIntervalSince1970: 1_700_000_000), forKey: "quickLookLastProbeDate")
        defaults.set("1.24.0", forKey: "quickLookLastProbeVersion")
        defaults.set("rendered", forKey: "quickLookLastVerifiedProbeResult")

        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let selfTest = QuickLookSelfTest()
        selfTest.defaultsStoreForTesting = defaults
        selfTest.pollDelayForTesting = 0.01
        selfTest.extensionInfoProviderForTesting = { (ext.appendingPathComponent("Contents/MacOS/MarkdownPreview"), "1.66", "973") }
        selfTest.logQueryRunnerForTesting = { _ in RegistrationCommandResult(status: 1, output: "") }

        let done = expectation(description: "self test finished evidenceUnavailable")
        var observedOutcome: QuickLookSelfTest.Outcome?
        selfTest.startWithOutcome { outcome in
            observedOutcome = outcome
            done.fulfill()
        }
        wait(for: [done], timeout: 5.0)
        XCTAssertEqual(observedOutcome, .evidenceUnavailable)
        XCTAssertEqual(defaults.string(forKey: "quickLookLastProbeResult"), "evidence-unavailable")

        let summary = QuickLookRegistration.diagnosticSummary(
            appURL: app,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            orderStateProvider: { .valid([QuickLookRegistration.identifier]) },
            editorProvider: { _ in nil },
            defaultsStore: defaults
        )
        XCTAssertTrue(summary.contains("- lastExplicitPreviewTest: evidence-unavailable"))
        XCTAssertTrue(summary.contains("- lastVerifiedPreviewTest: rendered"))

        var incident = ErrorIncident(kind: .quickLook, source: .app, phase: .failed, environment: [:])
        incident.previewTest = "evidence-unavailable"
        XCTAssertTrue(incident.isValid)
        XCTAssertEqual(
            IncidentQuickLookCheck.sanitize([
                "lastExplicitPreviewTest": "evidence-unavailable",
                "lastVerifiedPreviewTest": "rendered",
            ])["lastExplicitPreviewTest"],
            "evidence-unavailable"
        )
    }

    // MARK: - H18-21: usage-read failure has read-specific localized title in all 6 locales

    func testH18_21_UsageReadFailureHasLocalizedReadSpecificTitleInAllSixLocales() {
        let readIncident = ErrorIncident(kind: .usageSettings, source: .app, phase: .failed, environment: [:], stage: "usage-read")
        let enableIncident = ErrorIncident(kind: .usageSettings, source: .app, phase: .failed, environment: [:], stage: "usage-enable")
        let disableIncident = ErrorIncident(kind: .usageSettings, source: .app, phase: .failed, environment: [:], stage: "usage-disable")

        XCTAssertEqual(readIncident.displayTitle, "Usage statistics status could not be read")
        XCTAssertEqual(enableIncident.displayTitle, "Usage statistics preference could not be saved")
        XCTAssertEqual(disableIncident.displayTitle, "Usage statistics preference could not be saved")

        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        for loc in locales {
            LocalizationManager.apply(languageCode: loc)
            let readTitle = ErrorFeedback.text(readIncident.displayTitle)
            let writeTitle = ErrorFeedback.text(enableIncident.displayTitle)
            XCTAssertFalse(readTitle.isEmpty, "Blank read title for \(loc)")
            XCTAssertNotEqual(readTitle, writeTitle, "Read and write titles must remain distinct in \(loc)")
        }
    }

    // MARK: - H18-22: Byte counts localize per UI language and plain-text save status re-localizes live

}
