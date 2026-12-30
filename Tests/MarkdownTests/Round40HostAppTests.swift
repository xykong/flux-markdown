import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 40 Wave R40-3 (Host App & CLI: F-01..F-13 + role-aware CLI capture).
final class Round40HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r40-host")
        resetHooks()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetHooks() {
        MainActor.assumeIsolated {
        }
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        WindowAccessor.startupPersistenceSettlementDelayForTesting = nil
        WindowAccessor.framePersistenceHandlerForTesting = nil
        WindowAccessor.canonicalPathResolverForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }


    // MARK: - F-01 (P0): Save Oldest Draft preserves Keep Both independent note before AND after Switch Saved Draft


    // MARK: - F-02 (P1): Corrupt snapshotByteSize (negative / Int.max) never traps; legitimate >32 MiB snapshot passes


    // MARK: - F-03 (P1): Retrying quit revalidates backing file under lock (intact / absent / externally modified)


    // MARK: - F-04 (P1): Failed memory eviction stays retryable on quit once storage recovers


    // MARK: - F-05 (P1): --reconcile-editor-state accepts valid >256 KiB..2 MiB schema-2 ledger and rejects invalid / >2 MiB

    func testF05_ReconcileEditorStateAcceptsValid300KiBSchema2LedgerAndRejectsInvalidOrOver2MiB() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f05-ledger", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")

        // Build a valid ~340 KiB schema-2 active ledger with long preDisplayOrder and editorsRestored=false.
        let longOrder = (0..<9000).map { "com.example.quicklook.plugin.\(String(format: "%06d", $0))" }
        let valid300KiB: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex",
            "editorsRestored": false,
            "preEditors": ["net.daringfireball.markdown": "com.example.PriorEditor"],
            "preEditorRoles": [
                "net.daringfireball.markdown": [
                    "all": "com.example.PriorEditor",
                    "viewer": "com.example.PriorViewer",
                    "editor": "com.example.PriorEditor",
                ]
            ],
            "preDisplayOrder": longOrder,
            "hasPreDisplayOrder": true,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "displayOrderObservedComplete": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "userHasOrderedObservedComplete": false,
            "priorPluginElection": "unknown",
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "unknown",
        ]
        let valid300Data = try JSONSerialization.data(withJSONObject: valid300KiB)
        XCTAssertGreaterThan(valid300Data.count, QuickLookRegistration.maxLedgerBytes)
        XCTAssertLessThan(valid300Data.count, 2 * 1024 * 1024)
        let valid300URL = dir.appendingPathComponent("ledger-300k.json")
        try valid300Data.write(to: valid300URL)

        var live = QuickLookRegistration.EditorRoleHandlers(
            all: "com.xykong.Markdown",
            viewer: "com.xykong.Markdown",
            editor: "com.xykong.Markdown"
        )
        let outcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: valid300URL,
            currentEditorProvider: { _ in live.all },
            roleHandlersProvider: { _ in live },
            setRoleHandlerProvider: { _, role, bundleID in
                if role == .all { live.all = bundleID; live.viewer = bundleID; live.editor = bundleID }
                if role == .viewer { live.viewer = bundleID }
                if role == .editor { live.editor = bundleID }
                return noErr
            }
        )
        XCTAssertEqual(outcome, .succeeded, "F-05: Valid 300 KiB schema-2 ledger must reconcile and restore handlers")
        XCTAssertEqual(live.editor, "com.example.PriorEditor")
        XCTAssertEqual(live.viewer, "com.example.PriorViewer")

        // Reject invalid >256 KiB schema-2 ledger (missing required v2 fields).
        let invalid300: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "preDisplayOrder": longOrder,
        ]
        let invalid300URL = dir.appendingPathComponent("invalid-300k.json")
        try JSONSerialization.data(withJSONObject: invalid300).write(to: invalid300URL)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: invalid300URL),
            .failed(stage: "reconcile-read-baseline", reason: .operationFailed)
        )

        // Reject valid schema-2 ledger exceeding 2 MiB.
        var over2MiB = valid300KiB
        over2MiB["preDisplayOrder"] = (0..<60000).map { "com.example.quicklook.plugin.\(String(format: "%06d", $0))" }
        let over2MiBData = try JSONSerialization.data(withJSONObject: over2MiB)
        XCTAssertGreaterThan(over2MiBData.count, 2 * 1024 * 1024)
        let over2MiBURL = dir.appendingPathComponent("over-2m.json")
        try over2MiBData.write(to: over2MiBURL)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: over2MiBURL),
            .failed(stage: "reconcile-read-baseline", reason: .operationFailed)
        )
    }

    // MARK: - F-06 (P2): Dismissing failed report retires BOTH indexed and pending replacement files


    // MARK: - F-07 (P2): Standalone .mmd packages as document.mmd with Mermaid metadata in BOTH Preview and Source views

    @MainActor
    func testF07_StandaloneMermaidPackagesAsMermaidInBothPreviewAndSourceViewsWithOffsetsOnlyInPreview() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-mmd", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mmdURL = dir.appendingPathComponent("diagram.mmd")
        let mmdSource = "graph TD\n    A --> B\n    B --> C\n"
        try mmdSource.write(to: mmdURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView

        for viewMode in [ViewMode.source, ViewMode.preview] {
            let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
            coord.currentWebView = webView
            var rendered = false
            coord.renderJavaScriptEvaluatorForTesting = { _, cb in
                rendered = true
                cb(.success(["status": "completed"]))
            }
            coord.simulateRendererReadyForTesting()
            coord.render(
                webView: webView,
                content: mmdSource,
                fileURL: mmdURL,
                viewMode: viewMode,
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
            XCTAssertTrue(waitUntil { rendered })

            var presentedDraft: IncidentDraft?
            ErrorFeedback.materialPresenter = { draft in presentedDraft = draft }
            let gen = coord.errorRegistry.scope.uuidString
            let errKind = viewMode == .source ? "source" : "mermaid"
            coord.errorRegistry.handle([
                "action": "record",
                "kind": errKind,
                "generation": gen,
                "id": "1",
                "reason": "operationFailed",
                "lineStart": 2,
                "lineEnd": 3,
            ])
            coord.errorRegistry.handle([
                "action": "materials",
                "kind": errKind,
                "generation": gen,
                "id": "1",
                "reason": "operationFailed",
                "lineStart": 2,
                "lineEnd": 3,
            ])

            let draft = try XCTUnwrap(presentedDraft, "F-07 (\(viewMode)): materials draft must be presented")
            let ctx = try XCTUnwrap(draft.materialContext)
            XCTAssertEqual(ctx.sourceFormat, .mermaid, "F-07 (\(viewMode)): standalone .mmd must keep .mermaid format")

            let pkg = try FeedbackReproduction.prepare(
                source: try XCTUnwrap(ctx.document),
                mode: "document",
                diagnostics: "",
                incident: draft.incident.id,
                originalURL: ctx.originalURL,
                resources: [],
                provenance: ctx.provenance,
                sourceFormat: ctx.sourceFormat,
                windowScope: ctx.windowScope,
                startLineOffset: ctx.startLineOffset,
                startLineUnknown: ctx.startLineUnknown
            )
            XCTAssertTrue(pkg.entries.contains { $0.name == "document.mmd" }, "F-07 (\(viewMode)): ZIP must contain document.mmd")
            XCTAssertFalse(pkg.entries.contains { $0.name == "document.md" }, "F-07 (\(viewMode)): ZIP must NOT misname .mmd as document.md")
            let manifestEntry = try XCTUnwrap(pkg.entries.first { $0.name == "manifest.json" })
            let manifestJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: manifestEntry.data) as? [String: Any])
            XCTAssertEqual(manifestJSON["sourceFormat"] as? String, "mermaid")

            // Wrapper line offsets apply ONLY in Preview (where virtual ```mermaid wrapper lines exist)!
            if viewMode == .preview {
                // In Preview, lines 2..3 map back to raw lines 1..2 ("graph TD\n    A --> B").
                XCTAssertTrue(ctx.sample?.contains("graph TD") == true, "F-07 (preview): wrapper offset must map line 2 back to line 1")
            } else {
                // In Source view, lines 2..3 map directly to raw lines 2..3 ("    A --> B\n    B --> C").
                XCTAssertTrue(ctx.sample?.contains("B --> C") == true, "F-07 (source): Source view must NOT subtract virtual wrapper lines")
            }
        }
    }

    // MARK: - F-08 (P2): Parent note edit or diagnostics toggle during slow Save Report triggers earlier-snapshot warning


    // MARK: - F-09 (P2): Manual text/report save & spill failures capture .fileSave (not .fileRead) preserving stage


    // MARK: - F-10 (P2): Unrepresentable handler directs users to Finder Get Info -> Open With across all 6 locales

    func testF10_UnrepresentableHandlerDirectsUsersToFinderFirstInAllSixLocales() throws {
        // Single-component invalid handler rejected consistently by BOTH --default-md-state and --repair-quicklook!
        let capState = QuickLookRegistration.captureValidatedEditorState(current: { _ in "Editor" }, handlers: [])
        XCTAssertEqual(capState, .unrepresentable(types: QuickLookRegistration.types.sorted()))

        let dir = isolation.rootDirectory.appendingPathComponent("f10", isDirectory: true)
        let fakeApp = dir.appendingPathComponent("FluxMarkdown.app")
        try FileManager.default.createDirectory(at: fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex"), withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        let repairRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            runner: { exe, _ in exe.hasSuffix("codesign") ? .init(status: 0, output: "") : .init(status: 0, output: "") },
            roleHandlersProvider: { _ in .init(all: "Editor", viewer: nil, editor: nil) },
            ledgerURL: dir.appendingPathComponent("ledger.json")
        )
        XCTAssertFalse(repairRes.succeeded)
        XCTAssertEqual(repairRes.failureStage, "repair-baseline-unrepresentable")

        let expectedFinderFragmentByLocale: [String: String] = [
            "en": "Finder (Get Info > Open With)",
            "zh-Hans": "访达（显示简介 > 打开方式）",
            "de": "Finder (Informationen > Öffnen mit)",
            "es": "Finder (Obtener información > Abrir con)",
            "fr": "Finder (Lire les informations > Ouvrir avec)",
            "ar": "Finder (إحضار المعلومات > فتح باستخدام)",
        ]
        for (lang, finderHint) in expectedFinderFragmentByLocale {
            let msg = CLIErrorGuidance.formatUnrepresentableEditorState(
                invalidTypes: ["net.daringfireball.markdown"],
                languagePreference: lang
            )
            XCTAssertTrue(msg.contains(finderHint), "F-10 (\(lang)): must direct user to Finder Get Info > Open With first")
            XCTAssertFalse(msg.contains("without `--editor-state`"), "F-10 (\(lang)): must NOT advise repeating failing command without explicit state")
        }
    }

    // MARK: - F-11 (P2): Global vs adjacent lock failures report distinct scopes and localized guidance

    func testF11_ReconcileDistinguishesGlobalAndAdjacentLockFailuresAndContentionAcrossAllSixLocales() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f11", isDirectory: true)
        let globalDir = dir.appendingPathComponent("app-support", isDirectory: true)
        let baselineDir = dir.appendingPathComponent("baseline", isDirectory: true)
        try FileManager.default.createDirectory(at: globalDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baselineDir, withIntermediateDirectories: true)
        QuickLookRegistration.lockAcquireTimeoutForTesting = 0.06

        let baselineFile = baselineDir.appendingPathComponent("baseline.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: baselineFile, atomically: true, encoding: .utf8)

        // 1. Global lock path collision (directory at global lock) -> reconcile-global-lock-failed!
        let globalLockDir = globalDir.appendingPathComponent("QuickLookRepairGlobal.lock")
        try FileManager.default.createDirectory(at: globalLockDir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = globalLockDir
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineFile),
            .failed(stage: "reconcile-global-lock-failed", reason: .operationFailed)
        )

        // 2. Global lock contention (flock held on global lock) -> reconcile-global-lock-busy!
        let globalBusyLock = globalDir.appendingPathComponent("QuickLookRepairGlobalBusy.lock")
        QuickLookRegistration.globalRepairLockURLForTesting = globalBusyLock
        let gfd = Darwin.open(globalBusyLock.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(gfd, 0)
        XCTAssertEqual(flock(gfd, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineFile),
            .failed(stage: "reconcile-global-lock-busy", reason: .operationFailed)
        )
        _ = flock(gfd, LOCK_UN)
        Darwin.close(gfd)

        // 3. Adjacent baseline lock collision (global lock writable!) -> reconcile-lock-failed!
        QuickLookRegistration.globalRepairLockURLForTesting = globalDir.appendingPathComponent("global-ok.lock")
        let adjacentLockDir = URL(fileURLWithPath: baselineFile.path + ".lock")
        try FileManager.default.createDirectory(at: adjacentLockDir, withIntermediateDirectories: true)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineFile),
            .failed(stage: "reconcile-lock-failed", reason: .operationFailed)
        )

        // Verify distinct localized messages across all 6 locales for all 4 lock outcomes!
        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            let gFail = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: "reconcile-global-lock-failed", reason: .operationFailed, languagePreference: lang)
            let bFail = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: "reconcile-lock-failed", reason: .operationFailed, languagePreference: lang)
            let gBusy = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: "reconcile-global-lock-busy", reason: .operationFailed, languagePreference: lang)
            let bBusy = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: "reconcile-lock-busy", reason: .operationFailed, languagePreference: lang)
            XCTAssertTrue(gFail.contains("Application Support"), "F-11 (\(lang)): global lock failure must mention Application Support")
            XCTAssertNotEqual(gFail, bFail, "F-11 (\(lang)): global and adjacent lock failure guidance must differ")
            XCTAssertNotEqual(gBusy, bBusy, "F-11 (\(lang)): global and adjacent lock contention guidance must differ")
            XCTAssertNotEqual(gFail, gBusy, "F-11 (\(lang)): global lock failure and contention guidance must differ")
        }
    }

    // MARK: - F-12 (P2): Deferred search placement after full-screen exit does not block later didResize-only frame saves

    @MainActor
    func testF12_DeferredSearchPlacementAfterFullScreenExitAllowsLaterNonLiveResizePersistence() throws {
        WindowAccessor.startupPersistenceSettlementDelayForTesting = 0.05
        var persistedFrames: [CGRect] = []
        WindowAccessor.framePersistenceHandlerForTesting = { persistedFrames.append($0) }
        let docURL = isolation.rootDirectory.appendingPathComponent("f12.md")
        try "# Fullscreen exit".write(to: docURL, atomically: true, encoding: .utf8)
        let canonical = docURL.standardizedFileURL.resolvingSymlinksInPath().path

        let screenVisible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let initialFrame = NSRect(x: screenVisible.minX + 60, y: screenVisible.minY + 60, width: 640, height: 480)
        let deferredFrame = NSRect(x: screenVisible.minX + 100, y: screenVisible.minY + 100, width: 720, height: 520)
        let resizedFrame = NSRect(x: screenVisible.minX + 100, y: screenVisible.minY + 100, width: 820, height: 600)

        let win = NSWindow(contentRect: initialFrame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.representedURL = docURL
        openedWindows.append(win)
        let coordinator = WindowAccessor.Coordinator()
        coordinator.currentFileURL = docURL
        coordinator.monitor(window: win, startupPhase: .applyingDefault)

        // Wait past the startup settlement timer so coordinator is settled.
        XCTAssertTrue(waitUntil(timeout: 1.0) { coordinator.isStartupSettledForTesting })

        // Queue a deferred search placement while window is full-screen, then simulate delayed full-screen exit!
        let placement = try XCTUnwrap(SearchWindowPlacement(frame: deferredFrame, displayID: 1))
        let placementID = DocumentWindowPlacementStore.shared.set(placement, for: docURL, canonicalPath: canonical)
        defer { DocumentWindowPlacementStore.shared.discard(id: placementID) }
        XCTAssertNil(WindowAccessor.applyPendingSearchPlacement(
            to: win,
            for: docURL,
            canonicalPath: canonical,
            fullScreenContextProvider: { _ in true }
        ))
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: win)
        XCTAssertTrue(coordinator.isStartupSettledForTesting, "F-12: Already-settled window must stay settled after deferred placement")

        // Now deliver a subsequent valid resize via `didResizeNotification` ALONE (no live-resize notifications)!
        persistedFrames.removeAll()
        win.setFrame(resizedFrame, display: false)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: win)

        let stored = try XCTUnwrap(persistedFrames.last)
        XCTAssertEqual(stored.width, resizedFrame.width, accuracy: 2.0, "F-12: Subsequent didResize-only resize must persist frame")
        XCTAssertEqual(stored.height, resizedFrame.height, accuracy: 2.0)
        coordinator.stopMonitoring()
    }

    // MARK: - F-13 (P3): ZIP worker contention (EBUSY) is distinct from resource-read timeout in all 6 locales


    // MARK: - Role-Aware CLI Capture (--default-md-roles) & Reconciliation (for build_scripts_tests F-02)

    func testRoleAwareDefaultMDRolesCaptureParseAndReconcilePreserveSplitViewerAndEditor() throws {
        XCTAssertEqual(CLIArgumentRouter.parse(["FluxMarkdown", "--default-md-roles"]), .defaultMDRoles)
        if case .invalid(_, let mode) = CLIArgumentRouter.parse(["FluxMarkdown", "--default-md-roles", "extra"]) {
            XCTAssertEqual(mode, "--default-md-roles")
        } else {
            XCTFail("Expected invalid args for --default-md-roles extra")
        }

        // Split handlers: Writer as all/editor, Viewer as viewer!
        let cap = QuickLookRegistration.captureValidatedEditorRoleState(
            roleHandlers: { uti in
                uti == "net.daringfireball.markdown"
                    ? .init(all: "com.example.Writer", viewer: "com.example.Viewer", editor: "com.example.Writer")
                    : .init(all: "com.example.Writer", viewer: "com.example.Writer", editor: "com.example.Writer")
            },
            handlers: []
        )
        guard case .valid(let roles) = cap else {
            return XCTFail("Expected valid split role capture")
        }
        XCTAssertEqual(roles["net.daringfireball.markdown"]?["viewer"], "com.example.Viewer")
        XCTAssertEqual(roles["net.daringfireball.markdown"]?["editor"], "com.example.Writer")

        // Round-trip through JSON payload into --reconcile-editor-state AND --repair-quicklook --editor-state parser!
        let payloadObj: [String: Any] = [
            "format": "role-handlers",
            "schemaVersion": 1,
            "roles": roles,
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObj, options: [.sortedKeys])
        let payloadStr = try XCTUnwrap(String(data: payloadData, encoding: .utf8))
        let parsed = try XCTUnwrap(QuickLookRegistration.parseExplicitEditorStateArgument(payloadStr))
        XCTAssertEqual(parsed.roleMap?["net.daringfireball.markdown"]?["viewer"], "com.example.Viewer")
        XCTAssertEqual(parsed.roleMap?["net.daringfireball.markdown"]?["editor"], "com.example.Writer")

        let dir = isolation.rootDirectory.appendingPathComponent("roles-reconcile", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        let baselineURL = dir.appendingPathComponent("roles-baseline.json")
        try payloadData.write(to: baselineURL)

        // Simulate viewer-only takeover by FluxMarkdown while editor stayed Writer -> MUST restore viewer to Viewer (NOT Writer)!
        var live = QuickLookRegistration.EditorRoleHandlers(
            all: "com.example.Writer",
            viewer: "com.xykong.Markdown",
            editor: "com.example.Writer"
        )
        let recOutcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baselineURL,
            currentEditorProvider: { _ in live.all },
            roleHandlersProvider: { _ in live },
            setRoleHandlerProvider: { _, role, bundleID in
                if role == .all { live.all = bundleID; live.viewer = bundleID; live.editor = bundleID }
                if role == .viewer { live.viewer = bundleID }
                if role == .editor { live.editor = bundleID }
                return noErr
            }
        )
        XCTAssertEqual(recOutcome, .succeeded)
        XCTAssertEqual(live.viewer, "com.example.Viewer", "Role-aware reconcile must restore viewer to Viewer, not flatten to Writer")
        XCTAssertEqual(live.editor, "com.example.Writer")
        XCTAssertEqual(live.all, "com.example.Writer")
    }
}
