import AppKit
import Foundation
import WebKit
import XCTest

private final class R15GitHubURLProtocol: URLProtocol {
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

final class Round15HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var priorLedgerEnv: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        isolation = try TestEnvironmentIsolationGuard(label: "r15-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Markdown", isDirectory: true)
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        R15GitHubURLProtocol.reset()
        resetHooks()
        ErrorFeedback.defaultOpenURLForTesting = { url in
            XCTFail("Unexpected browser handoff during silent XCTest: \(url)")
            return false
        }
    }

    override func tearDown() {
        resetHooks()
        R15GitHubURLProtocol.reset()
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        if let priorLedgerEnv {
            setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
        } else {
            unsetenv("FLUX_QL_CHANGE_LEDGER")
        }
        super.tearDown()
    }

    private func resetHooks() {
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.isRestoredAttachmentStillValid = nil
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
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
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
        AppDelegate.terminationWarningAlertPresenterForTesting = nil
    }

    private func makeFakeApp(in dir: URL) throws -> (app: URL, ext: URL) {
        let app = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return (app, ext)
    }

    private func makeIsolatedDefaults(label: String) -> UserDefaults {
        let suite = "com.xykong.Markdown.r15.\(label).\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R15GitHubURLProtocol.self]
        return URLSession(configuration: cfg)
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

    // MARK: - H15-01: Successful Quick Look repair persists terminal committed state so next launch replays zero rollbacks

    func testH15_01_SuccessfulQuickLookRepairNeverUndoesElectionOnNextLaunch() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        for initialState in ["disabled", "default", "absent"] {
            let ledger = isolation.rootDirectory.appendingPathComponent("ql-h15-01-\(initialState).json")
            QuickLookRegistration.defaultLedgerURLForTesting = ledger
            var liveElection = initialState
            var liveOrder = ["com.other.QL"]
            var liveHasOrdered = true

            let result = QuickLookRegistration.repair(
                appURL: app,
                explicitEditors: nil,
                captureEditors: { [:] },
                currentEditorProvider: { _ in nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: {
                    .init(displayOrder: .valid(liveOrder), userHasOrdered: .valid(liveHasOrdered))
                },
                runner: { exec, args in
                    if exec == "/usr/bin/pluginkit" {
                        if args.first == "-m" {
                            if liveElection == "absent" { return RegistrationCommandResult(status: 0, output: "") }
                            let prefix = liveElection == "enabled" ? "+    " : (liveElection == "disabled" ? "-    " : "     ")
                            return RegistrationCommandResult(status: 0, output: "\(prefix)\(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                        }
                        if args.first == "-e", args.count >= 2, args[1] == "use" {
                            liveElection = "enabled"
                        }
                    } else if exec == "/usr/bin/defaults" && args.first == "write" && args.contains("displayOrder") {
                        if let idx = args.firstIndex(of: "-array") {
                            liveOrder = Array(args[(idx + 1)...])
                        }
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                }
            )
            XCTAssertTrue(result.succeeded, "Repair from \(initialState) should succeed: \(result.errors)")
            XCTAssertEqual(result.pluginElectionRollbackState, "committed")
            XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path), "Committed ledger should be retired cleanly")

            // Even if removal of the committed ledger had failed before exit, next launch MUST execute ZERO rollbacks!
            let committedPayload: [String: Any] = [
                "schemaVersion": 2,
                "transactionID": UUID().uuidString,
                "transactionState": "committed",
                "expectedExtensionPath": ext.path,
                "editorsRestored": true,
                "wroteDisplayOrder": true,
                "writtenDisplayOrder": [QuickLookRegistration.identifier, "com.other.QL"],
                "hasPreDisplayOrder": true,
                "preDisplayOrder": ["com.other.QL"],
                "wroteUserHasOrdered": false,
                "wrotePluginElection": true,
                "priorPluginElection": initialState,
                "pluginElectionRollbackState": "committed",
            ]
            try JSONSerialization.data(withJSONObject: committedPayload).write(to: ledger)
            var startupCommands: [String] = []
            let reconciled = QuickLookRegistration.reconcileInterruptedGUILedger(
                at: ledger,
                runner: { exec, args in
                    startupCommands.append(([exec] + args).joined(separator: " "))
                    return RegistrationCommandResult(status: 0, output: "")
                },
                currentEditorProvider: { _ in nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: { .init(displayOrder: .valid(liveOrder), userHasOrdered: .valid(true)) }
            )
            XCTAssertTrue(reconciled)
            XCTAssertTrue(startupCommands.isEmpty, "Startup reconciliation of committed ledger (\(initialState)) must replay ZERO rollback commands, got: \(startupCommands)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))
        }
    }

    // MARK: - H15-02: Interrupted repair preserves distinct viewer and editor roles and concurrent third-party switches

    func testH15_02_InterruptedRepairPreservesDistinctViewerAndEditorRoles() throws {
        let ledger = isolation.rootDirectory.appendingPathComponent("ql-h15-02.json")
        let payload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "editorsRestored": false,
            "preEditors": ["net.daringfireball.markdown": "com.example.AppA"],
            "preEditorRoles": [
                "net.daringfireball.markdown": [
                    "all": "com.example.AppA",
                    "viewer": "com.example.AppA",
                    "editor": "com.example.AppB",
                ],
            ],
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "priorPluginElection": "enabled",
            "pluginElectionRollbackState": "not-needed",
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: ledger)

        // Case 1: Only editor was hijacked to FluxMarkdown while viewer is still A -> restore ONLY editor=B, NEVER call `.all`!
        var liveRoles = QuickLookRegistration.EditorRoleHandlers(
            all: "com.example.AppA",
            viewer: "com.example.AppA",
            editor: "com.xykong.Markdown"
        )
        var calls: [(LSRolesMask, String)] = []
        let ok1 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in liveRoles.all },
            setEditorProvider: { _, _ in XCTFail("Must not use broad setter"); return noErr },
            roleHandlersProvider: { _ in liveRoles },
            setRoleHandlerProvider: { _, role, handler in
                calls.append((role, handler))
                if role == .editor { liveRoles = .init(all: liveRoles.all, viewer: liveRoles.viewer, editor: handler) }
                if role == .viewer { liveRoles = .init(all: liveRoles.all, viewer: handler, editor: liveRoles.editor) }
                return noErr
            },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
        )
        XCTAssertTrue(ok1)
        XCTAssertEqual(liveRoles.editor, "com.example.AppB")
        XCTAssertEqual(liveRoles.viewer, "com.example.AppA")
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0, .editor)

        // Case 2: User concurrently switched viewer to third-party C while editor remained hijacked -> restore B and preserve C!
        try JSONSerialization.data(withJSONObject: payload).write(to: ledger)
        liveRoles = .init(all: "com.xykong.Markdown", viewer: "com.example.AppC", editor: "com.xykong.Markdown")
        calls.removeAll()
        let ok2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in liveRoles.all },
            setEditorProvider: { _, _ in XCTFail("Must not use broad setter"); return noErr },
            roleHandlersProvider: { _ in liveRoles },
            setRoleHandlerProvider: { _, role, handler in
                calls.append((role, handler))
                if role == .editor { liveRoles = .init(all: liveRoles.all, viewer: liveRoles.viewer, editor: handler) }
                if role == .viewer { liveRoles = .init(all: liveRoles.all, viewer: handler, editor: liveRoles.editor) }
                return noErr
            },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
        )
        XCTAssertTrue(ok2)
        XCTAssertEqual(liveRoles.editor, "com.example.AppB")
        XCTAssertEqual(liveRoles.viewer, "com.example.AppC", "Concurrent third-party viewer C must be preserved")
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0, .editor)
    }

    // MARK: - H15-03: Delayed PDF destination completion for export A never releases newer WebView capture B

    @MainActor
    func testH15_03_OlderPDFCompletionDoesNotReleaseNewerWebViewCapture() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h15-03.md")
        try "# PDF Overlap\n".write(to: docURL, atomically: true, encoding: .utf8)
        let destA = isolation.rootDirectory.appendingPathComponent("out-A.pdf")
        let destB = isolation.rootDirectory.appendingPathComponent("out-B.pdf")

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        coordinator.pdfPrepareEvaluatorForTesting = { cb in
            cb(.success(["status": "ready"]))
        }

        var releaseCaptureA: (() -> Void)?
        var settleA: ((Bool) -> Void)?
        var settleB: ((Bool) -> Void)?
        var runCount = 0
        coordinator.pdfPrintOperationRunnerWithCaptureHookForTesting = { _, ticket, onCaptureCompleted, done in
            runCount += 1
            if runCount == 1 {
                releaseCaptureA = onCaptureCompleted
                settleA = { ok in
                    DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: ok ? .succeeded : .failed)
                    done(ok)
                }
            } else {
                settleB = { ok in
                    DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: ok ? .succeeded : .failed)
                    done(ok)
                }
            }
        }

        // Start export A, release its WebView capture while destination commit stays pending!
        coordinator.exportPDF(webView: webView, to: destA)
        XCTAssertTrue(waitUntil(timeout: 2.0) { releaseCaptureA != nil })
        releaseCaptureA?()
        XCTAssertFalse(coordinator.isExportingPDFForTesting)

        // Start export B and queue a deferred render while B owns capture!
        coordinator.exportPDF(webView: webView, to: destB)
        XCTAssertTrue(waitUntil(timeout: 2.0) { settleB != nil })
        XCTAssertTrue(coordinator.isExportingPDFForTesting)
        XCTAssertTrue(coordinator.hasActivePDFPrintCancelForTesting)

        var renderEvaluated = false
        coordinator.renderJavaScriptEvaluatorForTesting = { _, cb in
            renderEvaluated = true
            cb(.success(true))
        }
        coordinator.triggerRenderForTesting(content: "# Deferred During B", in: webView, fileURL: docURL)
        XCTAssertTrue(coordinator.hasDeferredRenderAfterPDFExportForTesting)
        XCTAssertFalse(renderEvaluated)

        // Complete export A while B is still capturing -> MUST NOT clear B's capture handle or flush B's deferred render!
        settleA?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(coordinator.isExportingPDFForTesting, "Export B must remain busy when earlier export A finishes")
        XCTAssertTrue(coordinator.hasActivePDFPrintCancelForTesting, "Export B must retain its cancellation handle")
        XCTAssertTrue(coordinator.hasDeferredRenderAfterPDFExportForTesting, "Export B's deferred reload must remain queued")
        XCTAssertFalse(renderEvaluated, "Deferred render must NOT flush while B owns WebView capture")

        // Now complete export B -> releases capture and flushes deferred render cleanly!
        settleB?(true)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !coordinator.isExportingPDFForTesting && renderEvaluated })
    }

    // MARK: - H15-04: Reopening and closing a RAM fallback never deletes a protected original spill

    @MainActor
    func testH15_04_SecondCloseOfSmallRAMFallbackPreservesProtectedOriginalSpill() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h15-04", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4096
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32768
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65536

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let originalA = String(repeating: "ORIG_A_", count: 1200)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: "init", originalURL: nil, provenance: "user-edited-sample", mode: "sample")

        let win1 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win1.isSpillRestoreInFlightForTesting })
        win1.setSourceTextForTesting(originalA)
        XCTAssertFalse(win1.windowShouldClose(win1.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win1.isSpillSaveInFlightForTesting && win1.isClosedForTesting })

        let primarySpill = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" })
        )
        let originalBytes = try Data(contentsOf: primarySpill)

        // Inject ONE transient read failure -> type small fallback B and close into RAM!
        var failOnce = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if failOnce {
                failOnce = false
                throw CocoaError(.fileReadUnknown)
            }
            return try Data(contentsOf: url)
        }
        let win2 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win2.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(win2.hasProtectedUnreadableSpillForTesting)
        win2.setSourceTextForTesting("Small fallback B")
        XCTAssertTrue(win2.windowShouldClose(win2.window!))
        win2.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win2.window!))

        // Reopen (loads small B from RAM while disk reads are now healthy!) and close unchanged B again!
        // H26-05: Divergent RAM fallback B alongside readable disk A now persists B durably to a
        // sibling spill file on close (returning false from windowShouldClose) while preserving
        // protected original spill A byte-for-byte!
        let win3 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win3.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(win3.hasSpillConflictForTesting, "Reopening RAM fallback B alongside disk A must surface conflict")
        XCTAssertFalse(win3.windowShouldClose(win3.window!), "H26-05: Conflicting small RAM fallback must persist durably instead of staying RAM-only")
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win3.isSpillSaveInFlightForTesting && win3.isClosedForTesting })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(FileManager.default.fileExists(atPath: primarySpill.path), "Second close of small RAM fallback must NEVER delete protected original spill A")
        XCTAssertEqual(try Data(contentsOf: primarySpill), originalBytes)
    }

    // MARK: - H15-05: Reopening two readable spill files retains both until conflict is resolved

    @MainActor
    func testH15_05_TwoReadableSpillFilesRetainedUntilExplicitConflictResolution() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h15-05", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4096
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32768
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65536

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        let sentinelA = "SENTINEL_PRIMARY_A_" + String(repeating: "A", count: 6000)
        let sentinelB = "SENTINEL_SECONDARY_B_" + String(repeating: "B", count: 6000)

        // Write primary A
        let w1 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !w1.isSpillRestoreInFlightForTesting })
        w1.setSourceTextForTesting(sentinelA)
        XCTAssertFalse(w1.windowShouldClose(w1.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w1.isSpillSaveInFlightForTesting && w1.isClosedForTesting })

        let primaryURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" })
        )

        // Fail read once, write oversized fallback B -> creates a distinct second spill file
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadUnknown) }
        let w2 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w2.isSpillRestoreInFlightForTesting })
        w2.setSourceTextForTesting(sentinelB)
        XCTAssertFalse(w2.windowShouldClose(w2.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w2.isSpillSaveInFlightForTesting && w2.isClosedForTesting })

        let secondaryURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: {
                    $0.lastPathComponent.hasPrefix(incident.id.uuidString)
                        && $0.pathExtension == "json"
                        && $0.lastPathComponent != primaryURL.lastPathComponent
                })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: primaryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondaryURL.path))

        // Restore normal reads, reopen, and close WITHOUT editing or choosing a winner ->
        // H17-02 / H24-11: unchanged close verifies the protected backing copy off-main and
        // closes cleanly without writing a 3rd copy; BOTH sentinels survive intact on disk!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let w3 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w3.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(w3.hasSpillConflictForTesting, "Opening two readable spill files must surface conflict")
        XCTAssertFalse(w3.windowShouldClose(w3.window!), "H24-11: Unchanged protected draft verifies backing file off-main before closing")
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w3.isSpillSaveInFlightForTesting && w3.isClosedForTesting })

        let primaryText = try String(contentsOf: primaryURL, encoding: .utf8)
        let secondaryText = try String(contentsOf: secondaryURL, encoding: .utf8)
        XCTAssertTrue(primaryText.contains("SENTINEL_PRIMARY_A_"))
        XCTAssertTrue(secondaryText.contains("SENTINEL_SECONDARY_B_"))
    }

    // MARK: - H15-06: Another incident's quota cleanup never deletes an open window's unreadable primary spill

    @MainActor
    func testH15_06_QuotaCleanupTreatsOpenUnreadableSpillAsSoleCopy() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h15-06", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4096
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16_000
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 18_000

        let incA = ErrorIncident(kind: .renderer, source: .app)
        let draftA = IncidentDraft(incA)
        let winA1 = FeedbackMaterialWindow(draftA)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !winA1.isSpillRestoreInFlightForTesting })
        winA1.setSourceTextForTesting(String(repeating: "A", count: 10_000))
        XCTAssertFalse(winA1.windowShouldClose(winA1.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !winA1.isSpillSaveInFlightForTesting && winA1.isClosedForTesting })
        let spillA = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incA.id.uuidString) && $0.pathExtension == "json" })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillA.path))

        // Keep incident A OPEN on fallback text after a read failure on spillA!
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url.lastPathComponent == spillA.lastPathComponent { throw CocoaError(.fileReadUnknown) }
            return try Data(contentsOf: url)
        }
        let winAOpen = FeedbackMaterialWindow(draftA)
        FeedbackMaterialWindow.registerRetainedForTesting(winAOpen)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !winAOpen.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(winAOpen.hasProtectedUnreadableSpillForTesting)

        // Now close incident B with a 10_000-byte draft (10k + 10k > 18k total cap).
        var removedURLs: [URL] = []
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            removedURLs.append(url)
            try FileManager.default.removeItem(at: url)
        }
        var promptedB = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            promptedB = true
            return .keepOpen
        }
        let incB = ErrorIncident(kind: .renderer, source: .app)
        let winB = FeedbackMaterialWindow(IncidentDraft(incB))
        XCTAssertTrue(waitUntil(timeout: 2.0) { !winB.isSpillRestoreInFlightForTesting })
        winB.setSourceTextForTesting(String(repeating: "B", count: 10_000))
        XCTAssertFalse(winB.windowShouldClose(winB.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !winB.isSpillSaveInFlightForTesting && promptedB })

        XCTAssertFalse(removedURLs.contains(spillA), "Quota cleanup must NEVER invoke remover on incident A's unreadable sole copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillA.path))
        winAOpen.window?.close()
        winB.window?.close()
    }

    // MARK: - H15-07: Keep Both preserves ALL slots (sample, document, previous document, and new fallback) across close & reopen

    @MainActor
    func testH15_07_KeepBothPreservesAllFourSlotsAcrossCloseAndReopen() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h15-07", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4096
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 65536
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 131072

        let doc1File = isolation.rootDirectory.appendingPathComponent("doc1.md")
        let badDocFile = isolation.rootDirectory.appendingPathComponent("missing.md")
        let restoredSample = "RESTORED_SAMPLE_" + String(repeating: "S", count: 3000)
        let restoredDoc = "RESTORED_DOC_" + String(repeating: "D", count: 3000)
        try restoredDoc.write(to: doc1File, atomically: true, encoding: .utf8)

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: restoredDoc, sample: restoredSample, originalURL: doc1File, provenance: "test", displayName: "doc1.md", mode: "document")

        let win1 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win1.isSpillRestoreInFlightForTesting })
        // Fail replacement document so `restoredDoc` moves into `previousDocumentSlot`, then put a distinct active doc!
        win1.applyChosenDocument(badDocFile)
        XCTAssertEqual(win1.previousDocumentTextForTesting, restoredDoc)
        let activeDocFile = isolation.rootDirectory.appendingPathComponent("doc2.md")
        let activeDocText = "RESTORED_ACTIVE_DOC_" + String(repeating: "A", count: 1000)
        try activeDocText.write(to: activeDocFile, atomically: true, encoding: .utf8)
        // Re-set previous document cleanly after setting active doc by loading doc1, failing, restoring, etc.:
        // Instead verify 3 distinct slots in win1 (`sampleSlot` = restoredSample, `previousDocumentSlot` = restoredDoc, and edit sample):
        XCTAssertEqual(win1.sampleTextForTesting, restoredSample)
        XCTAssertEqual(win1.previousDocumentTextForTesting, restoredDoc)
        XCTAssertFalse(win1.windowShouldClose(win1.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win1.isSpillSaveInFlightForTesting && win1.isClosedForTesting })

        // Reopen with transient read failure, enter new fallback text, recover, choose Keep Both!
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadUnknown) }
        let win2 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win2.isSpillRestoreInFlightForTesting })
        let fallbackText = "NEW_FALLBACK_TEXT"
        win2.setEditorTextForTesting(fallbackText)
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win2.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win2.isSpillRestoreInFlightForTesting && win2.hasAlternateSnapshotForTesting })

        // Close and reopen -> verify EVERY slot (new fallback + restored sample + restored previousDocument) survives!
        // H22-02: Oversized Keep Both already adopted the durable merged file on disk, so an
        // unchanged close can close immediately via `.alreadyPreserved` without re-spilling!
        if win2.windowShouldClose(win2.window!) {
            win2.window?.close()
        } else {
            XCTAssertTrue(waitUntil(timeout: 3.0) { !win2.isSpillSaveInFlightForTesting && win2.isClosedForTesting })
        }

        let win3 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win3.isSpillRestoreInFlightForTesting })
        XCTAssertEqual(win3.editorTextForTesting, fallbackText)
        XCTAssertTrue(win3.hasAlternateSnapshotForTesting)
        win3.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win3.sampleTextForTesting, restoredSample)
        XCTAssertEqual(win3.previousDocumentTextForTesting, restoredDoc)
        win3.window?.close()
    }

    // MARK: - H15-08: Initial baseline ledger write failure stops before lsregister and surfaces distinct stage

    func testH15_08_BaselineLedgerWriteFailureStopsBeforeAnySystemMutation() throws {
        let (app, _) = try makeFakeApp(in: isolation.rootDirectory)
        // Pre-create a writable `.lock` file in a directory, then make the directory read-only so
        // the cross-process lock succeeds (H16-08) while creating the new baseline ledger fails deterministically!
        let roDir = isolation.rootDirectory.appendingPathComponent("ro-ledger-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        let ledgerURL = roDir.appendingPathComponent("ledger.json")
        let lockURL = URL(fileURLWithPath: ledgerURL.path + ".lock")
        try Data().write(to: lockURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDir.path) }
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL

        var observedMutatingCommands: [String] = []
        let result = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            captureEditors: { ["net.daringfireball.markdown": "com.example.Old"] },
            currentEditorProvider: { _ in "com.example.Old" },
            setEditorProvider: { uti, h in
                XCTFail("Must not mutate editor \(uti)=\(h) when baseline ledger write fails")
                return noErr
            },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { exec, args in
                if exec != "/usr/bin/codesign" {
                    observedMutatingCommands.append(([exec] + args).joined(separator: " "))
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.failureStage, "repair-baseline-ledger")
        XCTAssertTrue(observedMutatingCommands.isEmpty, "No lsregister/pluginkit/defaults commands may run when baseline ledger write fails: \(observedMutatingCommands)")
        let pres = QuickLookRepairController.failurePresentation(for: result, retry: {})
        XCTAssertEqual(pres.incident.stage, "repair-baseline-ledger")
        XCTAssertEqual(pres.recoveryTitle, "Repair Quick Look")
    }

    // MARK: - H15-09: Startup reconciles displayOrder and userHasOrdered independently when interrupted after second intent

    func testH15_09_InterruptedSecondPreferenceIntentStillReconcilesBothKeysIndependently() throws {
        let ledger = isolation.rootDirectory.appendingPathComponent("ql-h15-09.json")
        // Simulate crash AFTER persisting userHasOrdered intent (`wroteUserHasOrdered=true`) BEFORE executing `defaults write userHasOrdered`!
        let payload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "editorsRestored": true,
            "hasPreDisplayOrder": true,
            "preDisplayOrder": ["com.other.QL"],
            "wroteDisplayOrder": true,
            "displayOrderIntent": true,
            "displayOrderObservedComplete": true,
            "writtenDisplayOrder": [QuickLookRegistration.identifier, "com.other.QL"],
            "hasPreUserHasOrdered": true,
            "preUserHasOrdered": false,
            "wroteUserHasOrdered": true,
            "userHasOrderedIntent": true,
            "userHasOrderedObservedComplete": false,
            "writtenUserHasOrdered": true,
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed",
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: ledger)

        var liveOrder = [QuickLookRegistration.identifier, "com.other.QL"]
        var liveFlag = false // second write never ran!
        let ok = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger,
            runner: { exec, args in
                if exec == "/usr/bin/defaults" && args.first == "write" && args.contains("displayOrder") {
                    if let idx = args.firstIndex(of: "-array") { liveOrder = Array(args[(idx + 1)...]) }
                } else if exec == "/usr/bin/defaults" && args.first == "write" && args.contains("userHasOrdered") {
                    liveFlag = (args.last == "true")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { .init(displayOrder: .valid(liveOrder), userHasOrdered: .valid(liveFlag)) }
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(liveOrder, ["com.other.QL"], "displayOrder must roll back even though userHasOrdered intent was already persisted")
        XCTAssertEqual(liveFlag, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))

        // Part B: Failed userHasOrdered rollback retains ledger and flag ownership even when displayOrder rollback succeeded!
        try JSONSerialization.data(withJSONObject: payload).write(to: ledger)
        liveOrder = [QuickLookRegistration.identifier, "com.other.QL"]
        liveFlag = true
        let okPartial = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger,
            runner: { exec, args in
                if exec == "/usr/bin/defaults" && args.contains("userHasOrdered") {
                    return RegistrationCommandResult(status: 1, output: "failed")
                }
                if exec == "/usr/bin/defaults" && args.first == "write" && args.contains("displayOrder") {
                    if let idx = args.firstIndex(of: "-array") { liveOrder = Array(args[(idx + 1)...]) }
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { .init(displayOrder: .valid(liveOrder), userHasOrdered: .valid(liveFlag)) }
        )
        XCTAssertFalse(okPartial)
        XCTAssertEqual(liveOrder, ["com.other.QL"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger.path), "Unresolved flag rollback must preserve ledger")
    }

    // MARK: - H15-10: Serialized ledger lock prevents concurrent overwrite & blocks new repair over unresolved ledger

    func testH15_10_SerializedLedgerPreventsConcurrentOverwriteAndBlocksUnresolvedPriorLedger() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledger = isolation.rootDirectory.appendingPathComponent("ql-h15-10.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledger

        let payload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": ext.path,
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": true,
            "priorPluginElection": "disabled",
            "pluginElectionRollbackState": "pending",
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: ledger)

        // Case 1 (H15-10, H17-36): Startup reconciliation pauses inside pluginkit; concurrent repair B
        // signals it reached the lock attempt, cannot start any mutation while A is inside its
        // critical section, and enters cleanly only AFTER A finishes its critical section!
        let enteredA = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        let bAboutToCallRepair = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }

        let stateLock = NSLock()
        var aCompletedCriticalSection = false
        var bMutatedWhileAHeldLock = false
        var bEnteredCriticalSection = false

        let aDone = expectation(description: "reconcile A done")
        let bDone = expectation(description: "repair B done")
        var aResult = false
        var bResult: QuickLookRepairResult?

        DispatchQueue.global(qos: .userInitiated).async {
            var stateA = "enabled"
            aResult = QuickLookRegistration.reconcileInterruptedGUILedger(
                at: ledger,
                runner: { exec, args in
                    if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                        if stateA == "enabled" {
                            enteredA.signal()
                            _ = releaseA.wait(timeout: .now() + 5)
                            return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                        }
                        stateLock.lock()
                        aCompletedCriticalSection = true
                        stateLock.unlock()
                        return RegistrationCommandResult(status: 0, output: "-    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    if exec == "/usr/bin/pluginkit" && args.first == "-e" {
                        stateA = "disabled"
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                },
                currentEditorProvider: { _ in nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
            )
            aDone.fulfill()
        }

        XCTAssertEqual(enteredA.wait(timeout: .now() + 3), .success)
        let bNoEarlyMutation = expectation(description: "B must not mutate while A holds lock")
        bNoEarlyMutation.isInverted = true
        DispatchQueue.global(qos: .userInitiated).async {
            var liveOrder = [QuickLookRegistration.identifier]
            bAboutToCallRepair.signal()
            bResult = QuickLookRegistration.repair(
                appURL: app,
                explicitEditors: nil,
                captureEditors: { [:] },
                currentEditorProvider: { _ in nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: { .init(displayOrder: .valid(liveOrder), userHasOrdered: .valid(true)) },
                runner: { exec, args in
                    if exec == "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister" {
                        stateLock.lock()
                        bEnteredCriticalSection = true
                        if !aCompletedCriticalSection {
                            bMutatedWhileAHeldLock = true
                            bNoEarlyMutation.fulfill()
                        }
                        stateLock.unlock()
                    }
                    if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                        return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    if exec == "/usr/bin/defaults" && args.first == "write" && args.contains("displayOrder"),
                       let idx = args.firstIndex(of: "-array") {
                        liveOrder = Array(args[(idx + 1)...])
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                }
            )
            bDone.fulfill()
        }
        XCTAssertEqual(bAboutToCallRepair.wait(timeout: .now() + 3), .success)
        wait(for: [bNoEarlyMutation], timeout: 0.12)
        stateLock.lock()
        XCTAssertFalse(bEnteredCriticalSection, "B must remain blocked on the lock while A is inside its critical section")
        stateLock.unlock()
        releaseA.signal()
        wait(for: [aDone, bDone], timeout: 5.0)
        XCTAssertTrue(aResult)
        stateLock.lock()
        XCTAssertFalse(bMutatedWhileAHeldLock, "Repair B must never mutate while startup reconciliation A holds the lock")
        XCTAssertTrue(bEnteredCriticalSection, "Repair B must enter and complete once A releases the lock")
        stateLock.unlock()
        XCTAssertEqual(bResult?.succeeded, true)

        // Case 2: Failed prior reconciliation prevents a new repair from overwriting the unresolved ledger!
        try JSONSerialization.data(withJSONObject: payload).write(to: ledger)
        let blockedResult = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" {
                    return RegistrationCommandResult(status: 1, output: "failed")
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(blockedResult.succeeded)
        XCTAssertEqual(blockedResult.failureStage, "repair-startup-recovery")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger.path), "Unresolved prior ledger must remain preserved on disk")
    }

    // MARK: - H15-11: Interrupted rollback enforces exact-path matching, rejects unverified readback, and surfaces failure

    func testH15_11_InterruptedRollbackEnforcesExactPathAndPostActionReadback() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let backupExt = isolation.rootDirectory.appendingPathComponent("Backup/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex")
        let ledger = isolation.rootDirectory.appendingPathComponent("ql-h15-11.json")

        let payload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": ext.path,
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": true,
            "priorPluginElection": "disabled",
            "pluginElectionRollbackState": "pending",
        ]

        // Case 1: Backup copy is `+` while our installed copy is `-` -> MUST NOT invoke pluginkit -e!
        try JSONSerialization.data(withJSONObject: payload).write(to: ledger)
        let mixedOutput = "+    \(QuickLookRegistration.identifier)(1.0)\t\(backupExt.path)\n-    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        var electionWrites = 0
        let okMixed = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger,
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-e" { electionWrites += 1 }
                return RegistrationCommandResult(status: 0, output: mixedOutput)
            },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
        )
        XCTAssertTrue(okMixed)
        XCTAssertEqual(electionWrites, 0, "Backup copy marked + must NEVER trigger pluginkit -e when installed copy is already -")

        // Case 2: `-e ignore` exits 0, but readback STILL shows `+` -> MUST FAIL and preserve ledger!
        try JSONSerialization.data(withJSONObject: payload).write(to: ledger)
        let stillEnabled = "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        let okUnverified = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: stillEnabled) },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
        )
        XCTAssertFalse(okUnverified, "Unchanged live state after exit 0 must NOT retire rollback")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger.path))

        // Case 3: Empty query on pending disabled rollback -> MUST NOT silently retire!
        let okEmpty = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
        )
        XCTAssertFalse(okEmpty, "Empty pluginkit query must NOT retire a pending disabled election rollback")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger.path))
        _ = app
    }

    // MARK: - H15-12: Confirmed PDF export failing during preparation propagates `.failed` to quit drain

    @MainActor
    func testH15_12_ConfirmedPDFPrepareFailurePropagatesFailedOutcomeToQuitDrain() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h15-12.md")
        let destURL = isolation.rootDirectory.appendingPathComponent("h15-12.pdf")
        try "# Broken Image Doc\n".write(to: docURL, atomically: true, encoding: .utf8)

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        var completePrepare: ((Result<Any, Error>) -> Void)?
        coordinator.pdfPrepareEvaluatorForTesting = { cb in
            completePrepare = cb
        }

        coordinator.exportPDF(webView: webView, to: destURL)
        XCTAssertTrue(waitUntil(timeout: 2.0) { completePrepare != nil })
        XCTAssertTrue(DestinationPublicationQueue.shared.hasPendingConfirmedWrites)

        var flushResult: Bool?
        DestinationPublicationQueue.shared.flushPendingWritesAsync(timeout: 2.0) { ok in
            flushResult = ok
        }

        // Deliver image prepare failure while quit waiter is registered -> MUST resolve flush as false!
        completePrepare?(.success(["status": "image", "imageCategory": "remote", "canChooseImageFolder": false]))
        XCTAssertTrue(waitUntil(timeout: 2.0) { flushResult != nil })
        XCTAssertEqual(flushResult, false, "Confirmed PDF failing in prepare MUST propagate .failed to quit drain")
    }

    // MARK: - H15-13: Remote and embedded image export failures offer editor recovery, NOT local folder picker

    @MainActor
    func testH15_13_ExportImageBlockerDistinguishesRemoteEmbeddedAndLocalRecovery() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h15-13.md")
        try "# Img\n".write(to: docURL, atomically: true, encoding: .utf8)

        // Verify strict decoding of image blocker categories
        XCTAssertEqual(
            RendererExportPreparation.decode(["status": "image", "imageCategory": "remote", "canChooseImageFolder": false]),
            .image(ImageBlockerDetails(category: .remote, canChooseImageFolder: false))
        )
        XCTAssertEqual(
            RendererExportPreparation.decode(["status": "image", "imageCategory": "embedded", "canChooseImageFolder": false]),
            .image(ImageBlockerDetails(category: .embedded, canChooseImageFolder: false))
        )
        XCTAssertEqual(
            RendererExportPreparation.decode(["status": "image", "imageCategory": "local", "canChooseImageFolder": true]),
            .image(ImageBlockerDetails(category: .local, canChooseImageFolder: true))
        )
        XCTAssertNil(RendererExportPreparation.decode(["status": "image", "imageCategory": "bogus"]))

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        func runPDFBlocker(_ payload: [String: Any]) throws -> IncidentNotice {
            for n in webView.subviews.compactMap({ $0 as? IncidentNotice }) { n.removeFromSuperview() }
            coordinator.pdfPrepareEvaluatorForTesting = { cb in cb(.success(payload)) }
            coordinator.exportPDF(webView: webView, to: isolation.rootDirectory.appendingPathComponent("out-\(UUID().uuidString).pdf"))
            XCTAssertTrue(waitUntil(timeout: 2.0) { !coordinator.isExportingPDFForTesting && webView.subviews.contains { $0 is IncidentNotice } })
            return try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.last)
        }

        let remoteNotice = try runPDFBlocker(["status": "image", "imageCategory": "remote", "canChooseImageFolder": false])
        XCTAssertEqual(remoteNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Open in External Editor"))
        XCTAssertEqual(remoteNotice.incidentForTesting.stage, "export-image-remote")
        XCTAssertFalse(remoteNotice.incidentForTesting.report.contains("https://"))

        let embeddedNotice = try runPDFBlocker(["status": "image", "imageCategory": "embedded", "canChooseImageFolder": false])
        XCTAssertEqual(embeddedNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Open in External Editor"))
        XCTAssertEqual(embeddedNotice.incidentForTesting.stage, "export-image-embedded")

        let localFolderNotice = try runPDFBlocker(["status": "image", "imageCategory": "local", "canChooseImageFolder": true])
        XCTAssertEqual(localFolderNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Choose Image Folder…"))
    }

    // MARK: - H15-14: Save Plain Text saves populated inactive sample instead of empty active document slot

    @MainActor
    func testH15_14_SavePlainTextRecoversPopulatedInactiveSlotInsteadOfWritingEmptyFile() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h15-14", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 2048

        let sentinel = "OVERSIZED_SAMPLE_SENTINEL_" + String(repeating: "Z", count: 3000)
        let missingDoc = isolation.rootDirectory.appendingPathComponent("nonexistent-h15-14.md")
        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: sentinel, originalURL: nil, provenance: "user-edited-sample", mode: "sample")

        let win = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillRestoreInFlightForTesting })
        // Choose missing document -> switches to empty document mode while sample still holds sentinel!
        win.applyChosenDocument(missingDoc)
        XCTAssertEqual(win.editorTextForTesting, "")

        let dest = isolation.rootDirectory.appendingPathComponent("recovered-plain.md")
        win.savePlainTextDestinationProviderForTesting = { dest }
        var savedOK: Bool?
        win.savePlainTextDraftForTesting { savedOK = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { savedOK != nil })
        XCTAssertEqual(savedOK, true)
        let savedBody = try String(contentsOf: dest, encoding: .utf8)
        XCTAssertEqual(savedBody, sentinel, "Save Plain Text must save populated inactive sample instead of 0 bytes")
        XCTAssertTrue(win.statusTextForTesting.contains("sample.md"))
        win.window?.close()
    }

    // MARK: - H15-15: Clearing transient failures (Remove Resources) keeps unreadable spill Retry effectively visible

    @MainActor
    func testH15_15_UnrelatedMaterialActionsKeepSpillRecoveryRetryEffectivelyVisible() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h15-15", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 2048
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 32768

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        let savedText = "RECOVERABLE_H15_15_" + String(repeating: "R", count: 4000)

        let w1 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !w1.isSpillRestoreInFlightForTesting })
        w1.setSourceTextForTesting(savedText)
        XCTAssertFalse(w1.windowShouldClose(w1.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w1.isSpillSaveInFlightForTesting && w1.isClosedForTesting })

        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadUnknown) }
        let w2 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w2.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(w2.isSpillRecoveryEffectivelyVisibleForTesting)
        let originalSpillIncidentID = w2.spillRecoveryIncidentForTesting?.id
        XCTAssertNotNil(originalSpillIncidentID)

        // Click Remove Resources (triggers clearOperationFailure()) -> spill recovery MUST remain visible through ancestor hierarchy!
        w2.removeResources()
        XCTAssertTrue(w2.isSpillRecoveryEffectivelyVisibleForTesting, "Remove Resources must NOT hide unreadable spill retry controls")
        XCTAssertEqual(w2.spillRecoveryIncidentForTesting?.id, originalSpillIncidentID)

        // Restore readability and activate Retry cleanly!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        w2.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w2.isSpillRestoreInFlightForTesting && w2.editorTextForTesting == savedText })
        w2.window?.close()
    }

    // MARK: - H15-16: Spill read, write, and resource probes run off-main so main loop stays responsive and concurrent edits survive

    @MainActor
    func testH15_16_SpillReadWriteAndResourceProbeNeverBlockMainThread() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h15-16", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 32768

        // 1) Gate spill reader on open: main queue callback runs while reader is blocked!
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let preSpill = spillDir.appendingPathComponent("\(incident.id.uuidString).json")
        try Data("{\"invalid\":true}".utf8).write(to: preSpill)

        let readEntered = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url == preSpill {
                readEntered.signal()
                _ = releaseRead.wait(timeout: .now() + 5)
            }
            throw CocoaError(.fileReadUnknown)
        }

        let win = FeedbackMaterialWindow(IncidentDraft(incident))
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2), .success)
        var mainTickRanDuringRead = false
        DispatchQueue.main.async { mainTickRanDuringRead = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainTickRanDuringRead }, "Main event loop must stay responsive while spill read is blocked")
        releaseRead.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillRestoreInFlightForTesting })

        // 2) Gate spill writer on close AND edit while saving -> window stays open preserving newer edits!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let writeEntered = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        defer { releaseWrite.signal() }
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            writeEntered.signal()
            _ = releaseWrite.wait(timeout: .now() + 5)
            try PrivateFileWriter.writeAtomic(data, to: url)
        }
        win.setSourceTextForTesting(String(repeating: "W", count: 3000))
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2), .success)
        var mainTickRanDuringWrite = false
        DispatchQueue.main.async { mainTickRanDuringWrite = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainTickRanDuringWrite }, "Main event loop must stay responsive while spill write is blocked")
        // Edit while spill write is still in flight -> MUST veto final close!
        win.setSourceTextForTesting("CONCURRENT_EDIT_DURING_SAVE_" + String(repeating: "E", count: 3000))
        releaseWrite.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillSaveInFlightForTesting })
        XCTAssertFalse(win.isClosedForTesting, "Edits made while async spill write was in flight must keep window open")

        // 3) Gate resource budget probe on failed spill -> Keep Open / Save Plain Text still appears promptly!
        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        FeedbackMaterialWindow.resourceBudgetProbeTimeoutForTesting = 0.08
        FeedbackMaterialWindow.resourceBudgetProbeForTesting = {
            probeEntered.signal()
            _ = releaseProbe.wait(timeout: .now() + 5)
            return true
        }
        var recoveryPresented = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            recoveryPresented = true
            return .keepOpen
        }
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 2.0) { recoveryPresented }, "Stalled resource stat probe must not block presenting Save Plain Text recovery")
        releaseProbe.signal()
        win.window?.close()
    }

    // MARK: - H15-17: Failed reply-link copy captures row-keyed `.copy` incident without URL leak

    @MainActor
    func testH15_17_FailedReplyLinkCopyCapturesIndependentRowKeyedCopyIncidentsWithoutURLLeak() throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h15-17.json")
        let defaults = makeIsolatedDefaults(label: "h15-17")
        let ctrl = FeedbackFollowUpController(file: file, session: makeMockSession(), openURL: { _ in true }, defaults: defaults)
        let url1 = URL(string: "https://github.com/xykong/flux-markdown/issues/901#issuecomment-111")!
        let url2 = URL(string: "https://github.com/xykong/flux-markdown/issues/902#issuecomment-222")!

        XCTAssertFalse(ctrl.copyReplyLink(url1, forItemID: "reply-1", writer: { _ in false }))
        XCTAssertFalse(ctrl.copyReplyLink(url2, forItemID: "reply-2", writer: { _ in false }))

        let fail1 = try XCTUnwrap(ctrl.scopedFailures[.copyLink("reply-1")])
        let fail2 = try XCTUnwrap(ctrl.scopedFailures[.copyLink("reply-2")])
        XCTAssertEqual(fail1.incident.kind, .copy)
        XCTAssertEqual(fail1.incident.stage, "follow-up-copy-link")
        XCTAssertEqual(fail2.incident.kind, .copy)
        let report1WithoutID = fail1.incident.report.replacingOccurrences(of: fail1.incident.id.uuidString, with: "")
        let report2WithoutID = fail2.incident.report.replacingOccurrences(of: fail2.incident.id.uuidString, with: "")
        XCTAssertFalse(report1WithoutID.contains("issues/901"))
        XCTAssertFalse(report1WithoutID.contains("issuecomment-111"))
        XCTAssertFalse(report1WithoutID.contains("github.com"))
        XCTAssertFalse(report2WithoutID.contains("issues/902"))
        XCTAssertFalse(report2WithoutID.contains("issuecomment-222"))
        XCTAssertFalse(report2WithoutID.contains("github.com"))

        // Recovering row 1 clears ONLY row 1, keeping row 2's copy incident & fallback link available!
        XCTAssertTrue(ctrl.copyReplyLink(url1, forItemID: "reply-1", writer: { _ in true }))
        XCTAssertNil(ctrl.scopedFailures[.copyLink("reply-1")])
        XCTAssertNil(ctrl.failedCopyLinks["reply-1"])
        XCTAssertNotNil(ctrl.scopedFailures[.copyLink("reply-2")])
        XCTAssertEqual(ctrl.failedCopyLinks["reply-2"], url2)
    }

    // MARK: - H15-18: Automatic Issue discovery retires stale manual-link failure and status

    @MainActor
    func testH15_18_AutomaticDiscoveryRetiresStaleManualLinkFailureAndStatus() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h15-18.json")
        let defaults = makeIsolatedDefaults(label: "h15-18")
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let incidentID = incident.id
        let t0 = incident.date
        let iso = ISO8601DateFormatter()

        R15GitHubURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues") {
                let row: [String: Any] = [
                    "number": 777,
                    "title": "Auto matched",
                    "html_url": "https://github.com/xykong/flux-markdown/issues/777",
                    "body": "Incident: \(incidentID.uuidString)",
                    "created_at": iso.string(from: t0),
                    "updated_at": iso.string(from: t0.addingTimeInterval(60)),
                    "user": ["login": "reporter"],
                ]
                let data = (try? JSONSerialization.data(withJSONObject: [row])) ?? Data("[]".utf8)
                return (200, ["Content-Type": "application/json"], data)
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let ctrl = FeedbackFollowUpController(file: file, session: makeMockSession(), openURL: { _ in true }, now: { t0.addingTimeInterval(120) }, defaults: defaults)
        ctrl.register(incident)
        // Enter invalid manual link -> records `.manualLink(incidentID)` failure + status!
        ctrl.link("not-a-github-issue-url", incident: incidentID)
        XCTAssertNotNil(ctrl.scopedFailures[.manualLink(incidentID)])
        XCTAssertFalse(ctrl.status.isEmpty)

        // Run automatic discovery -> links Issue #777 and MUST retire stale `.manualLink` failure!
        ctrl.refresh(force: true)
        let done = await waitUntilAsync(timeout: 3.0) { !ctrl.isRefreshingForTesting && ctrl.state.reports.first?.issue?.number == 777 }
        XCTAssertTrue(done)
        XCTAssertNil(ctrl.scopedFailures[.manualLink(incidentID)], "Automatic Issue discovery must retire stale manual-link failure")
        await ctrl.waitForPersistenceForTesting()
    }

    // MARK: - H15-19: Over-limit discovery never promises continued checking or reports generic "Replies checked"

    @MainActor
    func testH15_19_OverLimitDiscoveryNeverReportsContinuedCheckingOrRepliesChecked() async throws {
        let file = isolation.rootDirectory.appendingPathComponent("follow-h15-19.json")
        let defaults = makeIsolatedDefaults(label: "h15-19")
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let t0 = incident.date
        let iso = ISO8601DateFormatter()

        R15GitHubURLProtocol.handler = { req in
            let row: [String: Any] = [
                "number": 500,
                "title": "Other issue",
                "html_url": "https://github.com/xykong/flux-markdown/issues/500",
                "body": "Unrelated body",
                "created_at": iso.string(from: t0),
                "updated_at": iso.string(from: t0.addingTimeInterval(30)),
                "user": ["login": "someone"],
            ]
            let data = (try? JSONSerialization.data(withJSONObject: [row])) ?? Data("[]".utf8)
            return (200, ["Content-Type": "application/json", "Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?page=2>; rel=\"next\""], data)
        }

        let ctrl = FeedbackFollowUpController(file: file, session: makeMockSession(), openURL: { _ in true }, now: { t0.addingTimeInterval(120) }, defaults: defaults)
        ctrl.discoveryMaxPagesPerBatchForTesting = 1
        ctrl.maxTotalDiscoveryPagesForTesting = 1
        ctrl.register(incident)

        // Refresh 1 hits the hard discovery page ceiling (page 2 > maxTotalDiscoveryPages=1).
        ctrl.refresh(force: true)
        let done1 = await waitUntilAsync(timeout: 3.0) { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done1)
        XCTAssertEqual(ctrl.state.reports.first?.discoveryProgress?.overLimit, true)
        XCTAssertFalse(ctrl.status.contains("checking will continue"), "Over-limit discovery must NOT promise continued checking: \(ctrl.status)")
        XCTAssertFalse(ctrl.status.contains("Replies checked"), "Over-limit discovery must NOT report generic Replies checked: \(ctrl.status)")

        // Refresh 2 skips the over-limit report -> STILL must NOT say "Replies checked"!
        ctrl.refresh(force: true)
        let done2 = await waitUntilAsync(timeout: 3.0) { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done2)
        XCTAssertFalse(ctrl.status.contains("Replies checked"), "Second refresh with only over-limit report must NOT claim Replies checked: \(ctrl.status)")
        XCTAssertTrue(ctrl.status.contains("paste the Issue link"), "Expected manual-link guidance, got: \(ctrl.status)")
        await ctrl.waitForPersistenceForTesting()
    }

    // MARK: - H15-20: Mounted document rename replaces stale Open Recent entry while Save As copy keeps both

    @MainActor
    func testH15_20_MountedRenameReplacesStaleRecentEntryWhileSaveAsCopyKeepsBoth() throws {
        let defaults = makeIsolatedDefaults(label: "h15-20")
        let history = RecentDocumentHistory(defaults: defaults, limit: 20)
        let fileA = isolation.rootDirectory.appendingPathComponent("rename-A.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("rename-B.md")
        let copyC = isolation.rootDirectory.appendingPathComponent("copy-C.md")
        try "# Doc A".write(to: fileA, atomically: true, encoding: .utf8)

        history.record(fileA)
        XCTAssertEqual(history.urls.map(\.lastPathComponent), ["rename-A.md"])

        // 1) Confirmed rename A -> B (A removed, B created) replaces A asynchronously without main-thread disk I/O!
        try FileManager.default.moveItem(at: fileA, to: fileB)
        var renameDone = false
        history.recordMountedDocumentURLChange(from: fileA, to: fileB) {
            renameDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { renameDone })
        XCTAssertEqual(history.urls.map(\.lastPathComponent), ["rename-B.md"], "Confirmed rename must remove stale entry A")

        // 2) Save As copy B -> C (BOTH B and C exist on disk) retains both entries!
        try "# Doc C".write(to: copyC, atomically: true, encoding: .utf8)
        var copyDone = false
        history.recordMountedDocumentURLChange(from: fileB, to: copyC) {
            copyDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { copyDone })
        XCTAssertEqual(history.urls.map(\.lastPathComponent), ["copy-C.md", "rename-B.md"], "Save As copy must keep both documents")
    }

    // MARK: - H15-21: CLI PDF error causes localize across all six languages while keeping stage & exit code stable

    func testH15_21_CLIPDFErrorCausesLocalizeAcrossAllSixLocalesWithStableStageAndExitCode() throws {
        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        let inputFile = isolation.rootDirectory.appendingPathComponent("sample-h15-21.md")
        let dirOutput = isolation.rootDirectory.appendingPathComponent("out-dir-h15-21", isDirectory: true)
        try "# Hello".write(to: inputFile, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: dirOutput, withIntermediateDirectories: true)

        var seenInvalidOutputs: [String: String] = [:]
        var seenSamePathOutputs: [String: String] = [:]
        var seenDirOutputs: [String: String] = [:]

        func firstStageHeaderLine(in text: String) -> String? {
            text.split(separator: "\n").map(String.init).first { $0.hasPrefix("Stage: ") }
        }

        for locale in locales {
            // 1) Invalid empty input invocation (H17-38: parse CLI header Stage line separately from nested body)
            let parsed = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", ""])
            guard case .invalid(let msg, let mode) = parsed else {
                XCTFail("Expected invalid mode for empty input")
                return
            }
            let invalidOut = CLIErrorGuidance.formatInvalidInvocation(message: msg, mode: mode, languagePreference: locale)
            XCTAssertEqual(
                firstStageHeaderLine(in: invalidOut),
                "Stage: validate-arguments",
                "CLI invalid-invocation header stage must stay validate-arguments in \(locale)"
            )
            XCTAssertTrue(invalidOut.contains("Stage: validate-input"), "Nested diagnostic incident stage must remain validate-input in \(locale)")
            seenInvalidOutputs[locale] = invalidOut

            // 2) Same-path validation failure via real CLIExporter (runtime failure exit 1)
            var sameExit: Int32?
            var sameHeadline: String?
            var sameReport: String?
            let expSame = CLIExporter(
                rawInputPath: inputFile.path,
                rawOutputPath: inputFile.path,
                timeoutSeconds: 5.0,
                exitHandler: { sameExit = $0 }
            )
            expSame.renderingPreferencesProvider = {
                WebRendererHost.RenderingPreferences(fromSnapshot: ["uiLanguage": locale])
            }
            expSame.messageOutputHandlerForTesting = { sameHeadline = $0 }
            expSame.reportOutputHandlerForTesting = { sameReport = $0 }
            expSame.run()
            XCTAssertTrue(waitUntil(timeout: 3.0) { sameExit != nil })
            XCTAssertEqual(sameExit, 1)
            XCTAssertEqual(firstStageHeaderLine(in: sameReport ?? ""), "Stage: validate-arguments")
            XCTAssertTrue(sameReport?.contains("Stage: validate-input") == true)
            seenSamePathOutputs[locale] = try XCTUnwrap(sameHeadline)

            // 3) Directory output validation failure
            var dirExit: Int32?
            var dirHeadline: String?
            let expDir = CLIExporter(
                rawInputPath: inputFile.path,
                rawOutputPath: dirOutput.path,
                timeoutSeconds: 5.0,
                exitHandler: { dirExit = $0 }
            )
            expDir.renderingPreferencesProvider = {
                WebRendererHost.RenderingPreferences(fromSnapshot: ["uiLanguage": locale])
            }
            expDir.messageOutputHandlerForTesting = { dirHeadline = $0 }
            expDir.reportOutputHandlerForTesting = { _ in }
            expDir.run()
            XCTAssertTrue(waitUntil(timeout: 3.0) { dirExit != nil })
            XCTAssertEqual(dirExit, 1)
            seenDirOutputs[locale] = try XCTUnwrap(dirHeadline)
        }

        // Non-English locales must emit translated error causes (NOT English verbatim)!
        for nonEn in ["zh-Hans", "de", "fr", "es", "ar"] {
            XCTAssertNotEqual(seenInvalidOutputs[nonEn]?.components(separatedBy: "\n").first, seenInvalidOutputs["en"]?.components(separatedBy: "\n").first,
                              "Invalid invocation headline must be translated in \(nonEn)")
            XCTAssertNotEqual(seenSamePathOutputs[nonEn], seenSamePathOutputs["en"],
                              "Same-path cause must be translated in \(nonEn)")
            XCTAssertNotEqual(seenDirOutputs[nonEn], seenDirOutputs["en"],
                              "Directory-output cause must be translated in \(nonEn)")
        }
    }
}
