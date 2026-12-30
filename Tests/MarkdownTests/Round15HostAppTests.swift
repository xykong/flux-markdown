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
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.isRestoredAttachmentStillValid = nil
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


    // MARK: - H15-05: Reopening two readable spill files retains both until conflict is resolved


    // MARK: - H15-06: Another incident's quota cleanup never deletes an open window's unreadable primary spill


    // MARK: - H15-07: Keep Both preserves ALL slots (sample, document, previous document, and new fallback) across close & reopen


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


    // MARK: - H15-15: Clearing transient failures (Remove Resources) keeps unreadable spill Retry effectively visible


    // MARK: - H15-16: Spill read, write, and resource probes run off-main so main loop stays responsive and concurrent edits survive


    // MARK: - H15-17: Failed reply-link copy captures row-keyed `.copy` incident without URL leak


    // MARK: - H15-18: Automatic Issue discovery retires stale manual-link failure and status


    // MARK: - H15-19: Over-limit discovery never promises continued checking or reports generic "Replies checked"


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
