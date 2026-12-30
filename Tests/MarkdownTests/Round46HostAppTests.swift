import AppKit
import Foundation
import UserNotifications
import WebKit
import XCTest

final class Round46HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r46-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        resetAllHostHooks()
    }

    override func tearDown() {
        for win in openedMaterialWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedMaterialWindows.removeAll()
        resetAllHostHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllHostHooks() {
        MainActor.assumeIsolated {
            MarkdownWebView.Coordinator.resetDetachedPreservedConflictsForTesting()
            MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = nil
            MarkdownWebView.Coordinator.preservedConflictRevealHandlerForTesting = nil
        }
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.savePreservedConflictHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }


    // MARK: - F-01 (P1): Quit check and detached retry reject a ZIP whose destination failed verification


    // MARK: - F-02 (P1): Two readable versions and a damaged sibling keep report locked until version chosen


    // MARK: - F-03 (P1): Try Again routes through open editor and enumerates all candidates when closed


    // MARK: - F-04 (P1): Delayed verification of an earlier ZIP cannot erase a later save failure


    // MARK: - F-05 (P2): Closing materials window during version conflict stops spinner and reopens cleanly


    // MARK: - F-06 (P2): Background-restored notes-only draft regenerates diagnostics on restore while honoring opt-out & empty edits


    // MARK: - F-07 (P2): Out-of-order report failures preserve newer filename, error, and incident in both lists


    // MARK: - F-08 (P2): Back and Forward commands before first render survive beginDocument() and replay

    @MainActor
    func testF08_BackAndForwardCommandsBeforeFirstRenderSurviveBeginDocumentAndReplay() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f08-nav", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        try "# A".write(to: docA, atomically: true, encoding: .utf8)
        try "# B".write(to: docB, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        // Bind BEFORE rendererReady (DOM not mounted yet, errorRegistry holds pre-render scope UUID).
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: false)

        var replayedDirections: [Int] = []
        coord.readingHistoryNavigatorForTesting = { replayedDirections.append($0) }

        let preRenderScope = coord.errorRegistry.scope.uuidString
        coord.triggerReadingNavigationForTesting(direction: -1)
        XCTAssertTrue(replayedDirections.isEmpty, "F-08: Back command before first render must queue")

        // First render runs beginDocument(), replacing the pre-render scope with a brand-new UUID!
        let firstMountedGen = coord.errorRegistry.beginDocument()
        XCTAssertNotEqual(firstMountedGen, preRenderScope)

        coord.triggerPendingReadingNavigationReplayForTesting(
            in: webView,
            for: docA,
            canonicalPath: docA.path,
            generation: firstMountedGen
        )
        XCTAssertEqual(replayedDirections, [-1], "F-08: Pre-render Back command must replay on first mounted generation")

        // Repeat for Forward (+1) on docB across a delayed renderer handshake with a fresh UUID!
        coord.transitionDocumentURLForTesting(to: docB, in: webView)
        coord.triggerReadingNavigationForTesting(direction: 1)
        XCTAssertEqual(replayedDirections, [-1])
        let secondMountedGen = coord.errorRegistry.beginDocument()
        coord.triggerPendingReadingNavigationReplayForTesting(
            in: webView,
            for: docB,
            canonicalPath: docB.path,
            generation: secondMountedGen
        )
        XCTAssertEqual(replayedDirections, [-1, 1], "F-08: Pre-render Forward command must replay on first mounted generation")

        // Switching files before first commit MUST still invalidate the queued command!
        coord.transitionDocumentURLForTesting(to: docA, in: webView)
        coord.triggerReadingNavigationForTesting(direction: -1)
        coord.transitionDocumentURLForTesting(to: docB, in: webView)
        let thirdGen = coord.errorRegistry.beginDocument()
        coord.triggerPendingReadingNavigationReplayForTesting(
            in: webView,
            for: docB,
            canonicalPath: docB.path,
            generation: thirdGen
        )
        XCTAssertEqual(replayedDirections, [-1, 1], "F-08: File switch before commit must drop queued command")
    }

    // MARK: - F-09 (P2): CLI PDF guidance matches remote, embedded, local, mixed, and legacy image failures

    func testF09_CLIExportGuidanceMatchesImageFailureCategories() {
        let remoteSummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .remote,
            languagePreference: "en"
        )
        XCTAssertTrue(remoteSummary.contains("remote images"), "F-09: Remote guidance missing: \(remoteSummary)")
        XCTAssertTrue(remoteSummary.contains("URLs or network connection"))

        let embeddedSummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .embedded,
            languagePreference: "en"
        )
        XCTAssertTrue(embeddedSummary.contains("embedded images"), "F-09: Embedded guidance missing: \(embeddedSummary)")
        XCTAssertTrue(embeddedSummary.contains("decoded for export"))

        let mixedSummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .mixed,
            languagePreference: "en"
        )
        XCTAssertTrue(mixedSummary.contains("Review the image sources"), "F-09: Mixed guidance missing: \(mixedSummary)")

        let localSummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .local,
            languagePreference: "en"
        )
        XCTAssertTrue(localSummary.contains("local images"), "F-09: Local guidance missing: \(localSummary)")
        XCTAssertTrue(localSummary.contains("referenced files exist"))

        // Legacy status-only response (`imageFailureCategory: nil`) falls back to general `.prepareExport`.
        let legacySummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: nil,
            languagePreference: "en"
        )
        XCTAssertTrue(legacySummary.contains("local images, diagrams, and formulas"))

        // Localized zh-Hans check for remote failure.
        let remoteZH = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .remote,
            languagePreference: "zh-Hans"
        )
        XCTAssertTrue(remoteZH.contains("远程图片"), "F-09: zh-Hans remote guidance missing: \(remoteZH)")
    }

    // MARK: - F-10 (P2): Legacy schema-1 Quick Look ledger retires cleanly when a third party consistently owns all roles

    func testF10_LegacySchema1LedgerRetiresWhenThirdPartyOwnsAllRoles() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f10-ql", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func writeSchema1Ledger(named name: String) throws -> URL {
            let ledger: [String: Any] = [
                "schemaVersion": 1,
                "transactionID": UUID().uuidString,
                "transactionState": "active",
                "editorsRestored": false,
                "preEditors": ["net.daringfireball.markdown": "com.example.EditorA"],
                "wroteDisplayOrder": false,
                "displayOrderIntent": false,
                "wroteUserHasOrdered": false,
                "userHasOrderedIntent": false,
                "wrotePluginElection": false,
            ]
            let url = dir.appendingPathComponent(name)
            try JSONSerialization.data(withJSONObject: ledger).write(to: url)
            return url
        }

        // 1. All 3 roles + flat handler agree on third-party EditorB -> retire WITHOUT overwriting EditorB!
        let urlConsistent = try writeSchema1Ledger(named: "consistent-b.json")
        var writeCount = 0
        let consistentOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: urlConsistent,
            currentEditorProvider: { _ in "com.example.EditorB" },
            setEditorProvider: { _, _ in
                writeCount += 1
                return noErr
            },
            roleHandlersProvider: { _ in
                .init(all: "com.example.EditorB", viewer: "com.example.EditorB", editor: "com.example.EditorB")
            }
        )
        XCTAssertEqual(consistentOutcome, .reconciled, "F-10: Consistent third-party EditorB must retire schema-1 editor obligation")
        XCTAssertEqual(writeCount, 0, "F-10: Must NOT overwrite user's consistent EditorB assignment")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlConsistent.path), "F-10: Reconciled ledger must be retired so Repair Quick Look unblocks")

        // 2. Missing role (`viewer == nil`) stays conservative and does NOT retire!
        let urlMissingRole = try writeSchema1Ledger(named: "missing-role.json")
        let missingRoleOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: urlMissingRole,
            currentEditorProvider: { _ in "com.example.EditorB" },
            setEditorProvider: { _, _ in noErr },
            roleHandlersProvider: { _ in
                .init(all: "com.example.EditorB", viewer: nil, editor: "com.example.EditorB")
            }
        )
        XCTAssertEqual(missingRoleOutcome, .unresolved, "F-10: Missing role must remain conservative")
        XCTAssertTrue(FileManager.default.fileExists(atPath: urlMissingRole.path))

        // 3. Genuine live split (`viewer != editor`) stays conservative!
        let urlSplit = try writeSchema1Ledger(named: "split-roles.json")
        let splitOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: urlSplit,
            currentEditorProvider: { _ in "com.example.EditorB" },
            setEditorProvider: { _, _ in noErr },
            roleHandlersProvider: { _ in
                .init(all: "com.example.EditorB", viewer: "com.example.EditorB", editor: "com.example.EditorC")
            }
        )
        XCTAssertEqual(splitOutcome, .unresolved, "F-10: Split viewer/editor roles must remain conservative")

        // 4. FluxMarkdown still owns all roles -> restores prior EditorA!
        let urlSelf = try writeSchema1Ledger(named: "self-owned.json")
        var currentFlat = "com.xykong.Markdown"
        var restoredTo: String?
        let selfOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: urlSelf,
            currentEditorProvider: { _ in currentFlat },
            setEditorProvider: { _, target in
                restoredTo = target
                currentFlat = target
                return noErr
            },
            roleHandlersProvider: { _ in
                .init(all: currentFlat, viewer: currentFlat, editor: currentFlat)
            }
        )
        XCTAssertEqual(selfOutcome, .reconciled)
        XCTAssertEqual(restoredTo, "com.example.EditorA")
    }

    // MARK: - F-11 (P3): Version picker displays single-line owner notes excerpt for equal-size text-only drafts


    // MARK: - F-12 (P3): Confirmed notification authorization clears prior notification-settings launch failure

}
