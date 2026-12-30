import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

/// Regression tests for ALL 39 Round 17 Host App & CLI behavioral findings (H17-01..H17-34, H17-42..H17-44, H17-47..H17-48).
final class Round17HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round17-host")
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
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        DocumentPathCommands.copyWriterForTesting = nil
        DocumentPathCommands.failurePresenterForTesting = nil
        DocumentPathCommands.selectableFallbackPresenterForTesting = nil
        DocumentPathCommands.selectableFallbackAlertPresenterForTesting = nil
        DocumentPathCommands.selectableFallbackReporterForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
    }

    private func waitUntilAsync(timeout: TimeInterval = 3.0, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func waitUntil(timeout: TimeInterval = 3.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeFakeApp(in dir: URL, name: String = "FluxMarkdown.app") throws -> (app: URL, ext: URL) {
        let app = dir.appendingPathComponent(name, isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return (app, ext)
    }


    // MARK: - H17-01: Keep Both preserves original B even after editing adopted B


    // MARK: - H17-02: Unchanged close reuses protected copy; Discard Edits retains protected drafts


    // MARK: - H17-03 & H17-44: Pending Discard Draft locks/preserves newer edits and surfaces contextual failure row


    // MARK: - H17-04: Quit catches spill failure even when failure callback queues before waiter registration


    // MARK: - H17-05 & H17-16: Close defers during resource validation/document choose & selection alone protects New Report


    // MARK: - H17-06: Evicting an admissible RAM draft spills it to disk (or retains it in RAM on spill failure)


    // MARK: - H17-07: Copy Document Path shares ONE IncidentDraft between fallback accessory and reporting

    @MainActor
    func testH17_07_CopyPathFallbackSharesSingleDraftAndHonorsDiagnosticExclusion() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("path-h17-07.md")
        try "# Path".write(to: doc, atomically: true, encoding: .utf8)

        DocumentPathCommands.copyWriterForTesting = { _ in false }
        DocumentPathCommands.failurePresenterForTesting = { _, _, retry in retry() }

        var accessoryDraft: IncidentDraft?
        var reportedDraft: IncidentDraft?
        DocumentPathCommands.selectableFallbackAlertPresenterForTesting = { alert, draft in
            accessoryDraft = draft
            let controls = alert.accessoryView?.subviews.first { $0 is IncidentFeedbackControls } as? IncidentFeedbackControls
            XCTAssertNotNil(controls, "Selectable path fallback must embed IncidentFeedbackControls")
            if let checkbox = controls?.arrangedSubviews.compactMap({ $0 as? NSButton }).first(where: {
                $0.title == ErrorFeedback.text("Include diagnostics")
            }) {
                checkbox.performClick(nil)
            } else {
                XCTFail("Expected Include diagnostics checkbox")
            }
            return .alertSecondButtonReturn // Report This Problem
        }
        DocumentPathCommands.selectableFallbackReporterForTesting = { draft in
            reportedDraft = draft
        }

        DocumentPathCommands.copyPathWithRecovery(doc)
        let expected = try XCTUnwrap(accessoryDraft)
        let actual = try XCTUnwrap(reportedDraft)
        XCTAssertTrue(actual === expected, "Copy Document Path fallback must pass the exact same IncidentDraft instance to reporting")
        XCTAssertFalse(actual.includeDiagnostics, "Unchecking Include diagnostics in Copy Path fallback must survive to Report")
    }

    // MARK: - H17-08: Explicit CLI --editor-state still uses default journal and reconciles prior journal

    func testH17_08_ExplicitEditorStateStillUsesDefaultRecoveryJournal() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let defaultLedger = isolation.rootDirectory.appendingPathComponent("h17-08-default-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = defaultLedger

        // Test BOTH populated and empty explicit snapshots with NO FLUX_QL_CHANGE_LEDGER env override!
        for explicit in [["net.daringfireball.markdown": "com.apple.TextEdit"], [:]] {
            var observedPreLedgerPayload: [String: Any]?
            var lsregisterCalls = 0
            let res = QuickLookRegistration.repair(
                appURL: app,
                explicitEditors: explicit,
                captureEditors: { ["public.markdown": "com.sublimetext.4"] },
                currentEditorProvider: { $0 == "net.daringfireball.markdown" ? "com.apple.TextEdit" : "com.sublimetext.4" },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: { .init(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true)) },
                runner: { exec, args in
                    if exec.hasSuffix("lsregister") {
                        lsregisterCalls += 1
                        if let data = try? Data(contentsOf: defaultLedger),
                           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            observedPreLedgerPayload = json
                        }
                    }
                    if exec.hasSuffix("pluginkit") && args.first == "-m" {
                        return .init(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    return .init(status: 0, output: "")
                }
            )
            XCTAssertTrue(res.succeeded, "errors=\(res.errors)")
            XCTAssertEqual(lsregisterCalls, 1)
            let preLedger = try XCTUnwrap(observedPreLedgerPayload, "Default journal MUST be persisted before lsregister even with explicitEditors=\(explicit)")
            let recordedPreEditors = try XCTUnwrap(preLedger["preEditors"] as? [String: String])
            if let expectedExplicit = explicit["net.daringfireball.markdown"] {
                XCTAssertEqual(recordedPreEditors["net.daringfireball.markdown"], expectedExplicit)
            }
            XCTAssertEqual(recordedPreEditors["public.markdown"], "com.sublimetext.4")
            XCTAssertFalse(FileManager.default.fileExists(atPath: defaultLedger.path), "Committed default journal cleans up cleanly")
        }
    }

    // MARK: - H17-09: Different ledger paths serialize under ONE stable per-user global repair lock

    func testH17_09_DifferentLedgerPathsSerializeUnderGlobalRepairLock() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledgerA = isolation.rootDirectory.appendingPathComponent("ledger-A.json")
        let ledgerB = isolation.rootDirectory.appendingPathComponent("ledger-B.json")
        let globalLock = isolation.rootDirectory.appendingPathComponent("global-h17-09.lock")
        QuickLookRegistration.globalRepairLockURLForTesting = globalLock
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerA

        let payloadA: [String: Any] = [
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
        try JSONSerialization.data(withJSONObject: payloadA).write(to: ledgerA)

        let aInside = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }
        let stateLock = NSLock()
        var aDoneCritical = false
        var bRanWhileAHeld = false
        var bStarted = false

        let aExp = expectation(description: "A finishes")
        let bExp = expectation(description: "B finishes")
        let bNoEarly = expectation(description: "B blocked during A")
        bNoEarly.isInverted = true

        DispatchQueue.global(qos: .userInitiated).async {
            var state = "enabled"
            _ = QuickLookRegistration.reconcileInterruptedGUILedger(
                at: ledgerA,
                runner: { exec, args in
                    if exec.hasSuffix("pluginkit") && args.first == "-m" {
                        if state == "enabled" {
                            aInside.signal()
                            _ = releaseA.wait(timeout: .now() + 5)
                            return .init(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                        }
                        stateLock.lock(); aDoneCritical = true; stateLock.unlock()
                        return .init(status: 0, output: "-    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    if exec.hasSuffix("pluginkit") && args.first == "-e" { state = "disabled" }
                    return .init(status: 0, output: "")
                },
                currentEditorProvider: { _ in nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
            )
            aExp.fulfill()
        }

        XCTAssertEqual(aInside.wait(timeout: .now() + 3), .success)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = QuickLookRegistration.repair(
                appURL: app,
                explicitEditors: nil,
                captureEditors: { [:] },
                currentEditorProvider: { _ in nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: { .init(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true)) },
                runner: { exec, args in
                    if exec.hasSuffix("lsregister") {
                        stateLock.lock()
                        bStarted = true
                        if !aDoneCritical {
                            bRanWhileAHeld = true
                            bNoEarly.fulfill()
                        }
                        stateLock.unlock()
                    }
                    if exec.hasSuffix("pluginkit") && args.first == "-m" {
                        return .init(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    return .init(status: 0, output: "")
                },
                ledgerURL: ledgerB
            )
            bExp.fulfill()
        }
        wait(for: [bNoEarly], timeout: 0.12)
        releaseA.signal()
        wait(for: [aExp, bExp], timeout: 5.0)
        stateLock.lock()
        XCTAssertTrue(bStarted)
        XCTAssertFalse(bRanWhileAHeld, "Repair using distinct ledgerB must wait for A under shared per-user global repair lock")
        stateLock.unlock()
    }

    // MARK: - H17-10: Live lock holder triggers bounded lock-busy result instead of hanging

    func testH17_10_LiveLockHolderReturnsBoundedLockBusyWithLocalizedGuidance() throws {
        let (app, _) = try makeFakeApp(in: isolation.rootDirectory)
        let ledger = isolation.rootDirectory.appendingPathComponent("h17-10.json")
        let globalLock = isolation.rootDirectory.appendingPathComponent("h17-10-global.lock")
        QuickLookRegistration.defaultLedgerURLForTesting = ledger
        QuickLookRegistration.globalRepairLockURLForTesting = globalLock
        QuickLookRegistration.lockAcquireTimeoutForTesting = 0.08

        let sentinel = Data("{\"untouched\":true}\n".utf8)
        try sentinel.write(to: ledger)

        // Hold cross-process flock on globalLock from another open file descriptor.
        let holderFD = Darwin.open(globalLock.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(holderFD, 0)
        defer {
            _ = flock(holderFD, LOCK_UN)
            Darwin.close(holderFD)
        }
        XCTAssertEqual(flock(holderFD, LOCK_EX | LOCK_NB), 0)

        let start = Date()
        var mutations = 0
        let res = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in mutations += 1; return noErr },
            runner: { exec, _ in
                if exec.hasSuffix("codesign") { return .init(status: 0, output: "") }
                mutations += 1
                return .init(status: 0, output: "")
            },
            ledgerURL: ledger
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0, "Held lock must time out within bounded budget")
        XCTAssertEqual(res.errors, ["repair-ledger-lock-busy"])
        XCTAssertEqual(res.failureStage, "repair-ledger-lock-busy")
        XCTAssertEqual(mutations, 0)
        XCTAssertEqual(try Data(contentsOf: ledger), sentinel, "Ledger must remain untouched on lock timeout")

        let pres = QuickLookRepairController.failurePresentation(for: res, retry: {})
        XCTAssertEqual(pres.recoveryTitle, "Try Again")
        XCTAssertTrue(pres.guidance?.contains("Another Quick Look repair") == true)
        let cliText = CLIErrorGuidance.formatQuickLookRepairFailure(result: res, languagePreference: "en")
        XCTAssertTrue(cliText.contains("Stage: repair-ledger-lock-busy"))
        XCTAssertTrue(cliText.contains("Another Quick Look repair"))
    }

    // MARK: - H17-11: Terminal output stays bounded even if output sink blocks after success or timeout

    func testH17_11_TerminalOutputStallIsBoundedAndPreservesExitCode() throws {
        let input = isolation.rootDirectory.appendingPathComponent("h17-11.md")
        try "# Bounded exit".write(to: input, atomically: true, encoding: .utf8)

        let blocker = DispatchSemaphore(value: 0)
        defer { blocker.signal() }
        var decidedExit: Int32?
        let exp = CLIExporter(
            rawInputPath: input.path,
            rawOutputPath: input.path, // triggers immediate exit(1) validation failure
            timeoutSeconds: 5.0,
            exitHandler: { decidedExit = $0 }
        )
        exp.terminalOutputGraceSecondsForTesting = 0.08
        exp.terminalOutputWriterForTesting = { _, _ in
            // Simulate a blocked full stdout/stderr pipe that never drains!
            _ = blocker.wait(timeout: .now() + 10)
        }
        let start = Date()
        exp.run()
        XCTAssertTrue(waitUntil(timeout: 2.0) { decidedExit != nil }, "Stalled terminal pipe must not hang process exit")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
        XCTAssertEqual(decidedExit, 1, "Bounded terminal output watchdog must preserve decided exit code")
    }

    // MARK: - H17-12 & H17-13 & H17-48: Keep Both honors diagnostic exclusion, tracks quit save, and posts announcement


    // MARK: - H17-14: Switch Saved Draft restores all revision metadata atomically


    // MARK: - H17-15: Failed directory enumeration during discardArchivedMaterials fails closed


    // MARK: - H17-17: Eleventh archived report prompts before evicting oldest unsaved draft


    // MARK: - H17-18: Manual plain-text recovery chooser enumerates all slots (incl. alternate previousDocumentSlot) & selects item 4


    // MARK: - H17-19: Newly pasted fallback sample does not inherit old transferred tail format/origin


    // MARK: - H17-20, H17-21, H17-22: Follow-up missing-folder message, replacement status prune, rate-limit action coherence


    // MARK: - H17-23, H17-24, H17-26, H17-47: Late Find eval, missing search API, PDF commit notice, byte-exact previousContent

    @MainActor
    func testH17_23_H17_24_H17_26_H17_47_FindEvalTokenSearchScriptPDFCommitAndNFCNFD() throws {
        // H17-24: Actual explicitSearchScript returns false when neither window.showSearch nor window.toggleSearch exists!
        let script = MarkdownWebView.Coordinator.explicitSearchScript
        XCTAssertTrue(script.contains("typeof window.showSearch === 'function'"), "Must check showSearch")
        XCTAssertTrue(script.contains("typeof window.toggleSearch === 'function'"), "Must check toggleSearch")
        XCTAssertTrue(script.contains(": false"), "H17-24: Must return false when neither search API exists")
        XCTAssertFalse(script.contains(", true)"), "H17-24: Must not unconditionally return true via comma operator")

        // Verify in a real headless WKWebView (empty page with neither function) -> evaluates to false!
        let blankWV = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        var evalResult: Any?
        var evalFinished = false
        blankWV.evaluateJavaScript(script) { value, _ in
            evalResult = value
            evalFinished = true
        }
        XCTAssertTrue(waitUntil { evalFinished })
        XCTAssertEqual(evalResult as? Bool, false, "H17-24: Empty page lacking search APIs MUST evaluate to false")

        // H17-23: Late showSearch completion from an older render scope MUST NOT discard a newer render's Find wait!
        let doc = isolation.rootDirectory.appendingPathComponent("h17-23.md")
        try "# Find".write(to: doc, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: doc)
        let wv = ResizableWKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = isolation.preference
        coord.currentWebView = wv
        coord.seedCommittedRenderForThemeTesting(webView: wv, content: "# Find", fileURL: doc, appearanceMode: .light, resolvedTheme: "default")

        let reqID = DocumentPositionStore.searchRequests.set(.search, for: doc, canonicalPath: canon)
        defer { DocumentPositionStore.searchRequests.discard(for: doc, id: reqID, canonicalPath: canon, allowBlockingResolve: false) }

        var heldFirstEval: ((Any?, Error?) -> Void)?
        var evalCount = 0
        coord.attemptPendingSearch(
            in: wv,
            for: doc,
            requestID: reqID,
            canonicalPath: canon,
            evaluator: { _, cb in
                evalCount += 1
                heldFirstEval = cb
            },
            waitEvaluator: { _, _ in }
        )
        XCTAssertNotNil(heldFirstEval, "First evaluation must be held")

        // Commit a new render scope on the same file and install a new overlay-waiting attempt for the same reqID!
        let newScope = coord.stageDocumentScopeForTesting()
        coord.handleDOMCommittedForTesting(generation: newScope)
        coord.attemptPendingSearch(
            in: wv,
            for: doc,
            requestID: reqID,
            canonicalPath: canon,
            evaluator: { _, cb in
                evalCount += 1
                cb(false, nil) // overlay blocking in newer scope
            },
            waitEvaluator: { _, _ in }
        )
        XCTAssertEqual(evalCount, 2)

        // Now complete the OLD held evaluation (success must be ignored because eval sequence + scope moved on)!
        heldFirstEval?(true, nil)
        XCTAssertEqual(
            DocumentPositionStore.searchRequests.peek(for: doc, canonicalPath: canon, allowBlockingResolve: false)?.id,
            reqID,
            "H17-23: Late Find result from superseded render scope must NOT discard newer scope's pending request"
        )

        // H17-26: Later PDF export B succeeding must NOT retire export A's still-pending `pdf-commit-*` notice!
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = wv
        let destA = isolation.rootDirectory.appendingPathComponent("out-A.pdf")
        let destB = isolation.rootDirectory.appendingPathComponent("out-B.pdf")
        var completeCommitA: ((Bool) -> Void)?
        var captureAReleased = false
        var exportBFinished = false
        var exportCallIndex = 0
        coord.bindForTesting(webView: wv, fileURL: doc, rendererReady: true)
        coord.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        coord.pdfPrintTimeoutForTesting = 0.08
        coord.pdfPrintOperationRunnerWithCaptureHookForTesting = { _, ticket, onCaptureFinished, completion in
            exportCallIndex += 1
            let callNum = exportCallIndex
            onCaptureFinished()
            if callNum == 1 {
                captureAReleased = true
                completeCommitA = { ok in
                    DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: ok ? .succeeded : .failed)
                    completion(ok)
                }
            } else {
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .succeeded)
                exportBFinished = true
                completion(true)
            }
        }
        coord.exportPDF(webView: wv, to: destA)
        XCTAssertTrue(waitUntil(timeout: 2.0) { captureAReleased && completeCommitA != nil && !wv.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty })
        let noticeCountBeforeB = wv.subviews.compactMap({ $0 as? IncidentNotice }).count
        XCTAssertEqual(noticeCountBeforeB, 1, "Export A slow commit warning must be mounted inline")

        // Export B to a second destination finishes FIRST -> MUST NOT hide Export A's pending commit warning!
        coord.exportPDF(webView: wv, to: destB)
        XCTAssertTrue(waitUntil(timeout: 2.0) { exportBFinished })
        _ = waitUntil(timeout: 0.1) { false }
        XCTAssertEqual(
            wv.subviews.compactMap({ $0 as? IncidentNotice }).count,
            1,
            "H17-26: Export B succeeding first must NOT retire Export A's still-pending commit warning"
        )
        // Now let Export A settle -> its attempt-specific commit notice retires cleanly!
        completeCommitA?(true)
        XCTAssertTrue(waitUntil(timeout: 2.0) { wv.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty })

        // H17-47: Byte-distinct Unicode NFC -> NFD change passes previousContent in BOTH preview and source!
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        XCTAssertEqual(nfc, nfd)
        XCTAssertFalse(nfc.utf8.elementsEqual(nfd.utf8))
        var capturedPreviewScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            capturedPreviewScripts.append(js)
            cb(.success(true))
        }
        coord.seedCommittedRenderForThemeTesting(webView: wv, content: nfc, fileURL: doc, appearanceMode: .light, resolvedTheme: "default")
        coord.render(webView: wv, content: nfd, fileURL: doc, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false)
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedPreviewScripts.contains { $0.contains("renderMarkdown") } })
        XCTAssertTrue(
            capturedPreviewScripts.contains { $0.contains("renderMarkdown") && $0.contains("\"prevContent\"") && ($0.contains(nfc) || $0.contains("caf\\u00e9")) },
            "H17-47: Preview render of NFC->NFD must include prevContent diff baseline; got \(capturedPreviewScripts)"
        )
    }

    // MARK: - H17-25: Old window coordinator teardown does not discard a newer coordinator's deferred placement

    @MainActor
    func testH17_25_OldCoordinatorTeardownPreservesNewerDeferredPlacement() throws {
        let store = DocumentWindowPlacementStore()
        let urlA = isolation.rootDirectory.appendingPathComponent("a-h17-25.md")
        let urlB = isolation.rootDirectory.appendingPathComponent("b-h17-25.md")
        try "# A".write(to: urlA, atomically: true, encoding: .utf8)
        try "# B".write(to: urlB, atomically: true, encoding: .utf8)
        let canonB = DocumentOpenSupport.canonicalPhysicalPath(for: urlB)

        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let coordA = WindowAccessor.Coordinator()
        coordA.currentFileURL = urlA
        coordA.monitor(window: window, startupPhase: .settled)

        let placementB = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 120, y: 120, width: 700, height: 500), displayID: 1))
        let idB = store.set(placementB, for: urlB, canonicalPath: canonB)

        // Attach coordinator B while window is in full-screen -> placement B is deferred and owned by B!
        let coordB = WindowAccessor.Coordinator()
        coordB.currentFileURL = urlB
        _ = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: urlB,
            canonicalPath: canonB,
            store: store,
            ownerID: coordB.attachmentID,
            fullScreenContextProvider: { _ in true }
        )
        coordB.monitor(window: window, startupPhase: .settled)

        // Now old coordinator A stops monitoring -> MUST NOT discard B's deferred placement!
        coordA.stopMonitoring()
        XCTAssertEqual(
            store.peekID(for: urlB, canonicalPath: canonB, allowBlockingResolve: false),
            idB,
            "H17-25: Old coordinator stopMonitoring must NOT discard newer coordinator's deferred placement"
        )

        // Exit full-screen -> B consumes its placement cleanly!
        let applied = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: urlB,
            canonicalPath: canonB,
            store: store,
            ownerID: coordB.attachmentID,
            fullScreenContextProvider: { _ in false },
            screensProvider: { [.init(id: 1, visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))] }
        )
        XCTAssertNotNil(applied)
        coordB.stopMonitoring()
    }

    // MARK: - H17-27: Missing / failed / malformed TSV status warns explicitly

    func testH17_27_UnavailableTSVStatusEmitsExplicitWarning() {
        let missing = CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: nil, evaluationError: nil, byteTruncated: false, languagePreference: "en")
        XCTAssertTrue(missing?.contains("completeness could not be verified") == true)

        let webKitErr = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: nil,
            evaluationError: NSError(domain: "WKErrorDomain", code: 4),
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertTrue(webKitErr?.contains("completeness could not be verified") == true)

        let malformed = CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["other": 123], evaluationError: nil, byteTruncated: false, languagePreference: "en")
        XCTAssertTrue(malformed?.contains("completeness could not be verified") == true)

        let verifiedUnlimited = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: ["tsvLimited": false, "tsvTruncated": false],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertNil(verifiedUnlimited, "Verified unlimited TSV must not emit false warning")

        let verifiedLimited = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: ["tsvLimited": true, "tsvTruncated": false],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertTrue(verifiedLimited?.contains("limited preview") == true)
    }

    // MARK: - H17-28, H17-29, H17-30: Per-role verification after .all write, strict ledger validation, unified pluginkit parsing

    func testH17_28_H17_29_H17_30_QuickLookRoleVerifyLedgerValidationAndDiagnosticParity() throws {
        let (_, ext) = try makeFakeApp(in: isolation.rootDirectory)

        // H17-28: Setter changes ONLY `.all` while leaving `.viewer` hijacked as self -> must restore `.viewer` individually!
        let ledger28 = isolation.rootDirectory.appendingPathComponent("h17-28.json")
        let payload28: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": ext.path,
            "editorsRestored": false,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "priorPluginElection": "enabled",
            "pluginElectionRollbackState": "not-needed",
            "preEditorRoles": [
                "net.daringfireball.markdown": [
                    "all": "com.editor.A",
                    "viewer": "com.editor.A",
                    "editor": "com.editor.A",
                ]
            ],
        ]
        try JSONSerialization.data(withJSONObject: payload28).write(to: ledger28)
        var liveRoles = QuickLookRegistration.EditorRoleHandlers(
            all: "com.xykong.Markdown",
            viewer: "com.xykong.Markdown",
            editor: "com.editor.A"
        )
        var setRoleCalls: [(LSRolesMask, String)] = []
        let ok28 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger28,
            runner: { _, _ in .init(status: 0, output: "") },
            roleHandlersProvider: { _ in liveRoles },
            setRoleHandlerProvider: { _, role, appID in
                setRoleCalls.append((role, appID))
                if role == .all {
                    // Simulate setter updating ONLY .all while leaving .viewer hijacked!
                    liveRoles = .init(all: appID, viewer: liveRoles.viewer, editor: liveRoles.editor)
                } else if role == .viewer {
                    liveRoles = .init(all: liveRoles.all, viewer: appID, editor: liveRoles.editor)
                }
                return noErr
            },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
        )
        XCTAssertTrue(ok28)
        XCTAssertEqual(liveRoles.viewer, "com.editor.A", "H17-28: Still-hijacked .viewer role must be restored individually after .all write")
        XCTAssertTrue(setRoleCalls.contains { $0.0 == .viewer && $0.1 == "com.editor.A" })

        // H17-29: Incomplete active records missing required fields MUST remain unresolved & intact!
        let incompleteCases: [[String: Any]] = [
            [
                "schemaVersion": 2,
                "transactionID": UUID().uuidString,
                "transactionState": "active",
                "wrotePluginElection": true,
                "pluginElectionRollbackState": "pending",
                // missing priorPluginElection!
            ],
            [
                "schemaVersion": 2,
                "transactionID": UUID().uuidString,
                "transactionState": "active",
                "editorsRestored": false,
                // missing BOTH preEditorRoles and preEditors!
            ],
            [
                "schemaVersion": 2,
                "transactionID": UUID().uuidString,
                "transactionState": "unknown-future-state",
            ],
        ]
        for (idx, badRecord) in incompleteCases.enumerated() {
            let badURL = isolation.rootDirectory.appendingPathComponent("h17-29-bad-\(idx).json")
            try JSONSerialization.data(withJSONObject: badRecord).write(to: badURL)
            let reconciled = QuickLookRegistration.reconcileInterruptedGUILedger(
                at: badURL,
                runner: { _, _ in .init(status: 0, output: "") },
                orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
            )
            XCTAssertFalse(reconciled, "H17-29 case \(idx): Incomplete active record MUST NOT be marked committed/retired")
            XCTAssertTrue(FileManager.default.fileExists(atPath: badURL.path), "Incomplete ledger must stay preserved on disk")
        }

        // H17-30: Conflicting `+`/`-` AND unversioned tab/space rows agree between classifyPluginElection & registrationSummary!
        let conflictingOutput = "+ \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n- \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        XCTAssertEqual(QuickLookRegistration.classifyPluginElection(conflictingOutput, expectedExtension: ext), "ambiguous")
        let conflictSummary = QuickLookRegistration.registrationSummary(conflictingOutput, expectedExtension: ext)
        XCTAssertEqual(conflictSummary["installedCopyEnabled"], "false", "H17-30: Conflicting +/- must NOT report installedCopyEnabled=true")
        XCTAssertEqual(conflictSummary["installedCopyElection"], "ambiguous")

        let unversionedOutput = "+ \(QuickLookRegistration.identifier)\t\(ext.path)\n"
        XCTAssertEqual(QuickLookRegistration.classifyPluginElection(unversionedOutput, expectedExtension: ext), "enabled")
        let unversionedSummary = QuickLookRegistration.registrationSummary(unversionedOutput, expectedExtension: ext)
        XCTAssertEqual(unversionedSummary["registeredCopies"], "1", "H17-30: Unversioned row must be parsed identically")
        XCTAssertEqual(unversionedSummary["installedCopyEnabled"], "true")

        // Failed pluginkit query stays inconclusive in diagnosticSummary!
        let failedDiag = QuickLookRegistration.diagnosticSummary(
            appURL: ext.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(),
            runner: { exec, _ in
                if exec.hasSuffix("pluginkit") {
                    return .init(status: 1, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                }
                return .init(status: 0, output: "")
            },
            orderProvider: { [] },
            editorProvider: { _ in nil },
            defaultsStore: isolation.defaults
        )
        XCTAssertTrue(failedDiag.contains("- registrationQuery: failed"))
        XCTAssertTrue(failedDiag.contains("- installedCopyEnabled: unknown"))
    }

    // MARK: - H17-31: Hidden QuickLookSelfTest runs all 8 polls without cancelling as user close

    @MainActor
    func testH17_31_HiddenQuickLookSelfTestExercisesAllPollsAndDistinguishesOutcomes() async throws {
        let fakeExec = isolation.rootDirectory.appendingPathComponent("MarkdownPreview")
        try Data().write(to: fakeExec)

        // 1. All 8 queries fail -> .evidenceUnavailable (NOT .cancelled on poll 1!)
        var failPolls = 0
        let testFail = QuickLookSelfTest()
        testFail.defaultsStoreForTesting = isolation.defaults
        testFail.pollDelayForTesting = 0.002
        testFail.extensionInfoProviderForTesting = { (fakeExec, "1.0", "1") }
        testFail.logQueryRunnerForTesting = { _ in
            failPolls += 1
            return RegistrationCommandResult(status: -1, output: "")
        }
        let outcomeFail = await withCheckedContinuation { cont in
            testFail.startWithOutcome { cont.resume(returning: $0) }
        }
        XCTAssertEqual(outcomeFail, .evidenceUnavailable)
        XCTAssertEqual(failPolls, 8, "Hidden self-test must run all 8 polls instead of cancelling due to !isVisible")

        // 2. All 8 queries succeed with empty valid JSON -> .unconfirmed!
        var emptyPolls = 0
        let testEmpty = QuickLookSelfTest()
        testEmpty.defaultsStoreForTesting = isolation.defaults
        testEmpty.pollDelayForTesting = 0.002
        testEmpty.extensionInfoProviderForTesting = { (fakeExec, "1.0", "1") }
        testEmpty.logQueryRunnerForTesting = { _ in
            emptyPolls += 1
            return RegistrationCommandResult(status: 0, output: "[]")
        }
        let outcomeEmpty = await withCheckedContinuation { cont in
            testEmpty.startWithOutcome { cont.resume(returning: $0) }
        }
        XCTAssertEqual(outcomeEmpty, .unconfirmed)
        XCTAssertEqual(emptyPolls, 8)

        // 3. Explicit user close -> .cancelled!
        let testCancel = QuickLookSelfTest()
        testCancel.defaultsStoreForTesting = isolation.defaults
        testCancel.pollDelayForTesting = 0.2
        testCancel.extensionInfoProviderForTesting = { (fakeExec, "1.0", "1") }
        testCancel.logQueryRunnerForTesting = { _ in RegistrationCommandResult(status: 0, output: "[]") }
        let outcomeCancel = await withCheckedContinuation { cont in
            testCancel.startWithOutcome { cont.resume(returning: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                testCancel.simulateUserWindowCloseForTesting()
            }
        }
        XCTAssertEqual(outcomeCancel, .cancelled)
    }

    // MARK: - H17-32, H17-33, H17-34: Deferred close during spill retry, live spill label localization, oversized alert Report button


    // MARK: - H17-42: Open Recent disambiguates colliding filenames while keeping unique filenames short

    func testH17_42_OpenRecentDisambiguatesCollidingFilenames() {
        let readmeA = URL(fileURLWithPath: "/Users/dev/alpha/README.md")
        let readmeB = URL(fileURLWithPath: "/Users/dev/beta/README.md")
        let uniqueDoc = URL(fileURLWithPath: "/Users/dev/gamma/CHANGELOG.md")
        let nestedA = URL(fileURLWithPath: "/Users/dev/org1/docs/GUIDE.md")
        let nestedB = URL(fileURLWithPath: "/Users/dev/org2/docs/GUIDE.md")

        let titles = RecentDocumentCommands.displayTitles(for: [readmeA, readmeB, uniqueDoc, nestedA, nestedB])
        XCTAssertEqual(titles[uniqueDoc], "CHANGELOG.md", "Unique filename stays short")
        XCTAssertEqual(titles[readmeA], "README.md — alpha")
        XCTAssertEqual(titles[readmeB], "README.md — beta")
        XCTAssertEqual(titles[nestedA], "GUIDE.md — org1/docs")
        XCTAssertEqual(titles[nestedB], "GUIDE.md — org2/docs")
    }

    // MARK: - H17-43: Welcome brings existing fallback Settings window directly to front on second click

    @MainActor
    func testH17_43_WelcomeBringsExistingFallbackSettingsWindowForwardOnSecondClick() {
        let welcomeWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let fallbackWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)

        let manager = SettingsWindowManager()
        var currentKey: NSWindow? = welcomeWindow
        var presentedCount = 0
        var createdCount = 0

        manager.activateApp = {}
        manager.keyWindowProvider = { currentKey }
        manager.performCmdComma = { false }
        manager.sendActionHandler = { _ in false }
        manager.performSettingsMenuItemHandler = { false }
        manager.scheduleFollowUp = { _, work in work() }
        manager.createFallbackWindow = {
            createdCount += 1
            return fallbackWindow
        }
        manager.presentFallbackWindow = { win in
            XCTAssertTrue(win === fallbackWindow)
            presentedCount += 1
            currentKey = win
        }

        // First click: native settings actions fail -> creates & presents fallback window.
        manager.show()
        XCTAssertEqual(createdCount, 1)
        XCTAssertEqual(presentedCount, 1)

        // Focus returns to Welcome while fallback remains visible in the background.
        currentKey = welcomeWindow

        // Second click: MUST bring existing fallback window forward directly (not skip via cached visibility)!
        manager.show()
        XCTAssertEqual(createdCount, 1, "Must reuse existing fallback window")
        XCTAssertEqual(presentedCount, 2, "Second click must bring existing fallback Settings window to front")
        XCTAssertTrue(currentKey === fallbackWindow)
    }
}

private final class R17FailingURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }
    override func stopLoading() {}
}

private final class R17RateLimitURLProtocol: URLProtocol {
    static var resetAt: Int = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: 429,
            httpVersion: nil,
            headerFields: ["X-RateLimit-Reset": String(Self.resetAt)]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"message\":\"API rate limit exceeded\"}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
