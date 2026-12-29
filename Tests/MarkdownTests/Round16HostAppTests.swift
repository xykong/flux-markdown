import AppKit
import Foundation
import WebKit
import XCTest

private final class R16GitHubURLProtocol: URLProtocol {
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

final class Round16HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var priorLedgerEnv: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        isolation = try TestEnvironmentIsolationGuard(label: "r16-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Markdown", isDirectory: true)
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        R16GitHubURLProtocol.reset()
        resetHooks()
        ErrorFeedback.defaultOpenURLForTesting = { url in
            XCTFail("Unexpected browser handoff during silent XCTest: \(url)")
            return false
        }
    }

    override func tearDown() {
        resetHooks()
        R16GitHubURLProtocol.reset()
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
        WebRendererHost.beforePDFExportPreflightHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        DocumentPathCommands.copyWriterForTesting = nil
        DocumentPathCommands.failurePresenterForTesting = nil
        DocumentPathCommands.selectableFallbackPresenterForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsQuickLookRepairFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsErrorHistoryClearFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsMaterialSpillFlushOverrideForTesting = nil
        AppDelegate.terminationPrefFlusherForTesting = nil
        AppDelegate.terminationPrefDetailedFlusherForTesting = nil
        AppDelegate.terminationPublicationFlusherForTesting = nil
        AppDelegate.terminationQuickLookRepairFlusherForTesting = nil
        AppDelegate.terminationErrorHistoryClearFlusherForTesting = nil
        AppDelegate.terminationMaterialSpillFlusherForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationWarningAlertPresenterForTesting = nil
        MainActor.assumeIsolated {
            AppRelaunchCoordinator.shared.cancelPendingRelaunch()
        }
    }

    private func makeFakeApp(in dir: URL) throws -> (app: URL, ext: URL) {
        let app = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return (app, ext)
    }

    private func makeIsolatedDefaults(label: String) -> UserDefaults {
        let suite = "com.xykong.Markdown.r16.\(label).\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R16GitHubURLProtocol.self]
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

    // MARK: - H16-01: Closing materials window during initial read preserves saved spill intact

    @MainActor
    func testH16_01_ClosingDuringInitialSpillReadPreservesSavedDraftIntact() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h16-01", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16_384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65_536

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let initialSmall = "small-initial"
        let bigSaved = "H16_01_EDITED_DRAFT_" + String(repeating: "A", count: 2000)

        let draft1 = IncidentDraft(incident)
        draft1.materialContext = FeedbackMaterialContext(document: nil, sample: initialSmall, originalURL: nil, provenance: "sample", mode: "sample")
        let win1 = FeedbackMaterialWindow(draft1)
        FeedbackMaterialWindow.registerRetainedForTesting(win1)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win1.hasCompletedInitialSpillProbeForTesting })
        win1.setSourceTextForTesting(bigSaved)
        win1.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.isClosedForTesting })

        // Verify spill file exists on disk.
        let spillURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillURL.path))
        let originalBytes = try Data(contentsOf: spillURL)

        // Gate reader on reopen so close arrives BEFORE initial read returns!
        let readEntered = DispatchSemaphore(value: 0)
        let allowReadFinish = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            readEntered.signal()
            _ = allowReadFinish.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }

        let draft2 = IncidentDraft(incident)
        draft2.materialContext = FeedbackMaterialContext(document: nil, sample: initialSmall, originalURL: nil, provenance: "sample", mode: "sample")
        let win2 = FeedbackMaterialWindow(draft2)
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)

        // Attempt close while initial probe is in flight: MUST be deferred (not closed yet)!
        let shouldCloseNow = win2.windowShouldClose(try XCTUnwrap(win2.window))
        XCTAssertFalse(shouldCloseNow, "Close MUST be deferred until initial spill probe settles")
        XCTAssertFalse(win2.isClosedForTesting)

        // Release initial probe -> deferred close completes without deleting spill file!
        allowReadFinish.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { win2.isClosedForTesting })
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillURL.path), "Spill file MUST remain intact after deferred close")
        XCTAssertEqual(try Data(contentsOf: spillURL), originalBytes, "Spill file bytes MUST match untouched")

        // Reopen normally and confirm exact edited text recovers!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let draft3 = IncidentDraft(incident)
        draft3.materialContext = FeedbackMaterialContext(document: nil, sample: initialSmall, originalURL: nil, provenance: "sample", mode: "sample")
        let win3 = FeedbackMaterialWindow(draft3)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win3.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(win3.editorTextForTesting, bigSaved)
    }

    // MARK: - H16-02: Oversized fallback never overwrites protected secondary draft

    @MainActor
    func testH16_02_OversizedFallbackAllocatesDistinctVersionWhenPrimaryAndSecondaryProtected() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h16-02", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16_384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65_536

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let textA = "DRAFT_A_" + String(repeating: "A", count: 1600)
        let textB = "DRAFT_B_" + String(repeating: "B", count: 1600)
        let textC = "DRAFT_C_" + String(repeating: "C", count: 1600)

        // 1. Save draft A as primary spill file.
        let win1 = FeedbackMaterialWindow(IncidentDraft(incident))
        FeedbackMaterialWindow.registerRetainedForTesting(win1)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win1.hasCompletedInitialSpillProbeForTesting })
        win1.setSourceTextForTesting(textA)
        win1.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.isClosedForTesting })
        let primaryURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" })
        )
        let bytesA = try Data(contentsOf: primaryURL)

        // 2. Reopen while A is temporarily unreadable -> save fallback B to a distinct second file.
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadNoPermission) }
        let win2 = FeedbackMaterialWindow(IncidentDraft(incident))
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win2.hasCompletedInitialSpillProbeForTesting && win2.hasProtectedUnreadableSpillForTesting })
        win2.setSourceTextForTesting(textB)
        win2.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win2.isClosedForTesting })
        let secondaryURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: {
                    $0.lastPathComponent.hasPrefix(incident.id.uuidString)
                        && $0.pathExtension == "json"
                        && $0.lastPathComponent != primaryURL.lastPathComponent
                })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondaryURL.path))
        let bytesB = try Data(contentsOf: secondaryURL)
        XCTAssertEqual(try Data(contentsOf: primaryURL), bytesA)

        // 3. Reopen while BOTH A and B are unreadable -> save third fallback C.
        let win3 = FeedbackMaterialWindow(IncidentDraft(incident))
        FeedbackMaterialWindow.registerRetainedForTesting(win3)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win3.hasCompletedInitialSpillProbeForTesting && win3.hasProtectedUnreadableSpillForTesting })
        win3.setSourceTextForTesting(textC)
        win3.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win3.isClosedForTesting })

        // BOTH A and B MUST remain byte-for-byte intact, and a 3rd versioned file holds C!
        XCTAssertEqual(try Data(contentsOf: primaryURL), bytesA, "Protected primary A MUST NOT be overwritten")
        XCTAssertEqual(try Data(contentsOf: secondaryURL), bytesB, "Protected secondary B MUST NOT be overwritten")
        let allFiles = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" }
        XCTAssertEqual(allFiles.count, 3, "A distinct 3rd versioned spill file MUST be allocated for C")
        let thirdURL = try XCTUnwrap(allFiles.first { $0.lastPathComponent != primaryURL.lastPathComponent && $0.lastPathComponent != secondaryURL.lastPathComponent })
        XCTAssertTrue(try String(contentsOf: thirdURL, encoding: .utf8).contains("DRAFT_C_"))
    }

    // MARK: - H16-03 & H16-24: Repeated Keep Both preserves all 3 versions and names Switch Saved Draft in all 6 locales

    @MainActor
    func testH16_03_and_H16_24_RepeatedKeepBothPreservesThreeDraftsAndNamesSwitchButton() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h16-03", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32_768
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 131_072
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draftA = "VERSION_A_" + String(repeating: "A", count: 1500)
        let draftB = "VERSION_B_short"
        let draftC = "VERSION_C_short"

        // 1. Save oversized draft A on disk.
        let w1 = FeedbackMaterialWindow(IncidentDraft(incident))
        FeedbackMaterialWindow.registerRetainedForTesting(w1)
        XCTAssertTrue(waitUntil(timeout: 2.0) { w1.hasCompletedInitialSpillProbeForTesting })
        w1.setSourceTextForTesting(draftA)
        w1.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { w1.isClosedForTesting })

        // 2. Reopen while gating read -> type B before A loads -> Resolve Drafts (Keep Both) -> close.
        let gate1Entered = DispatchSemaphore(value: 0)
        let gate1Release = DispatchSemaphore(value: 0)
        var gatedOnce1 = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if !gatedOnce1 {
                gatedOnce1 = true
                gate1Entered.signal()
                _ = gate1Release.wait(timeout: .now() + 5.0)
            }
            return try Data(contentsOf: url)
        }
        let w2 = FeedbackMaterialWindow(IncidentDraft(incident))
        FeedbackMaterialWindow.registerRetainedForTesting(w2)
        XCTAssertEqual(gate1Entered.wait(timeout: .now() + 2.0), .success)
        w2.setSourceTextForTesting(draftB)
        gate1Release.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { w2.hasCompletedInitialSpillProbeForTesting && w2.hasSpillConflictForTesting })

        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        w2.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w2.hasSpillConflictForTesting && w2.hasAlternateSnapshotForTesting })
        XCTAssertTrue(w2.statusTextForTesting.contains("Switch Saved Draft"), "H16-24: Keep Both confirmation MUST name Switch Saved Draft")
        w2.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { w2.isClosedForTesting })

        // 3. Reopen again while gating read -> type C before (B+A) loads -> Resolve Drafts (Keep Both) again!
        let gate2Entered = DispatchSemaphore(value: 0)
        let gate2Release = DispatchSemaphore(value: 0)
        var gatedOnce2 = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if !gatedOnce2 {
                gatedOnce2 = true
                gate2Entered.signal()
                _ = gate2Release.wait(timeout: .now() + 5.0)
            }
            return try Data(contentsOf: url)
        }
        let w3 = FeedbackMaterialWindow(IncidentDraft(incident))
        FeedbackMaterialWindow.registerRetainedForTesting(w3)
        XCTAssertEqual(gate2Entered.wait(timeout: .now() + 2.0), .success)
        w3.setSourceTextForTesting(draftC)
        gate2Release.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { w3.hasCompletedInitialSpillProbeForTesting && w3.hasSpillConflictForTesting })

        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        w3.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !w3.hasSpillConflictForTesting && w3.hasAlternateSnapshotForTesting })

        // Close & reopen one more time, then cycle Switch Saved Draft and assert ALL 3 versions (A, B, C) survive!
        w3.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { w3.isClosedForTesting })

        let w4 = FeedbackMaterialWindow(IncidentDraft(incident))
        FeedbackMaterialWindow.registerRetainedForTesting(w4)
        XCTAssertTrue(waitUntil(timeout: 2.0) { w4.hasCompletedInitialSpillProbeForTesting })
        var seen: Set<String> = [w4.editorTextForTesting]
        for _ in 0..<3 {
            w4.switchToAlternateSnapshotForTesting()
            seen.insert(w4.editorTextForTesting)
        }
        XCTAssertEqual(seen, [draftA, draftB, draftC], "H16-03: All three versions A, B, C MUST survive two successive Keep Both operations")

        // H16-24: Verify all 6 locales name their exact localized Switch Saved Draft button label!
        let hostResourcesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Markdown", isDirectory: true)
        for loc in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            let lproj = hostResourcesURL.appendingPathComponent("\(loc).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: lproj) as? [String: String])
            let btn = try XCTUnwrap(dict["Switch Saved Draft"])
            let msg = try XCTUnwrap(dict["Kept all saved versions. Use Switch Saved Draft to switch between retained drafts."])
            XCTAssertTrue(msg.contains(btn), "Locale \(loc) Keep Both message MUST contain localized Switch Saved Draft button title '\(btn)'")
        }
    }

    // MARK: - H16-04: New Report preserves materials-only edits made with empty notes

    @MainActor
    func testH16_04_NewReportPreservesMaterialsOnlyEditsAndAllowsRestore() throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        XCTAssertFalse(store.hasUnsavedEditableContent)
        let originalID = store.trackingIncident.id

        let materialsDraft = IncidentDraft(store.trackingIncident)
        let win = FeedbackMaterialWindow(materialsDraft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting("REPRO_FRAGMENT_ONLY_NO_NOTES")
        win.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.isClosedForTesting })

        // Even with empty notes & unedited diagnostics, parent store MUST report unsaved content!
        XCTAssertTrue(store.hasUnsavedEditableContent, "H16-04: Parent store MUST detect archived materials-only edits")
        store.startNewReport(preserveCurrent: true)
        XCTAssertNotEqual(store.trackingIncident.id, originalID)
        XCTAssertEqual(store.previousDrafts.first?.id, originalID, "Original incident UUID MUST be archived in previousDrafts")

        XCTAssertTrue(store.restorePreviousDraft(originalID))
        XCTAssertEqual(store.trackingIncident.id, originalID)
        let reopened = FeedbackMaterialWindow(IncidentDraft(store.trackingIncident))
        XCTAssertTrue(waitUntil(timeout: 2.0) { reopened.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(reopened.editorTextForTesting, "REPRO_FRAGMENT_ONLY_NO_NOTES")
    }

    // MARK: - H16-05: Quick Look repair reconciles prior ledger BEFORE sampling live editor baseline

    func testH16_05_RepairSamplesEditorBaselineInsideLockAfterPriorLedgerReconciliation() throws {
        let fake = try makeFakeApp(in: isolation.rootDirectory)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h16-05-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL

        // Write an interrupted prior repair ledger that recorded Editor A before FluxMarkdown took over.
        let priorLedger: [String: Any] = [
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": fake.ext.path,
            "editorsRestored": false,
            "preEditors": ["net.daringfireball.markdown": "com.editor.A"],
            "preEditorRoles": [
                "net.daringfireball.markdown": [
                    "all": "com.editor.A",
                    "viewer": "com.editor.A",
                    "editor": "com.editor.A",
                ]
            ],
        ]
        let priorData = try JSONSerialization.data(withJSONObject: priorLedger, options: [.sortedKeys])
        try priorData.write(to: ledgerURL)

        var currentRoles: [String: QuickLookRegistration.EditorRoleHandlers] = [
            "net.daringfireball.markdown": .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
        ]
        var sampledAfterReconcile: String?
        var lsregisterCount = 0

        let runner: QuickLookRegistration.Runner = { path, args in
            if path.hasSuffix("codesign") { return .init(status: 0, output: "") }
            if path.hasSuffix("lsregister") {
                lsregisterCount += 1
                // Before lsregister runs, prior reconciliation MUST already have restored Editor A!
                sampledAfterReconcile = currentRoles["net.daringfireball.markdown"]?.all
                // Simulate lsregister switching handler to FluxMarkdown again!
                currentRoles["net.daringfireball.markdown"] = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                return .init(status: 0, output: "")
            }
            if path.hasSuffix("pluginkit") {
                if args.contains("-m") { return .init(status: 0, output: "+\tcom.xykong.Markdown.QuickLook(1.0)\t0000-0000\t2026-01-01\t\(fake.ext.path)\n") }
                return .init(status: 0, output: "")
            }
            if path.hasSuffix("qlmanage") { return .init(status: 0, output: "") }
            return .init(status: 0, output: "")
        }

        let res = QuickLookRegistration.repair(
            appURL: fake.app,
            captureEditors: {
                ["net.daringfireball.markdown": currentRoles["net.daringfireball.markdown"]?.all ?? ""]
            },
            currentEditorProvider: { uti in currentRoles[uti]?.all },
            setEditorProvider: { uti, bid in
                currentRoles[uti] = .init(all: bid, viewer: bid, editor: bid)
                return noErr
            },
            orderSnapshotProvider: { .init(displayOrder: .valid(["com.xykong.Markdown.QuickLook"]), userHasOrdered: .valid(true)) },
            runner: runner,
            roleHandlersProvider: { uti in currentRoles[uti] ?? .init(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { uti, role, bid in
                var cur = currentRoles[uti] ?? .init(all: nil, viewer: nil, editor: nil)
                if role == .all { cur = .init(all: bid, viewer: bid, editor: bid) }
                else if role == .viewer { cur = .init(all: cur.all, viewer: bid, editor: cur.editor) }
                else if role == .editor { cur = .init(all: cur.all, viewer: cur.viewer, editor: bid) }
                currentRoles[uti] = cur
                return noErr
            }
        )

        XCTAssertTrue(res.errors.isEmpty, "Unexpected errors: \(res.errors)")
        XCTAssertEqual(lsregisterCount, 1)
        XCTAssertEqual(sampledAfterReconcile, "com.editor.A", "H16-05: Live baseline MUST be captured AFTER prior ledger restores Editor A")
        XCTAssertEqual(currentRoles["net.daringfireball.markdown"]?.all, "com.editor.A", "Editor A MUST be restored after second lsregister")
    }

    // MARK: - H16-06: Startup recovery restores viewer-only / editor-only role changes when .all stayed unchanged

    func testH16_06_StartupRecoveryRestoresIndividualViewerRoleWhenAllRoleUnchanged() throws {
        let fake = try makeFakeApp(in: isolation.rootDirectory)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h16-06-ledger.json")
        let priorLedger: [String: Any] = [
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": fake.ext.path,
            "editorsRestored": false,
            "preEditors": ["net.daringfireball.markdown": "com.editor.A"],
            "preEditorRoles": [
                "net.daringfireball.markdown": [
                    "all": "com.editor.A",
                    "viewer": "com.editor.A",
                    "editor": "com.editor.A",
                ]
            ],
        ]
        try JSONSerialization.data(withJSONObject: priorLedger, options: [.sortedKeys]).write(to: ledgerURL)

        var roles = QuickLookRegistration.EditorRoleHandlers(all: "com.editor.A", viewer: "com.xykong.Markdown", editor: "com.editor.A")
        var restoredViewer = false

        let ok = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            currentEditorProvider: { _ in roles.all },
            setEditorProvider: { _, bid in
                roles = .init(all: bid, viewer: bid, editor: bid)
                return noErr
            },
            roleHandlersProvider: { _ in roles },
            setRoleHandlerProvider: { _, mask, bid in
                if mask == .viewer {
                    restoredViewer = true
                    roles = .init(all: roles.all, viewer: bid, editor: roles.editor)
                } else if mask == .editor {
                    roles = .init(all: roles.all, viewer: roles.viewer, editor: bid)
                }
                return noErr
            }
        )

        XCTAssertTrue(ok)
        XCTAssertTrue(restoredViewer, "H16-06: Startup recovery MUST fall through to individual .viewer restoration")
        XCTAssertEqual(roles.viewer, "com.editor.A")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path))
    }

    // MARK: - H16-07: Missing plug-in record keeps prior disabled rollback pending

    func testH16_07_MissingPluginRecordKeepsPriorDisabledRollbackPending() throws {
        let fake = try makeFakeApp(in: isolation.rootDirectory)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h16-07-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL

        var pluginkitQueryCount = 0
        var enabledExtension = false
        let failingRunner: QuickLookRegistration.Runner = { path, args in
            if path.hasSuffix("codesign") { return .init(status: 0, output: "") }
            if path.hasSuffix("lsregister") { return .init(status: 0, output: "") }
            if path.hasSuffix("pluginkit") {
                if args.contains("-m") {
                    pluginkitQueryCount += 1
                    if pluginkitQueryCount == 1 {
                        return .init(status: 0, output: "-\tcom.xykong.Markdown.QuickLook(1.0)\t0000-0000\t2026-01-01\t\(fake.ext.path)\n")
                    }
                    if pluginkitQueryCount == 2 && enabledExtension {
                        return .init(status: 0, output: "+\tcom.xykong.Markdown.QuickLook(1.0)\t0000-0000\t2026-01-01\t\(fake.ext.path)\n")
                    }
                    // On rollback verification, return empty output (absent)!
                    return .init(status: 0, output: "")
                }
                if args.contains("use") {
                    enabledExtension = true
                    return .init(status: 0, output: "")
                }
                return .init(status: 0, output: "")
            }
            if path.hasSuffix("defaults") { return .init(status: 1, output: "order-read-failed") }
            if path.hasSuffix("qlmanage") { return .init(status: 0, output: "") }
            return .init(status: 0, output: "")
        }

        let res = QuickLookRegistration.repair(
            appURL: fake.app,
            captureEditors: { ["net.daringfireball.markdown": "com.editor.A"] },
            currentEditorProvider: { _ in "com.editor.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { .init(displayOrder: .unreadable, userHasOrdered: .unreadable) },
            runner: failingRunner,
            roleHandlersProvider: { _ in .init(all: "com.editor.A", viewer: "com.editor.A", editor: "com.editor.A") },
            setRoleHandlerProvider: { _, _, _ in noErr }
        )

        XCTAssertTrue(res.errors.contains("extension-election-rollback-failed"), "H16-07: Absent listing MUST NOT retire prior-disabled rollback; errors=\(res.errors)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path), "Ledger MUST be preserved while prior-disabled rollback is pending")
        let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: ledgerURL)) as? [String: Any])
        XCTAssertEqual(saved["pluginElectionRollbackState"] as? String, "pending")

        // Next startup observes the delayed enabled registration -> disables it and cleans up ledger!
        var disabledCalled = false
        var isEnabledNow = true
        let recoveryRunner: QuickLookRegistration.Runner = { path, args in
            if path.hasSuffix("pluginkit") {
                if args.contains("-m") {
                    let prefix = isEnabledNow ? "+" : "-"
                    return .init(status: 0, output: "\(prefix)\tcom.xykong.Markdown.QuickLook(1.0)\t0000-0000\t2026-01-01\t\(fake.ext.path)\n")
                }
                if args.contains("ignore") {
                    disabledCalled = true
                    isEnabledNow = false
                    return .init(status: 0, output: "")
                }
            }
            return .init(status: 0, output: "")
        }
        let recovered = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: recoveryRunner,
            currentEditorProvider: { _ in "com.editor.A" },
            setEditorProvider: { _, _ in noErr }
        )
        XCTAssertTrue(recovered)
        XCTAssertTrue(disabledCalled, "Delayed enabled extension MUST be disabled on next recovery")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path))
    }

    // MARK: - H16-08: Unopenable cross-process lock fails closed with zero mutations

    func testH16_08_UnopenableLockFailsClosedWithoutRunningMutations() throws {
        let fake = try makeFakeApp(in: isolation.rootDirectory)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h16-08-ledger.json")
        let lockURL = URL(fileURLWithPath: ledgerURL.path + ".lock")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL

        // Place a writable ledger next to a directory at the `.lock` path (so open(O_CREAT|O_RDWR) fails with EISDIR).
        let priorLedger: [String: Any] = [
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": fake.ext.path,
            "expectedBundleID": "com.xykong.Markdown.QuickLook",
            "defaultEditorBefore": ["net.daringfireball.markdown": "com.editor.A"],
            "quickLookPreferenceChanged": false,
            "pluginElectionChanged": false,
        ]
        try JSONSerialization.data(withJSONObject: priorLedger).write(to: ledgerURL)
        try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: true)

        var mutationCount = 0
        let spyRunner: QuickLookRegistration.Runner = { path, _ in
            if path.hasSuffix("codesign") { return .init(status: 0, output: "") }
            mutationCount += 1
            return .init(status: 0, output: "")
        }

        let startupOK = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: spyRunner,
            currentEditorProvider: { _ in "com.xykong.Markdown" },
            setEditorProvider: { _, _ in mutationCount += 1; return noErr }
        )
        XCTAssertFalse(startupOK, "Startup reconciliation MUST fail closed when lock cannot be acquired")
        XCTAssertEqual(mutationCount, 0, "Zero preference/registration commands may run when lock fails")

        let repairRes = QuickLookRegistration.repair(
            appURL: fake.app,
            captureEditors: { ["net.daringfireball.markdown": "com.editor.A"] },
            currentEditorProvider: { _ in "com.editor.A" },
            setEditorProvider: { _, _ in mutationCount += 1; return noErr },
            runner: spyRunner
        )
        XCTAssertTrue(repairRes.errors.contains("repair-ledger-lock-failed"), "Repair MUST fail closed with repair-ledger-lock-failed; got \(repairRes.errors)")
        XCTAssertEqual(mutationCount, 0, "Zero lsregister/pluginkit/defaults mutations may run when lock fails")
    }

    // MARK: - H16-09: Startup recovery commits terminal state BEFORE delete so failed delete never replays rollback

    func testH16_09_StartupRecoveryPersistsCommittedStateBeforeRemovalPreventingStaleReplay() throws {
        let fake = try makeFakeApp(in: isolation.rootDirectory)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h16-09-ledger.json")
        let priorLedger: [String: Any] = [
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": fake.ext.path,
            "editorsRestored": true,
            "wrotePluginElection": true,
            "priorPluginElection": "disabled",
            "pluginElectionRollbackState": "pending",
        ]
        try JSONSerialization.data(withJSONObject: priorLedger).write(to: ledgerURL)

        var isEnabled = true
        var disableCount = 0
        let runner: QuickLookRegistration.Runner = { path, args in
            if path.hasSuffix("pluginkit") {
                if args.contains("-m") {
                    return .init(status: 0, output: "\(isEnabled ? "+" : "-")\tcom.xykong.Markdown.QuickLook(1.0)\t0000-0000\t2026-01-01\t\(fake.ext.path)\n")
                }
                if args.contains("ignore") {
                    disableCount += 1
                    isEnabled = false
                    return .init(status: 0, output: "")
                }
            }
            return .init(status: 0, output: "")
        }

        // First startup succeeds and writes terminal "committed" state BEFORE failing removeItem!
        let ok1 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: runner,
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr },
            removeLedgerProvider: { _ in throw CocoaError(.fileWriteNoPermission) }
        )
        XCTAssertTrue(ok1, "Terminal committed persistence succeeded even though removal failed")
        XCTAssertEqual(disableCount, 1)
        let persisted = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: ledgerURL)) as? [String: Any])
        XCTAssertEqual(persisted["transactionState"] as? String, "committed")

        // User later enables the extension themselves; second startup MUST NOT replay stale disable rollback!
        isEnabled = true
        let ok2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: runner,
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr }
        )
        XCTAssertTrue(ok2)
        XCTAssertEqual(disableCount, 1, "H16-09: Committed ledger MUST NOT replay rollback after user re-enables extension")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path))
    }

    // MARK: - H16-10: Timed-out PDF export during held preflight reports .failed to quit drain

    @MainActor
    func testH16_10_TimedOutPDFPreflightReportsFailedOutcomeToQuitDrain() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h16-10.md")
        let destURL = isolation.rootDirectory.appendingPathComponent("h16-10.pdf")
        try "# PDF Timeout\n".write(to: docURL, atomically: true, encoding: .utf8)

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        coordinator.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        coordinator.pdfPrintTimeoutForTesting = 0.2

        let preflightEntered = DispatchSemaphore(value: 0)
        let releasePreflight = DispatchSemaphore(value: 0)
        WebRendererHost.beforePDFExportPreflightHook = {
            preflightEntered.signal()
            _ = releasePreflight.wait(timeout: .now() + 5.0)
        }
        defer { releasePreflight.signal() }

        coordinator.exportPDF(webView: webView, to: destURL)
        XCTAssertEqual(preflightEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(DestinationPublicationQueue.shared.hasPendingConfirmedWrites)

        var drainResult: Bool?
        DestinationPublicationQueue.shared.flushPendingWritesAsync(timeout: 2.0) { ok in
            drainResult = ok
        }

        // Wait for the 0.2s print timeout to fire while preflight is held -> MUST report false (.failed), NOT true (.cancelled)!
        XCTAssertTrue(waitUntil(timeout: 3.0) { drainResult != nil })
        XCTAssertEqual(drainResult, false, "H16-10: Timed-out PDF print MUST release ticket as .failed so quit drain reports failure")
    }

    // MARK: - H16-11: Delayed PDF commit warning uses frozen context/detached path after document switch and retires on late success

    @MainActor
    func testH16_11_DelayedPDFCommitWarningUsesDetachedRecoveryAfterSwitchAndRetiresOnSuccess() throws {
        let docA = isolation.rootDirectory.appendingPathComponent("h16-11-a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("h16-11-b.md")
        let destPDF = isolation.rootDirectory.appendingPathComponent("h16-11.pdf")
        try "# Doc A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: docB, atomically: true, encoding: .utf8)

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)
        coordinator.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        coordinator.pdfPrintTimeoutForTesting = 0.15

        var completeCommit: ((Bool) -> Void)?
        var captureReleased = false
        coordinator.pdfPrintOperationRunnerWithCaptureHookForTesting = { _, ticket, onCaptureFinished, completion in
            onCaptureFinished()
            captureReleased = true
            completeCommit = { ok in
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: ok ? .succeeded : .failed)
                completion(ok)
            }
        }

        var detachedAlertIncidents: [ErrorIncident] = []
        var detachedRecoveryTitles: [String?] = []
        ErrorFeedback.alertPresenterForTesting = { incident, _, recoveryTitle, _ in
            detachedAlertIncidents.append(incident)
            detachedRecoveryTitles.append(recoveryTitle)
        }

        // Case 1: Switch window to Doc B after capture finishes, before commit timeout fires -> MUST present detached, NEVER on Doc B!
        coordinator.exportPDF(webView: webView, to: destPDF)
        XCTAssertTrue(waitUntil(timeout: 2.0) { captureReleased && completeCommit != nil })
        coordinator.bindForTesting(webView: webView, fileURL: docB, rendererReady: true)

        XCTAssertTrue(waitUntil(timeout: 2.0) { !detachedAlertIncidents.isEmpty }, "H16-11: Delayed commit warning after doc switch MUST route detached")
        XCTAssertEqual(detachedAlertIncidents.first?.stage, "commit-pdf")
        XCTAssertEqual(detachedRecoveryTitles.first, "Open in FluxMarkdown")
        XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty, "H16-11: Doc B webView MUST NOT receive Doc A's commit warning")
        completeCommit?(true)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !DestinationPublicationQueue.shared.hasPendingConfirmedWrites })

        // Case 2: Stay on Doc A so warning attaches inline -> late success MUST retire that inline warning!
        completeCommit = nil
        captureReleased = false
        detachedAlertIncidents.removeAll()
        coordinator.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)
        coordinator.exportPDF(webView: webView, to: destPDF)
        XCTAssertTrue(waitUntil(timeout: 2.0) { captureReleased && completeCommit != nil })
        XCTAssertTrue(waitUntil(timeout: 2.0) { !webView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty })
        completeCommit?(true)
        XCTAssertTrue(waitUntil(timeout: 2.0) { webView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty }, "Late PDF success MUST retire the mounted commit warning")
    }

    // MARK: - H16-13: Find recovery keeps search notice until renderer confirms true, waiting via waitForSearchAvailable

    @MainActor
    func testH16_13_FindRecoveryWaitsOnFalseAndDismissesNoticeOnlyAfterTrue() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h16-13.md")
        try "# Doc\n".write(to: docURL, atomically: true, encoding: .utf8)

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        // Attach a missing-target .search notice first (simulating failed heading jump).
        coordinator.showFailure(.search, guidance: "Missing heading.", recoveryTitle: "Find...", recovery: nil, dismissesOnRecovery: false)
        XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.count, 1)

        var evalCalls = 0
        var waitCallback: ((Result<Any, Error>) -> Void)?
        coordinator.showSearchExplicitly(
            in: webView,
            allowOverlayWait: true,
            evaluator: { _, cb in
                evalCalls += 1
                // First call returns false (Help modal open); retry after overlay closes returns true!
                cb(evalCalls >= 2, nil)
            },
            waitEvaluator: { js, cb in
                XCTAssertTrue(js.contains("waitForSearchAvailable"))
                waitCallback = cb
            }
        )

        XCTAssertTrue(waitUntil(timeout: 2.0) { waitCallback != nil })
        XCTAssertEqual(evalCalls, 1)
        XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.count, 1, "H16-13: Notice MUST stay visible while renderer returned false and overlay wait is pending")

        // Overlay dismisses -> wait resolves true -> retries once -> eval returns true -> notice dismissed!
        waitCallback?(.success(true))
        XCTAssertTrue(waitUntil(timeout: 2.0) { evalCalls == 2 && webView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty })

        // Verify timeout/false wait retains notice instead of dismissing it.
        coordinator.showFailure(.search, guidance: "Missing heading.", recoveryTitle: "Find...", recovery: nil, dismissesOnRecovery: false)
        var waitTimedOutDone = false
        coordinator.showSearchExplicitly(
            in: webView,
            allowOverlayWait: true,
            evaluator: { _, cb in cb(false, nil) },
            waitEvaluator: { _, cb in
                cb(.success(false))
                waitTimedOutDone = true
            }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { waitTimedOutDone })
        XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.count, 1, "Notice MUST remain intact when waitForSearchAvailable returns false")
    }

    // MARK: - H16-14: Save ZIP disabled while initial spill probe in flight; adoption advances revision

    @MainActor
    func testH16_14_SaveZIPDisabledDuringInitialProbeAndAdoptionAdvancesRevision() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h16-14", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16_384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65_536

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let savedBig = "H16_14_RESTORED_" + String(repeating: "R", count: 1600)

        let w1 = FeedbackMaterialWindow(IncidentDraft(incident))
        FeedbackMaterialWindow.registerRetainedForTesting(w1)
        XCTAssertTrue(waitUntil(timeout: 2.0) { w1.hasCompletedInitialSpillProbeForTesting })
        w1.setSourceTextForTesting(savedBig)
        w1.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { w1.isClosedForTesting })

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            entered.signal()
            _ = release.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }

        let draft2 = IncidentDraft(incident)
        draft2.materialContext = FeedbackMaterialContext(document: nil, sample: "tiny-initial", originalURL: nil, provenance: "sample", mode: "sample")
        let w2 = FeedbackMaterialWindow(draft2)
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        let revBefore = w2.resourceSelectionRevisionForTesting

        XCTAssertFalse(w2.isSaveEnabledForTesting, "H16-14: Save ZIP MUST be disabled while initial spill probe is in flight")
        XCTAssertFalse(w2.isOpenPageEnabledForTesting, "H16-14: Open Feedback Page MUST be disabled while initial spill probe is in flight")

        release.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { w2.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(w2.editorTextForTesting, savedBig)
        XCTAssertGreaterThan(w2.resourceSelectionRevisionForTesting, revBefore, "H16-14: Adoption MUST advance resourceSelectionRevision")
        XCTAssertTrue(w2.isSaveEnabledForTesting)
    }

    // MARK: - H16-15: Toggling Include diagnostics during delayed oversized spill close keeps window open

    @MainActor
    func testH16_15_TogglingIncludeDiagnosticsDuringDelayedSpillKeepsWindowOpen() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h16-15", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16_384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65_536

        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        draft.includeDiagnostics = true
        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting("H16_15_OVERSIZED_" + String(repeating: "D", count: 1600))

        let writeEntered = DispatchSemaphore(value: 0)
        let allowWriteFinish = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            writeEntered.signal()
            _ = allowWriteFinish.wait(timeout: .now() + 5.0)
            try data.write(to: url, options: .atomic)
        }

        win.window?.performClose(nil)
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(win.isSpillSaveInFlightForTesting)

        // Toggle ONLY `Include diagnostics` from parent while spill is in flight (synced via
        // `syncLiveParentDraftIfOpen` since H31-01 isolates the materials window's working draft)!
        draft.includeDiagnostics = false
        draft.diagnosticsEditRevision &+= 1
        FeedbackMaterialWindow.syncLiveParentDraftIfOpen(draft)
        allowWriteFinish.signal()

        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isSpillSaveInFlightForTesting })
        XCTAssertFalse(win.isClosedForTesting, "H16-15: Window MUST stay open when Include diagnostics changed during delayed spill")
    }

    // MARK: - H16-16: App quit waits for active oversized material spill saves

    @MainActor
    func testH16_16_QuitWaitsForActiveMaterialSpillSaveSuccessAndFailure() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h16-16", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16_384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65_536

        let win = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app)))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting("H16_16_SPILL_" + String(repeating: "S", count: 1600))

        let writeEntered = DispatchSemaphore(value: 0)
        let allowWrite = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            writeEntered.signal()
            _ = allowWrite.wait(timeout: .now() + 5.0)
            try data.write(to: url, options: .atomic)
        }

        win.window?.performClose(nil)
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(FeedbackMaterialWindow.hasPendingSpillSaves, "H16-16: Active spill save MUST be visible to termination coordinator")

        var waitOutcome: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(timeout: 3.0) { ok in
            waitOutcome = ok
        }
        allowWrite.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { waitOutcome != nil })
        XCTAssertEqual(waitOutcome, true, "Successful spill save MUST resolve termination waiter with true")

        // Verify failure path reports false to termination waiter!
        let win2 = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app)))
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win2.hasCompletedInitialSpillProbeForTesting })
        win2.setSourceTextForTesting("H16_16_FAIL_" + String(repeating: "F", count: 1600))
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .keepOpen }
        let failEntered = DispatchSemaphore(value: 0)
        let allowFail = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in
            failEntered.signal()
            _ = allowFail.wait(timeout: .now() + 5.0)
            throw CocoaError(.fileWriteNoPermission)
        }
        win2.window?.performClose(nil)
        XCTAssertEqual(failEntered.wait(timeout: .now() + 2.0), .success)
        var failWaitOutcome: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(timeout: 3.0) { ok in
            failWaitOutcome = ok
        }
        allowFail.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { failWaitOutcome != nil })
        XCTAssertEqual(failWaitOutcome, false, "Failed spill save MUST resolve termination waiter with false")
    }

    // MARK: - H16-17: Spill write I/O failure or budget timeout never misdiagnoses 20 MB limit and captures incident

    @MainActor
    func testH16_17_SpillIOErrorAndProbeTimeoutNeverClaim20MBLimit() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h16-17", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16_384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65_536
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        FeedbackMaterialWindow.resourceBudgetProbeTimeoutForTesting = 0.05

        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting("H16_17_SMALL_ACTIVE_" + String(repeating: "X", count: 1500))

        var alertShown = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            alertShown = true
            return .keepOpen
        }

        win.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { alertShown })
        XCTAssertFalse(FeedbackMaterialWindow.lastOversizedCloseDiagnosedSizeLimitForTesting, "H16-17: I/O error MUST NOT diagnose 20 MB size limit")
        XCTAssertEqual(FeedbackMaterialWindow.lastOversizedCloseIncidentForTesting?.stage, "material-spill-save")
    }

    // MARK: - H16-18: Discard Draft removes archived local spill files and frees quota

    @MainActor
    func testH16_18_DiscardDraftRemovesArchivedSpillFilesAndSurfacesDeletionFailure() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("spill-h16-18", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16_384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65_536

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let followUp = FeedbackFollowUpController(file: isolation.rootDirectory.appendingPathComponent("fu-h16-18.json"), session: makeMockSession(), openURL: { _ in true }, defaults: makeIsolatedDefaults(label: "h16-18"))
        let origID = store.trackingIncident.id

        let w1 = FeedbackMaterialWindow(IncidentDraft(store.trackingIncident))
        FeedbackMaterialWindow.registerRetainedForTesting(w1)
        XCTAssertTrue(waitUntil(timeout: 2.0) { w1.hasCompletedInitialSpillProbeForTesting })
        w1.setSourceTextForTesting("H16_18_ABANDONED_" + String(repeating: "Q", count: 1600))
        w1.window?.performClose(nil)
        XCTAssertTrue(waitUntil(timeout: 3.0) { w1.isClosedForTesting })
        let spillURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(origID.uuidString) && $0.pathExtension == "json" })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillURL.path))

        // First test deletion failure: MUST preserve trackingIncident.id and surface error!
        FeedbackMaterialWindow.spillFileRemoverForTesting = { _ in throw CocoaError(.fileWriteNoPermission) }
        var failDone = false
        var failDiscarded: Bool?
        var failedErr: Error?
        store.onDiscardMaterialsFailedForTesting = { failedErr = $0 }
        store.discardCurrentDraft(followUp: followUp) { discarded in
            failDiscarded = discarded
            failDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { failDone })
        XCTAssertEqual(failDiscarded, false)
        XCTAssertNotNil(failedErr)
        XCTAssertEqual(store.trackingIncident.id, origID, "Failed discard MUST keep original incident ID so user can retry")

        // Now allow removal -> file deleted, quota freed, incident reset!
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        var okDone = false
        var okDiscarded: Bool?
        store.discardCurrentDraft(followUp: followUp) { discarded in
            okDiscarded = discarded
            okDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { okDone })
        XCTAssertEqual(okDiscarded, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillURL.path), "H16-18: Archived spill file MUST be deleted on Discard Draft")
        XCTAssertNotEqual(store.trackingIncident.id, origID)
    }

    // MARK: - H16-19: Damaged attachment journal gets deduplicated contextual failure at scan time

    @MainActor
    func testH16_19_DamagedAttachmentJournalRecordsContextualFailureAtScanTimeAndClearsOnRecovery() async throws {
        let incidentID = UUID()
        let file = self.isolation.rootDirectory.appendingPathComponent("fu-h16-19.json")
        var damagedNow = true
        let ctrl = FeedbackFollowUpController(
            file: file,
            session: makeMockSession(),
            openURL: { _ in true },
            defaults: makeIsolatedDefaults(label: "h16-19"),
            attachmentScanProvider: {
                if damagedNow {
                    return FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: [incidentID])
                }
                return FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: [])
            }
        )
        ctrl.reloadAttachmentJobs()
        let sawFailure = await waitUntilAsync(timeout: 2.0) {
            ctrl.scopedFailures[.attachmentDamaged(incidentID)] != nil
        }
        XCTAssertTrue(sawFailure, "H16-19: Damaged attachment scan MUST capture contextual failure immediately")
        let capturedID = ctrl.scopedFailures[.attachmentDamaged(incidentID)]?.incident.id

        // Re-scanning the same damaged folder MUST deduplicate (preserve same incident identity)!
        ctrl.reloadAttachmentJobs()
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(ctrl.scopedFailures[.attachmentDamaged(incidentID)]?.incident.id, capturedID)

        // Fresh scan verifying recovery clears the damaged failure!
        damagedNow = false
        ctrl.reloadAttachmentJobs()
        let cleared = await waitUntilAsync(timeout: 2.0) {
            ctrl.scopedFailures[.attachmentDamaged(incidentID)] == nil
        }
        XCTAssertTrue(cleared, "Damaged attachment failure MUST clear once a fresh scan recovers")
        await ctrl.waitForPersistenceForTesting()
    }

    // MARK: - H16-20: Confirming corrupt discard distinguishes .recoveredValid, .localDiscarded, and .notFound

    func testH16_20_DiscardCorruptLocalJobDistinguishesRecoveredValidDiscardedAndNotFound() async throws {
        let storeDir = self.isolation.rootDirectory.appendingPathComponent("att-h16-20", isDirectory: true)
        FeedbackAttachmentJob.directoryOverride = storeDir
        let coord = FeedbackAttachmentCoordinator()

        // 1. Missing folder -> .notFound
        let missingID = UUID()
        let notFoundOutcome = try await coord.discardCorruptLocalJob(incident: missingID)
        XCTAssertEqual(notFoundOutcome, .notFound)

        // 2. Truly corrupt folder -> .localDiscarded
        let corruptID = UUID()
        let corruptFolder = storeDir.appendingPathComponent(corruptID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: corruptFolder, withIntermediateDirectories: true)
        try Data("{not-valid-json".utf8).write(to: corruptFolder.appendingPathComponent("job.json"))
        let discardedOutcome = try await coord.discardCorruptLocalJob(incident: corruptID)
        XCTAssertEqual(discardedOutcome, .localDiscarded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptFolder.path))

        // 3. Valid readable record recovered before confirmation -> .recoveredValid (and folder preserved!)
        let validZip = self.isolation.rootDirectory.appendingPathComponent("h16-20-valid.zip")
        try Data("PK\u{03}\u{04}valid".utf8).write(to: validZip)
        let validIncident = ErrorIncident(kind: .renderer, source: .app)
        let validDraft = IncidentDraft(validIncident)
        validDraft.notes = "repro"
        validDraft.includeDocument = true
        validDraft.materialContext = FeedbackMaterialContext(document: "# Repro\n", sample: nil, originalURL: nil, provenance: "document", mode: "document")
        _ = try FeedbackAttachmentJob.prepare(validDraft, zip: validZip)
        let validFolder = storeDir.appendingPathComponent(validIncident.id.uuidString, isDirectory: true)
        let recoveredOutcome = try await coord.discardCorruptLocalJob(incident: validIncident.id)
        XCTAssertEqual(recoveredOutcome, .recoveredValid, "H16-20: Recovered valid job MUST return .recoveredValid, NOT .notFound or .localDiscarded")
        XCTAssertTrue(FileManager.default.fileExists(atPath: validFolder.path), "Recovered valid job MUST remain intact on disk")
    }

    // MARK: - H16-21: Rate limit exposes cooldown deadline and Open on GitHub recovery

    @MainActor
    func testH16_21_RateLimitExposesRetryTimeAndOpenOnGitHubRecovery() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        var currentNow = baseDate
        let file = self.isolation.rootDirectory.appendingPathComponent("fu-h16-21.json")
        let ctrl = FeedbackFollowUpController(
            file: file,
            session: makeMockSession(),
            openURL: { _ in true },
            now: { currentNow },
            defaults: makeIsolatedDefaults(label: "h16-21")
        )
        let inc = ErrorIncident(kind: .renderer, source: .app)
        ctrl.register(inc)

        // First link Issue #42 cleanly before simulating 429 on comments fetch.
        let iso = ISO8601DateFormatter()
        R16GitHubURLProtocol.handler = { req in
            if req.url?.path.hasSuffix("/issues/42") == true {
                let row: [String: Any] = [
                    "id": 4200,
                    "number": 42,
                    "title": "Linked Issue",
                    "body": "Incident: \(inc.id.uuidString)",
                    "created_at": iso.string(from: baseDate),
                    "updated_at": iso.string(from: baseDate),
                    "user": ["login": "reporter"],
                ]
                let data = (try? JSONSerialization.data(withJSONObject: row)) ?? Data("{}".utf8)
                return (200, ["Content-Type": "application/json"], data)
            }
            return (429, ["Retry-After": "600"], Data())
        }
        ctrl.link("https://github.com/xykong/flux-markdown/issues/42", incident: inc.id)
        let linkedOK = await waitUntilAsync(timeout: 3.0) {
            ctrl.state.reports.first?.issue?.number == 42
        }
        XCTAssertTrue(linkedOK)

        R16GitHubURLProtocol.handler = { _ in
            (429, ["Retry-After": "600"], Data())
        }
        ctrl.refresh(force: true)
        let sawCooldown = await waitUntilAsync(timeout: 3.0) {
            ctrl.rateLimitedUntil != nil && ctrl.scopedFailures[.replySync] != nil
        }
        XCTAssertTrue(sawCooldown, "H16-21: 429 MUST expose rateLimitedUntil and failure banner")
        XCTAssertEqual(ctrl.scopedFailures[.replySync]?.recoveryTitle, "Open on GitHub", "Linked issue MUST offer Open on GitHub during rate-limit cooldown")

        // Clicking Check Now again during cooldown MUST update status with retry time instead of silently doing nothing!
        var reqCountDuringCooldown = 0
        R16GitHubURLProtocol.handler = { _ in
            reqCountDuringCooldown += 1
            return (200, [:], Data("[]".utf8))
        }
        ctrl.refresh(force: true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(reqCountDuringCooldown, 0, "Blocked cooldown refresh MUST NOT hit network")
        XCTAssertTrue(ctrl.status.contains("GitHub rate limit reached"), "Forced refresh during cooldown MUST display next eligible time")

        // Advance clock past cooldown -> Check Now succeeds and clears cooldown!
        currentNow = baseDate.addingTimeInterval(605)
        ctrl.refresh(force: true)
        let recovered = await waitUntilAsync(timeout: 3.0) {
            ctrl.rateLimitedUntil == nil && reqCountDuringCooldown > 0
        }
        XCTAssertTrue(recovered, "After cooldown expires, forced Check Now MUST resume network requests")
        await ctrl.waitForPersistenceForTesting()
    }

    // MARK: - H16-22: Successful normal history save clears stale failure status

    @MainActor
    func testH16_22_SuccessfulRecoveryClearsOperationSpecificFailureStatus() async throws {
        R16GitHubURLProtocol.handler = { _ in (200, ["Content-Type": "application/json"], Data("[]".utf8)) }
        let dir = self.isolation.rootDirectory.appendingPathComponent("fu-h16-22-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("history.json")

        let defaults = makeIsolatedDefaults(label: "h16-22")
        defaults.set(false, forKey: "feedback.followReplies")
        let ctrl = FeedbackFollowUpController(
            file: file,
            session: makeMockSession(),
            openURL: { _ in true },
            defaults: defaults
        )
        // Wait for clean initial load so `historyUnavailable == false` and saves are enabled.
        let loaded = await waitUntilAsync(timeout: 2.0) { !ctrl.isLoadingInitialHistory }
        XCTAssertTrue(loaded)
        await ctrl.waitForPersistenceForTesting()

        // Make parent directory read-only so `persistAsync()` fails and records `.historySave` + status!
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        ctrl.untrack(UUID())
        let sawSaveFailure = await waitUntilAsync(timeout: 2.0) {
            ctrl.scopedFailures[.historySave] != nil && !ctrl.status.isEmpty
        }
        XCTAssertTrue(sawSaveFailure, "Expected .historySave failure when history directory is read-only")

        // Restore write permissions so subsequent normal history save succeeds -> MUST clear BOTH failure AND stale status!
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        ctrl.untrack(UUID())
        let cleared = await waitUntilAsync(timeout: 2.0) {
            ctrl.scopedFailures[.historySave] == nil && ctrl.status.isEmpty
        }
        XCTAssertTrue(cleared, "H16-22: Normal successful history save MUST clear prior .historySave failure status text; status=\(ctrl.status)")
        await ctrl.waitForPersistenceForTesting()
    }

    // MARK: - H16-23: Expanded usage disclosure describes random daily counter ID & update sequence matching schema

    func testH16_23_TelemetryDisclosureDescribesDailyCounterIDAndSequenceAcrossAllSixLocales() throws {
        // Confirm encoded daily counter schema includes bucket_id and sequence
        let encoder = JSONEncoder()
        let samplePayload = UsageSnapshot(
            bucket_id: UUID().uuidString.lowercased(),
            day: "2026-12-23",
            app_version: "1.66.0",
            os_version: "15.0",
            source: "app",
            sequence: 2,
            active_seconds: 10,
            documents_viewed: 1
        )
        let jsonStr = try XCTUnwrap(String(data: try encoder.encode(samplePayload), encoding: .utf8))
        XCTAssertTrue(jsonStr.contains("\"bucket_id\""))
        XCTAssertTrue(jsonStr.contains("\"sequence\""))

        let key = "Included fields: random installation UUID (reset when turned off and back on), app version, macOS version, CPU architecture, timezone, upload timestamp, daily active seconds and view counts by source (app or Quick Look) with a random daily counter ID and update sequence, and one-time first-use lifecycle event metadata (event ID, timestamp, source, identity origin). Document paths, titles, and contents are never collected."
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let expectedTokens: [String: (String, String)] = [
            "en": ("daily counter ID", "update sequence"),
            "zh-Hans": ("每日计数器 ID", "更新序号"),
            "de": ("Zähler-ID", "Aktualisierungssequenz"),
            "fr": ("compteur quotidien", "séquence de mise à jour"),
            "es": ("contador diario", "secuencia de actualización"),
            "ar": ("عدّاد يومي", "تسلسل تحديث"),
        ]
        for (loc, tokens) in expectedTokens {
            for target in ["Sources/Markdown", "Sources/MarkdownPreview"] {
                let path = repoRoot.appendingPathComponent("\(target)/\(loc).lproj/Localizable.strings")
                let dict = try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String])
                let text = try XCTUnwrap(dict[key], "Missing H16-23 disclosure key in \(target)/\(loc)")
                XCTAssertTrue(text.contains(tokens.0), "\(target)/\(loc) missing counter ID token '\(tokens.0)'")
                XCTAssertTrue(text.contains(tokens.1), "\(target)/\(loc) missing sequence token '\(tokens.1)'")
            }
        }
    }

    // MARK: - H16-25: Copy Document Path offers 1 retry then opens selectable-path fallback preserving incident

    func testH16_25_CopyPathRecoveryOffersOneRetryThenLocalSelectableFallback() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("secret-private-doc-h16-25.md")
        var writeAttempts = 0
        DocumentPathCommands.copyWriterForTesting = { _ in
            writeAttempts += 1
            return false
        }
        var capturedIncident: ErrorIncident?
        var capturedTitle: String?
        var retryClosure: (() -> Void)?
        DocumentPathCommands.failurePresenterForTesting = { inc, title, retry in
            capturedIncident = inc
            capturedTitle = title
            retryClosure = retry
        }
        var fallbackIncident: ErrorIncident?
        var fallbackPath: String?
        DocumentPathCommands.selectableFallbackPresenterForTesting = { inc, path in
            fallbackIncident = inc
            fallbackPath = path
        }

        DocumentPathCommands.copyPathWithRecovery(docURL)
        XCTAssertEqual(writeAttempts, 1)
        XCTAssertEqual(capturedTitle, "Try Again")
        XCTAssertNil(fallbackPath)

        // Activate Try Again and let second write fail -> MUST show selectable fallback preserving original incident!
        retryClosure?()
        XCTAssertEqual(writeAttempts, 2)
        XCTAssertEqual(fallbackPath, docURL.path)
        XCTAssertEqual(fallbackIncident?.id, capturedIncident?.id, "H16-25: Fallback MUST preserve original incident identity")
        XCTAssertFalse(fallbackIncident?.report.contains("secret-private-doc-h16-25.md") ?? true, "Document path MUST stay excluded from diagnostics")
    }

    // MARK: - H16-26: Ordinary quit vs confirmed relaunch picks accurate wording and affirmative button

    @MainActor
    func testH16_26_HistoryOnlyTerminationWarningMatchesOrdinaryQuitVsConfirmedRelaunch() throws {
        let delegate = AppDelegate()
        AppDelegate.terminationNeedsFlushOverrideForTesting = (prefs: true, followUp: false, telemetry: false)
        AppDelegate.terminationPrefDetailedFlusherForTesting = { _, cb in
            cb(AppearancePreference.SharedPreferenceFlushResult(preferencesSaved: true, historySaved: false, historyUnreadableOnDisk: true))
        }

        var capturedBody: String?
        var capturedButtons: [String] = []
        AppDelegate.terminationWarningAlertPresenterForTesting = { alert, _ in
            capturedBody = alert.informativeText
            capturedButtons = alert.buttons.map(\.title)
            return .alertFirstButtonReturn
        }

        // 1. Ordinary quit (no pending relaunch) -> "quit now" + "Quit Anyway"!
        AppRelaunchCoordinator.shared.cancelPendingRelaunch()
        _ = delegate.applicationShouldTerminate(NSApp)
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedBody != nil })
        XCTAssertTrue(capturedBody?.contains("quit now") == true, "H16-26: Ordinary quit MUST offer quit wording; got: \(capturedBody ?? "")")
        XCTAssertFalse(capturedBody?.contains("restart now") == true)
        XCTAssertEqual(capturedButtons.last, "Quit Anyway")

        // 2. Pending confirmed relaunch -> "restart now" + "Restart Now"!
        capturedBody = nil
        capturedButtons = []
        AppRelaunchCoordinator.shared.setPendingConfirmedBundleURLForTesting(self.isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app"))
        _ = delegate.applicationShouldTerminate(NSApp)
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedBody != nil })
        XCTAssertTrue(capturedBody?.contains("restart now") == true, "H16-26: Confirmed relaunch MUST offer restart wording; got: \(capturedBody ?? "")")
        XCTAssertEqual(capturedButtons.last, "Restart Now")
    }
}
