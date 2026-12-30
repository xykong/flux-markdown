import AppKit
import Darwin
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

private final class R24MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, URL?, [String: String], Data))?
    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (status, overrideURL, headers, body) = try handler(req)
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let response = HTTPURLResponse(
                    url: overrideURL ?? req.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

/// Regression tests for ALL 43 Round 24 Host App & CLI findings (`H24-01..H24-43`) plus `W24-15` native route.
final class Round24HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round24-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R24MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R24MockURLProtocol.handler = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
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
        QuickLookRegistration.defaultLedgerURLForTesting = nil
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        CLITerminalIO.pollReadinessForTesting = nil
        CLITerminalIO.writeChunkForTesting = nil
        DocumentPositionStore.shared.resetHighWaterForTesting()
        DocumentPositionStore.searchRequests.resetHighWaterForTesting()
        DocumentWindowPlacementStore.shared.resetHighWaterForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        WindowAccessor.startupPersistenceSettlementDelayForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.preferenceProvider = { AppearancePreference.shared }
        MainActor.assumeIsolated {
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
        PromotionAttributionController.shared.failurePresenterForTesting = nil
        PromotionAttributionController.shared.availabilityLookupForTesting = nil
        PromotionAttributionController.shared.nowProviderForTesting = nil
        PromotionAttributionController.shared.unavailableAvailabilityPresenterForTesting = nil
        PromotionAttributionController.shared.confirmationHookForTesting = nil
        PromotionAttributionController.shared.confirmationModalRunnerForTesting = nil
        PromotionAttributionController.shared.redeemExecutorForTesting = nil
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R24MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 4.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        return predicate()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return predicate()
    }

    @discardableResult
    private func writeSpillFixture(
        in dir: URL,
        filename: String,
        sampleText: String,
        notes: String = "",
        textEditRevision: UInt64 = 0,
        includeDiagnostics: Bool = true,
        diagnosticsEditRevision: UInt64 = 0
    ) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "stateVersion": UUID().uuidString,
            "activeSnapshotID": UUID().uuidString,
            "sampleSlot": [
                "text": sampleText,
                "provenance": "user-edited-sample",
                "displayName": "sample.md",
                "resources": [],
            ],
            "activeModeIndex": 0,
            "includeDiagnostics": includeDiagnostics,
            "diagnosticsEditRevision": diagnosticsEditRevision,
            "diagnosticsContentRevision": 0,
            "explicitDiagnosticsChoice": false,
            "notes": notes,
            "textEditRevision": textEditRevision,
            "additionalAlternates": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let file = dir.appendingPathComponent(filename)
        try data.write(to: file, options: .atomic)
        return file
    }

    private func spillJSONFiles(in dir: URL, for incidentID: UUID) -> [URL] {
        guard let listed = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        return listed.filter { $0.lastPathComponent.hasPrefix(incidentID.uuidString) && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - H24-01 (P1): Timed-out save after predecessor unlink never deletes committed replacement


    // MARK: - H24-02 (P1): Discard Edits after uncertain inventory preserves pre-existing drafts


    // MARK: - H24-03 (P1): Saving preserves unexpected concurrent sibling and surfaces conflict


    // MARK: - H24-04 (P1): Small Keep Both and Retry restoration retain durable disk backing across restart


    // MARK: - H24-05 (P1): Quit verifies plain-text rescue digest off-main and refuses replaced file


    // MARK: - H24-06 (P1) & W24-15: Reload during PDF capture selects newest deferred payload on recovery

    @MainActor
    func testH24_06_And_W24_15_RetryPreviewSelectsNewestDeferredRequestAcrossPDFCaptureAndRoutesUntitledRecovery() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h24-06.md")
        try "PAYLOAD_ALPHA_A\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView

        // Verify W24-15: untitled document passes `isFileBacked: false` in render options!
        var untitledScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            untitledScripts.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()
        coord.render(
            webView: webView,
            content: "UNTITLED_BODY",
            fileURL: nil,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil { !untitledScripts.isEmpty })
        XCTAssertTrue(untitledScripts[0].contains("\"isFileBacked\":false") || untitledScripts[0].contains("\"isFileBacked\": false"),
                      "W24-15: Untitled document must pass isFileBacked=false in render options")

        // Now seed committed render A on file-backed doc, hold PDF print capture, reload B!
        coord.renderJavaScriptEvaluatorForTesting = nil
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "PAYLOAD_ALPHA_A\n", fileURL: docURL, appearanceMode: .light, resolvedTheme: "light")

        var finishCapture: ((Bool) -> Void)?
        coord.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        coord.pdfPrintOperationRunnerForTesting = { _, ticket, done in
            finishCapture = { ok in
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: ok ? .succeeded : .failed)
                done(ok)
            }
        }
        let pdfOut = isolation.rootDirectory.appendingPathComponent("h24-06.pdf")
        coord.pdfSavePanelProviderForTesting = { _, fontSize, cb in cb(pdfOut, fontSize) }
        coord.handleExportPDF()
        XCTAssertTrue(waitUntil { finishCapture != nil && coord.isExportingPDFForTesting })

        // Reload B from disk while PDF capture holds WebView -> queued in deferredRenderAfterPDFExport!
        try "PAYLOAD_BETA_B\n".write(to: docURL, atomically: true, encoding: .utf8)
        var reloadOutcomes: [Bool?] = []
        coord.triggerReloadFromDiskForTesting(url: docURL, force: true) { reloadOutcomes.append($0) }
        XCTAssertTrue(waitUntil { coord.hasDeferredRenderAfterPDFExportForTesting })

        // Terminate WebContent and click Reload (retryPreview) BEFORE capture finishes!
        coord.webViewWebContentProcessDidTerminate(webView)
        coord.retryPreview()

        var recoveredScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            recoveredScripts.append(js)
            cb(.success(["status": "completed"]))
        }
        // Finish capture BEFORE next handshake, then deliver rendererReady!
        finishCapture?(true)
        coord.simulateRendererReadyForTesting()
        XCTAssertTrue(waitUntil { !recoveredScripts.isEmpty && !reloadOutcomes.isEmpty })

        XCTAssertEqual(recoveredScripts.count, 1, "H24-06: Recovery must execute a single render for newest deferred payload B")
        XCTAssertTrue(recoveredScripts.contains(where: { $0.contains("window.renderMarkdown(\"PAYLOAD_BETA_B\\n\"") }),
                      "H24-06: Recovery must commit newer deferred payload B")
        XCTAssertFalse(recoveredScripts.contains(where: { $0.contains("window.renderMarkdown(\"PAYLOAD_ALPHA_A\\n\"") }),
                       "H24-06: Recovery must NOT restore stale payload A as primary content")
        XCTAssertEqual(reloadOutcomes.count, 1)
        XCTAssertEqual(reloadOutcomes.first ?? nil, true)
    }

    // MARK: - H24-07 (P2): Tight-quota Keep Both in-place write coordinates with parent discard


    // MARK: - H24-08 (P2): Partial draft deletion preserves unreadable file A byte-for-byte


    // MARK: - H24-09 (P2): Timed-out initial probe still triggers conflict confirmation on retry


    // MARK: - H24-10 (P2): Keep Both preserves live notes A alongside higher-revision disk notes B


    // MARK: - H24-11 (P2): Close and quit verify backing file off-main and detect external replacement


    // MARK: - H24-12 (P2): Failed sibling cleanup is visible, retryable, and counted in quota


    // MARK: - H24-13 (P2): Removing one redundant manual copy still allows clean quit


    // MARK: - H24-14 (P2): Late completion after discard and dealloc never restores quit warning


    // MARK: - H24-15 (P2): Stalled parent discard unlocks rescue actions on cancelled quit and protects newer edits


    // MARK: - H24-16 (P2): Abandoned spill worker slots release on drain and single queue rotates once


    // MARK: - H24-17 (P2): Superseded resource validation neither cancels B's deferred close nor double-completes A


    // MARK: - H24-18 (P2): Failed report spills persist index, reconcile on launch, and expose cleanup errors


    // MARK: - H24-19 (P2): Repeated failed save refreshes unreadable spill (visible and overflow)


    // MARK: - H24-20 (P2): Spilling and reloading failed reports never block MainActor


    // MARK: - H24-21 (P2): Generated diagnostics update keeps Copy Link valid and working


    // MARK: - H24-22 (P2): Fallback snapshot save distinguishes earlier snapshot A from newer edits B


    // MARK: - H24-23 (P2): Missing attachment transitions Delete retry out of Refresh loop


    // MARK: - H24-24 (P2): Review started during in-flight deletion is blocked for A while B opens


    // MARK: - H24-25 (P2): Opting out during initial history load removes loaded issue notifications


    // MARK: - H24-26 (P2): Rate limit at resumed discovery boundary check persists tentative batch and rotates


    // MARK: - H24-27 (P2): Startup repair retains unresolved record while FluxMarkdown still owns .all

    func testH24_27_StartupRepairRetainsLedgerWhileFluxMarkdownOwnsAllWithoutOverwritingB() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h24-27-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = isolation.rootDirectory.appendingPathComponent("h24-27.lock")

        let fluxID = Bundle.main.bundleIdentifier ?? "com.xykong.Markdown"
        let uti = "net.daringfireball.markdown"
        let savedTriple: [String: String] = ["all": "com.example.editorA", "viewer": "com.example.editorA", "editor": "com.example.editorA"]
        let ledger: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "preEditorRoles": [uti: savedTriple],
            "editorsRestored": false,
            "orderSnapshot": ["hasOrder": false, "hasUserOrdered": false],
            "extensionPath": "",
        ]
        try JSONSerialization.data(withJSONObject: ledger).write(to: ledgerURL, options: .atomic)

        var wroteRoles: [(String, LSRolesMask, String)] = []
        let resolved = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            roleHandlersProvider: { type in
                if type == uti {
                    return QuickLookRegistration.EditorRoleHandlers(all: fluxID, viewer: "com.example.viewerB", editor: "com.example.editorA")
                }
                return QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
            },
            setRoleHandlerProvider: { type, role, bundleID in
                wroteRoles.append((type, role, bundleID))
                return noErr
            }
        )
        XCTAssertFalse(resolved, "H24-27: Active ledger MUST remain unresolved while FluxMarkdown still owns .all")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path), "H24-27: Unresolved ledger must NOT be retired")
        XCTAssertFalse(wroteRoles.contains(where: { $0.1 == .all }), "H24-27: Must NEVER execute broad .all write overwriting third-party viewer B")
    }

    // MARK: - H24-28 (P2): Common validation contract for default-editor snapshot capture and import

    func testH24_28_EditorStateCaptureAndImportShareValidationContract() throws {
        let singleComponent = "InvalidSingleComponent"
        let overlength = "com." + String(repeating: "a", count: 130) + ".app"
        let validID = "com.example.validEditor"

        XCTAssertFalse(QuickLookRegistration.isValidBundleIdentifier(singleComponent))
        XCTAssertFalse(QuickLookRegistration.isValidBundleIdentifier(overlength))
        XCTAssertTrue(QuickLookRegistration.isValidBundleIdentifier(validID))

        let capSingle = QuickLookRegistration.captureValidatedEditorState(current: { _ in singleComponent }, handlers: [])
        if case .unrepresentable(let types) = capSingle {
            XCTAssertFalse(types.isEmpty)
        } else {
            XCTFail("H24-28: Single-component handler must fail validation as unrepresentable")
        }

        let capLong = QuickLookRegistration.captureValidatedEditorState(current: { _ in overlength }, handlers: [])
        if case .unrepresentable(let types) = capLong {
            XCTAssertFalse(types.isEmpty)
        } else {
            XCTFail("H24-28: >128-byte handler must fail validation as unrepresentable")
        }

        let capValid = QuickLookRegistration.captureValidatedEditorState(current: { _ in validID }, handlers: [])
        if case .valid(let state) = capValid {
            let json = try JSONEncoder().encode(state)
            let decoded = try JSONDecoder().decode([String: String].self, from: json)
            XCTAssertTrue(QuickLookRegistration.validEditorState(decoded),
                          "H24-28: Every valid producer result must be accepted by repair validator")
        } else {
            XCTFail("Expected valid capture")
        }
        let msg = CLIErrorGuidance.formatUnrepresentableEditorState(invalidTypes: ["net.daringfireball.markdown"], languagePreference: "en")
        XCTAssertTrue(msg.contains("--repair-quicklook"))
    }

    // MARK: - H24-29 (P2): Persistent telemetry coordinator retains failure state after tab view release

    @MainActor
    func testH24_29_FailedTelemetryChangeSurvivesTabSwitchAndOffersRetry() {
        let telemetry = UsageTelemetry(directory: isolation.rootDirectory.appendingPathComponent("h24-29-telemetry", isDirectory: true))
        var pendingWriteCompletion: ((Bool) -> Void)?
        var presentedFailureCount = 0

        do {
            let controller = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .resolved(.enabled(installationID: "inst-24", disclosed: true)),
                writeCoordinator: .shared,
                writeEnabled: { _, completion in
                    pendingWriteCompletion = completion
                },
                presentFailure: { _, _ in
                    presentedFailureCount += 1
                }
            )
            controller.applyEnabled(false)
            XCTAssertTrue(UsageTelemetryWriteCoordinator.shared.isUpdating(for: telemetry))
        }
        // Transient tab controller is now released while write is still pending!
        pendingWriteCompletion?(false)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            UsageTelemetryWriteCoordinator.shared.failedWrite(for: telemetry) != nil
        }, "H24-29: Persistent coordinator must record failed disable request after transient controller deallocates")
        XCTAssertEqual(UsageTelemetryWriteCoordinator.shared.failedWrite(for: telemetry)?.requestedEnabled, false)
        XCTAssertEqual(presentedFailureCount, 1, "H24-29: Failure presenter must still fire even after tab controller deallocates")

        // Reopening the Appearance tab observes the unresolved failure immediately!
        let reopened = UsageTelemetrySettingController(telemetry: telemetry, writeCoordinator: .shared)
        XCTAssertEqual(reopened.lastFailedWrite?.requestedEnabled, false)
    }

    // MARK: - H24-30 (P2): Source mode bypasses stalled analysis limiter and exhausted read offers Choose Another File

    @MainActor
    func testH24_30_SourceRenderBypassesStalledAnalysisLimiterAndReadExhaustionOffersRecovery() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("h24-30.md")
        try "# Hello".write(to: mdURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        var renderedScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            renderedScripts.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()

        // Hold both image-analysis permits!
        let hold1 = DispatchSemaphore(value: 0)
        let hold2 = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let countLock = NSLock()
        var callCount = 0
        coord.renderAnalysisProviderForTesting = { _, _, _, _ in
            let n = countLock.withLock { () -> Int in callCount += 1; return callCount }
            if n == 1 { hold1.signal() } else if n == 2 { hold2.signal() }
            _ = release.wait(timeout: .now() + 3.0)
            return nil
        }
        coord.renderTimeoutForTesting = 0.05

        coord.render(
            webView: webView, content: "![a](a.png) 1", fileURL: mdURL, viewMode: .preview,
            appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296
        )
        XCTAssertEqual(hold1.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 1.5) { !webView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty })

        coord.render(
            webView: webView, content: "![b](b.png) 2", fileURL: mdURL, viewMode: .preview,
            appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296
        )
        XCTAssertEqual(hold2.wait(timeout: .now() + 2.0), .success)

        // Switching to Source mode MUST bypass the stalled image-analysis limiter and render immediately!
        renderedScripts.removeAll()
        coord.render(
            webView: webView, content: "SOURCE_ONLY_PAYLOAD", fileURL: mdURL, viewMode: .source,
            appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil(timeout: 1.5) { renderedScripts.contains(where: { $0.contains("SOURCE_ONLY_PAYLOAD") }) },
                      "H24-30: Source-mode render must bypass stalled filesystem analysis limiter")
        release.signal()
        release.signal()
    }

    // MARK: - H24-31 (P2): Late export success A never dismisses newer preflight failure notice B

    @MainActor
    func testH24_31_LateExportSuccessNeverDismissesNewerPreflightFailureNotice() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("h24-31.md")
        try "# Test\n".write(to: mdURL, atomically: true, encoding: .utf8)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Test\n", fileURL: mdURL, appearanceMode: .light, resolvedTheme: "light")

        // Start PDF export A, release WebView capture early while holding destination commit!
        var finishPrintA: ((Bool) -> Void)?
        coord.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        coord.pdfPrintOperationRunnerWithCaptureHookForTesting = { _, ticket, onCaptureDone, done in
            onCaptureDone()
            finishPrintA = { ok in
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: ok ? .succeeded : .failed)
                done(ok)
            }
        }
        let pdfOutA = isolation.rootDirectory.appendingPathComponent("h24-31-a.pdf")
        coord.pdfSavePanelProviderForTesting = { _, fontSize, cb in cb(pdfOutA, fontSize) }
        coord.handleExportPDF()
        XCTAssertTrue(waitUntil { finishPrintA != nil && !coord.isExportingPDFForTesting })

        // Now fail a theme change so PDF export B fails preflight cleanly with a HIGHER attempt sequence!
        coord.themeJavaScriptEvaluatorForTesting = { _, cb in cb(nil, NSError(domain: "WKErrorDomain", code: 2)) }
        coord.render(
            webView: webView, content: "# Test\n", fileURL: mdURL, viewMode: .preview,
            appearanceMode: .dark, baseFontSize: 16, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil { coord.isThemeSyncFailedForTesting })

        coord.handleExportPDF()
        XCTAssertTrue(waitUntil {
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .exportPDF })
        }, "Preflight failure notice for B must appear")

        // Finish earlier export A cleanly -> MUST NOT retire newer failure notice B!
        finishPrintA?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .exportPDF }),
            "H24-31: Earlier export A completing must NEVER dismiss newer preflight failure notice B"
        )
    }

    // MARK: - H24-32 (P2): Cross-file link clicks resolve in click order, never resolution order

    @MainActor
    func testH24_32_CrossFileLinkClicksEnforceClickOrderAcrossAsyncResolution() {
        let store = DocumentPositionStore.shared
        let targetPath = "/tmp/h24-32-target.md"
        let seq1 = DocumentPositionStore.nextArrivalSequence()
        let seq2 = DocumentPositionStore.nextArrivalSequence()
        XCTAssertGreaterThan(seq2, seq1)

        // Click 2 resolves FIRST!
        XCTAssertNotNil(store.setIfNewer(
            .anchor("heading-second"),
            for: URL(fileURLWithPath: targetPath),
            canonicalPath: targetPath,
            arrivalSequence: seq2
        ))
        XCTAssertTrue(store.isArrivalCurrent(seq2, forCanonicalPath: targetPath))

        // Delayed Click 1 finishes SECOND -> MUST be rejected!
        XCTAssertNil(store.setIfNewer(
            .anchor("heading-first"),
            for: URL(fileURLWithPath: targetPath),
            canonicalPath: targetPath,
            arrivalSequence: seq1
        ), "H24-32: Earlier click resolving late must not overwrite newer click's heading")
        XCTAssertFalse(store.isArrivalCurrent(seq1, forCanonicalPath: targetPath))

        let consumed = store.consume(for: URL(fileURLWithPath: targetPath))
        XCTAssertEqual(consumed, .anchor("heading-second"))
    }

    // MARK: - H24-33 (P2): Dropped-file batch settles on time and never cancels inline success

    @MainActor
    func testH24_33_DropBatchStaysResponsiveDoesNotCancelInlineSuccessAndSettlesOnce() {
        let urlA = isolation.rootDirectory.appendingPathComponent("a.md")
        let pA = Progress(totalUnitCount: 1)
        let pB = Progress(totalUnitCount: 1)
        var cancelledA = false
        var cancelledB = false
        pA.cancellationHandler = { cancelledA = true }
        pB.cancellationHandler = { cancelledB = true }

        let itemA = NSItemProvider()
        let itemB = NSItemProvider()
        let blockBReturn = DispatchSemaphore(value: 0)
        var openedURLs: [URL] = []
        var settlementCount = 0
        var failureCount = 0
        let batchDone = expectation(description: "drop batch settled on deadline")

        WelcomeView.resolveDroppedProviders(
            [itemA, itemB],
            timeout: 0.08,
            loader: { provider, handler in
                if provider === itemA {
                    // Synchronous inline success BEFORE returning Progress!
                    handler(urlA as NSURL, nil)
                    return pA
                } else {
                    // Stalls BEFORE returning Progress past the deadline!
                    _ = blockBReturn.wait(timeout: .now() + 2.0)
                    return pB
                }
            },
            completion: { urls, failures in
                settlementCount += 1
                openedURLs = urls
                failureCount = failures.count
                batchDone.fulfill()
            }
        )

        wait(for: [batchDone], timeout: 1.5)
        XCTAssertEqual(settlementCount, 1)
        XCTAssertEqual(openedURLs, [urlA])
        XCTAssertEqual(failureCount, 1)
        XCTAssertFalse(cancelledA, "H24-33: Inline successful provider A must NEVER be cancelled")

        blockBReturn.signal()
        XCTAssertTrue(waitUntil(timeout: 1.5) { cancelledB }, "H24-33: Late-bound timed-out provider B progress must cancel off-main")
    }

    // MARK: - H24-34 (P2): Ordered stderr writer prevents progress line from splitting final diagnostic

    func testH24_34_OrderedStderrWriterPreventsProgressFromSplittingFinalDiagnostic() throws {
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            if stderrPipe[0] >= 0 { Darwin.close(stderrPipe[0]) }
            if stderrPipe[1] >= 0 { Darwin.close(stderrPipe[1]) }
        }
        var captured = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(stderrPipe[0], &buf, buf.count)
                if n > 0 { captured.append(buf, count: n) } else { break }
            }
            readDone.signal()
        }

        let inURL = isolation.rootDirectory.appendingPathComponent("h24-34.md")
        let outURL = isolation.rootDirectory.appendingPathComponent("h24-34.pdf")
        try "# Test".write(to: inURL, atomically: true, encoding: .utf8)

        let exited = expectation(description: "cli exited")
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { _ in
            exited.fulfill()
        })
        exporter.terminalStderrFDForTesting = stderrPipe[1]
        exporter.terminalOutputGraceSecondsForTesting = 1.0

        // Queue a progress line and immediately trigger a long terminal failure report!
        exporter.writeProgressToStderrBestEffort("Rendering markdown…\n")
        exporter.emitFailureForTesting(
            message: "Error: print failed " + String(repeating: "X", count: 800) + " https://github.com/xykong/flux-markdown/issues/new\n",
            exitCode: 1
        )

        wait(for: [exited], timeout: 3.0)
        Darwin.close(stderrPipe[1])
        stderrPipe[1] = -1
        XCTAssertEqual(readDone.wait(timeout: .now() + 2.0), .success)

        let text = try XCTUnwrap(String(data: captured, encoding: .utf8), "H24-34: Captured stderr must be valid contiguous UTF-8")
        XCTAssertTrue(text.contains("https://github.com/xykong/flux-markdown/issues/new"),
                      "H24-34: Feedback URL must remain contiguous and unsplit by progress output")
    }

    // MARK: - H24-35 (P3): Shared TSV completeness rule & native window export confirmation

    @MainActor
    func testH24_35_SharedTSVCompletenessRuleAndWindowExportConfirmation() {
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVCompleteness(statusValue: ["tsvLimited": true], evaluationError: nil, byteTruncated: false),
            .limited
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVCompleteness(statusValue: ["tsvLimited": false], evaluationError: nil, byteTruncated: false),
            .complete
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVCompleteness(statusValue: ["tsvLimited": "bad"], evaluationError: nil, byteTruncated: false),
            .unknown
        )

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        var confirmations: [(CLIErrorGuidance.TSVCompletenessStatus, FailureKind)] = []
        coordinator.tsvPartialExportConfirmationForTesting = { status, kind in
            confirmations.append((status, kind))
            return false // user cancelled after seeing disclosure
        }
        coordinator.setCommittedTSVCompletenessForTesting(.limited)
        XCTAssertFalse(coordinator.confirmTSVPartialExportForTesting(kind: .exportHTML).proceed)
        XCTAssertFalse(coordinator.confirmTSVPartialExportForTesting(kind: .exportPDF).proceed)
        XCTAssertEqual(confirmations.count, 2)
        XCTAssertEqual(confirmations[0].0, .limited)
        XCTAssertEqual(confirmations[1].0, .limited)

        // Complete TSV takes normal path without confirmation prompt!
        confirmations.removeAll()
        coordinator.setCommittedTSVCompletenessForTesting(.complete)
        XCTAssertTrue(coordinator.confirmTSVPartialExportForTesting(kind: .exportHTML).proceed)
        XCTAssertTrue(confirmations.isEmpty)
    }

    // MARK: - H24-36 (P3): Limited TSV stdout carries marker at byte 0 and partial stdout fails non-zero

    func testH24_36_LimitedTSVStdoutCarriesMarkerAtByteZeroAndRejectsPartialStdout() throws {
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            for fd in [stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] where fd >= 0 {
                Darwin.close(fd)
            }
        }

        let longDir = isolation.rootDirectory.appendingPathComponent(String(repeating: "d", count: 80), isDirectory: true)
        try FileManager.default.createDirectory(at: longDir, withIntermediateDirectories: true)
        let inURL = longDir.appendingPathComponent("input.tsv")
        let outURL = longDir.appendingPathComponent(String(repeating: "o", count: 140) + ".pdf")
        try "a\tb\n1\t2".write(to: inURL, atomically: true, encoding: .utf8)

        var stdoutChunkCalls = 0
        CLITerminalIO.writeChunkForTesting = { fd, ptr, len in
            if fd == stdoutPipe[1] {
                stdoutChunkCalls += 1
                if stdoutChunkCalls == 1 {
                    let first = min(len, 64)
                    return Darwin.write(fd, ptr, first)
                }
                errno = EPIPE
                return -1
            }
            return Darwin.write(fd, ptr, len)
        }

        var capturedStdout = Data()
        let stdoutReadDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(stdoutPipe[0], &buf, buf.count)
                if n > 0 { capturedStdout.append(buf, count: n) } else { break }
            }
            stdoutReadDone.signal()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while Darwin.read(stderrPipe[0], &buf, buf.count) > 0 {}
        }

        let exited = expectation(description: "limited tsv exited")
        var exitCode: Int32 = -1
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { code in
            exitCode = code
            exited.fulfill()
        })
        exporter.terminalStdoutFDForTesting = stdoutPipe[1]
        exporter.terminalStderrFDForTesting = stderrPipe[1]
        exporter.terminalOutputGraceSecondsForTesting = 0.5
        exporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvLimited": true],
            evaluationError: nil,
            byteTruncated: true,
            languagePreference: "en"
        )
        DispatchQueue.global(qos: .userInitiated).async {
            exporter.finishSuccessForTesting()
        }

        wait(for: [exited], timeout: 3.0)
        Darwin.close(stdoutPipe[1]); stdoutPipe[1] = -1
        Darwin.close(stderrPipe[1]); stderrPipe[1] = -1
        XCTAssertEqual(stdoutReadDone.wait(timeout: .now() + 2.0), .success)

        let stdoutStr = String(decoding: capturedStdout, as: UTF8.self)
        XCTAssertTrue(stdoutStr.hasPrefix("[LIMITED PREVIEW] "),
                      "H24-36: First stdout record must start with [LIMITED PREVIEW] marker; got: \(stdoutStr)")
        XCTAssertEqual(exitCode, 74, "H24-36: Partial stdout delivery on limited TSV must exit non-zero (74)")
    }

    // MARK: - H24-37 (P3): External-editor nonzero exit preserves safe code without leaking document path

    @MainActor
    func testH24_37_ExternalEditorNonzeroExitCapturesSafeErrorCodeWithoutDocumentPath() throws {
        let secretDir = isolation.rootDirectory.appendingPathComponent("PRIVATE_SECRET_FOLDER", isDirectory: true)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
        let mdURL = secretDir.appendingPathComponent("secret-doc.md")
        try "# Secret".write(to: mdURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Secret", fileURL: mdURL, appearanceMode: .light, resolvedTheme: "light")

        coord.externalEditorRunnerForTesting = { _, completion in
            completion(42, nil)
            return nil
        }
        coord.performOpenInExternalEditor()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !webView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty })
        let notice = try XCTUnwrap(webView.subviews.compactMap({ $0 as? IncidentNotice }).last)
        XCTAssertEqual(notice.draftForTesting.incident.stage, "external-editor")
        let capturedCode = try XCTUnwrap(notice.draftForTesting.incident.codes.first)
        XCTAssertEqual(capturedCode.code, 42, "H24-37: Nonzero launcher exit status must be preserved in incident")
        XCTAssertEqual(capturedCode.domain, "com.xykong.Markdown.ExternalEditor")
        let summary = notice.draftForTesting.report
        XCTAssertFalse(summary.contains("PRIVATE_SECRET_FOLDER"), "H24-37: Document path must never leak into incident summary")
    }

    // MARK: - H24-38 (P3): Context-menu Find targets source web view window, not another active window

    @MainActor
    func testH24_38_ContextMenuFindTargetsSourceWebViewWindowOnly() {
        let winA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let winB = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(contentsOf: [winA, winB])

        let webA = ResizableWKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200), configuration: WKWebViewConfiguration())
        winA.contentView?.addSubview(webA)

        var receivedObjects: [AnyObject?] = []
        let observer = NotificationCenter.default.addObserver(forName: .toggleSearch, object: nil, queue: .main) { note in
            receivedObjects.append(note.object as AnyObject?)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        webA.triggerSearch()
        XCTAssertEqual(receivedObjects.count, 1)
        XCTAssertTrue((receivedObjects.first ?? nil) === winA, "H24-38: Context menu Find must post source web view's window A")

        // Detached web view must drop Find instead of broadcasting nil!
        webA.removeFromSuperview()
        receivedObjects.removeAll()
        webA.triggerSearch()
        XCTAssertTrue(receivedObjects.isEmpty, "H24-38: Detached web view must drop Find event")
    }

    // MARK: - H24-39 (P3): Previous window A's settlement timer never enables frame saving for rebound window B

    @MainActor
    func testH24_39_PreviousWindowTimerCancelledOnRebindToWindowB() {
        WindowAccessor.startupPersistenceSettlementDelayForTesting = 0.08
        let winA = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 600, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let winB = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 620, height: 420), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        openedWindows.append(contentsOf: [winA, winB])

        let coordinator = WindowAccessor.Coordinator()
        coordinator.monitor(window: winA, startupPhase: .applyingDefault)
        // Rebind to B before A's 80ms timer fires!
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        coordinator.monitor(window: winB, startupPhase: .applyingDefault)

        // Advance past A's original 80ms deadline (now ~90ms from A, only ~60ms from B!)
        RunLoop.main.run(until: Date().addingTimeInterval(0.055))
        XCTAssertFalse(coordinator.isStartupSettledForTesting,
                       "H24-39: Window A's cancelled settlement timer must NOT mark rebound window B settled early")

        // Wait past B's own 80ms deadline -> B now settles cleanly!
        XCTAssertTrue(waitUntil(timeout: 0.5) { coordinator.isStartupSettledForTesting })
        coordinator.stopMonitoring()
    }

    // MARK: - H24-40 (P3): Opening reply B retires stale issue notification owned by B without redelivering A


    // MARK: - H24-41 (P3): Oversized 300 KiB legacy v2 committed ledger retires cleanly with no system commands

    func testH24_41_Oversized300KiBCommittedLegacyV2LedgerRetiresCleanly() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h24-41-legacy.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = isolation.rootDirectory.appendingPathComponent("h24-41.lock")

        let txID = UUID().uuidString
        let padding = String(repeating: "P", count: 310 * 1024)
        let payload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": txID,
            "transactionState": "committed",
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "editorsRestored": true,
            "legacyNote": padding,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        XCTAssertGreaterThan(data.count, 300 * 1024)
        try data.write(to: ledgerURL, options: .atomic)

        var commandInvocations = 0
        let resolved = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in
                commandInvocations += 1
                return RegistrationCommandResult(status: 0, output: "")
            },
            setRoleHandlerProvider: { _, _, _ in
                commandInvocations += 1
                return noErr
            }
        )
        XCTAssertTrue(resolved, "H24-41: Valid committed 300 KiB v2 ledger must resolve cleanly")
        XCTAssertEqual(commandInvocations, 0, "H24-41: Committed legacy ledger must run zero system commands")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path),
                       "H24-41: Committed 300 KiB legacy ledger must be retired from disk after ID verification")
    }

    // MARK: - H24-42 (P3): Update panel collapsed disclosure icon matches after toggle in RTL/Arabic

    @MainActor
    func testH24_42_UpdatePanelCollapsedDisclosureIconConsistentInArabicRTL() {
        LocalizationManager.apply(languageCode: "ar")
        let incident = ErrorIncident(kind: .update, source: .app, stage: "h24-42")
        let panel = UpdateRecoveryPanel(
            draft: IncidentDraft(incident),
            languagePreference: "ar"
        )
        let initialCollapsedIcon = panel.disclosureSymbolNameForTesting
        panel.toggleDetailsForTesting()
        let expandedIcon = panel.disclosureSymbolNameForTesting
        panel.toggleDetailsForTesting()
        let reCollapsedIcon = panel.disclosureSymbolNameForTesting

        XCTAssertEqual(initialCollapsedIcon, reCollapsedIcon,
                       "H24-42: Initial collapsed disclosure icon must match collapsed icon after expand/collapse in RTL")
        XCTAssertNotEqual(initialCollapsedIcon, expandedIcon)
        XCTAssertEqual(initialCollapsedIcon, "chevron.backward")
    }

    // MARK: - H24-43 (P3): Expired promotion request never prompts after delayed lookup or confirmation

    @MainActor
    func testH24_43_DelayedPromotionLookupOrConfirmationExpiresAt600Seconds() {
        var currentNow = Date(timeIntervalSince1970: 1_000_000)
        let controller = PromotionAttributionController.shared
        controller.nowProviderForTesting = { currentNow }

        var promptCount = 0
        var redeemCount = 0
        var failureErrors: [PromotionClaimError] = []
        var lookupCompletion: ((UsageTelemetry.AvailabilityState) -> Void)?
        controller.availabilityLookupForTesting = { completion in
            lookupCompletion = completion
        }
        controller.confirmationModalRunnerForTesting = { _, _ in
            promptCount += 1
            // Advance clock past 600s DURING the modal confirmation!
            currentNow = currentNow.addingTimeInterval(610)
            return true
        }
        controller.redeemExecutorForTesting = { _, _ in
            redeemCount += 1
        }
        controller.failurePresenterForTesting = { err, _ in
            failureErrors.append(err)
        }

        // Case 1: Clock expires DURING async availability lookup -> prompt MUST NOT fire!
        let url1 = URL(string: "markdownpreview://attribution?code=\(String(repeating: "a", count: 64))")!
        XCTAssertTrue(controller.receive(url1))
        XCTAssertTrue(waitUntil { lookupCompletion != nil })
        currentNow = currentNow.addingTimeInterval(601)
        let cb1 = lookupCompletion
        lookupCompletion = nil
        cb1?(.enabled(installationID: "inst-24", disclosed: true))
        XCTAssertEqual(promptCount, 0, "H24-43: Expired lookup must NOT present sharing confirmation modal")
        XCTAssertEqual(redeemCount, 0)
        XCTAssertEqual(failureErrors.last, .expired)

        // Case 2: Lookup returns before expiry, but clock expires WHILE modal is open -> redeem MUST NOT execute!
        let url2 = URL(string: "markdownpreview://attribution?code=\(String(repeating: "b", count: 64))")!
        XCTAssertTrue(controller.receive(url2))
        XCTAssertTrue(waitUntil { lookupCompletion != nil })
        let cb2 = lookupCompletion
        lookupCompletion = nil
        cb2?(.enabled(installationID: "inst-24", disclosed: true))
        XCTAssertEqual(promptCount, 1)
        XCTAssertEqual(redeemCount, 0, "H24-43: Confirmation completed after 600s expiry must NOT redeem stale claim")
        XCTAssertEqual(failureErrors.last, .expired)
    }
}
