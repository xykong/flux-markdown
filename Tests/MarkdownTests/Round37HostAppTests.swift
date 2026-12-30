import AppKit
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 37 Wave R37-3 (Host App & CLI: H-01..H-20).
final class Round37HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r37-host")
        resetHooks()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: AppDelegate.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        resetHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetHooks() {
        MainActor.assumeIsolated {
            QuickLookRepairController.shared.repairRunnerForTesting = nil
            QuickLookRepairController.shared.startupReconcilerForTesting = nil
            QuickLookRepairController.shared.startupReconcilerDetailedForTesting = nil
        }
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        DocumentOpenSupport.resolverForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.test.r37host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedPreferences() -> (AppearancePreference, SharedPreferenceStore, URL) {
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let prefs = AppearancePreference(sharedStore: store, localStore: makeIsolatedDefaults(), migrateFromAppGroup: false)
        return (prefs, store, plistURL)
    }


    // MARK: - H-01 (P1): Quit never evicts a draft it just saved via preservedStates redundancy under tight quota


    // MARK: - H-02 (P1): Missing scan revision marks scan incomplete and blocks Discard of replacement draft


    // MARK: - H-03 (P1): Keep Both preserves parent opt-out made while disk files were unreadable (file + ZIP)


    // MARK: - H-04 (P2): Cancelled quit remembers verified standalone backing and reuses/replaces it cleanly


    // MARK: - H-05 (P2): Keep Both delivers resolved notes & diagnostics choice back to parent store


    // MARK: - H-06 (P2): Switching reports mid-recovery hydrates the archived draft instead of dropping fields


    // MARK: - H-07 (P2): Unrelated failed-save spill persists pending retirement tombstones


    // MARK: - H-08 (P2): Second instance metadata publish respects disk retirement generation


    // MARK: - H-09 (P2): Failed archive save after relaunch offers direct Restore Saved Materials without dismissing row


    // MARK: - H-10 (P2): Save Oldest Draft for notes-only recovered draft cleans up disk spill


    // MARK: - H-11 (P2): Discard mismatch sets requiresRescan and rescan refreshes inventory


    // MARK: - H-12 (P2): Failed document read classifies off-main without blocking UI on DocumentOpenSupport


    // MARK: - H-13 (P2): Typing or switching mode cancels active document reads and withdraws queued waiters


    // MARK: - H-14 (P2): Attachment scan reclaims workers after 4 recovered timeouts and coalesces at saturation


    // MARK: - H-15 (P2): Reload refreshes canonical identity after parent symlink retargets

    @MainActor
    func testH15_ReloadAfterParentSymlinkRetargetRefreshesCanonicalIdentity() throws {
        let dirA = isolation.rootDirectory.appendingPathComponent("h15-dirA", isDirectory: true)
        let dirB = isolation.rootDirectory.appendingPathComponent("h15-dirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("notes.md")
        let fileB = dirB.appendingPathComponent("notes.md")
        try "# Doc A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let parentLink = isolation.rootDirectory.appendingPathComponent("h15-current")
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: dirA)
        let logicalURL = parentLink.appendingPathComponent("notes.md")

        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: logicalURL, rendererReady: true)
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(true)) }

        var activeCanonical = fileA.resolvingSymlinksInPath().path
        coord.canonicalPathResolverForTesting = { _ in activeCanonical }
        coord.setCanonicalFilePathForTesting(activeCanonical)

        var readContent = "# Doc A\n"
        var readRev = PrivateFileWriter.lstatRevision(at: fileA)
        coord.fileReadProviderForTesting = { _ in (readContent, readRev, false, false, nil) }

        // Retarget parent symlink from dirA -> dirB and reload the same logical URL!
        try FileManager.default.removeItem(at: parentLink)
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: dirB)
        activeCanonical = fileB.resolvingSymlinksInPath().path
        readContent = "# Doc B\n"
        readRev = PrivateFileWriter.lstatRevision(at: fileB)

        var reloadCompleted = false
        coord.triggerReloadFromDiskForTesting(url: logicalURL, force: true) { _ in
            reloadCompleted = true
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { reloadCompleted })
        XCTAssertNotEqual(coord.committedDOMCanonicalPathForTesting, fileA.resolvingSymlinksInPath().path,
                          "H-15: Reload after parent symlink retarget must clear stale canonical path A")
    }

    // MARK: - H-16 (P2): Position lookups share coalescer and clear waiters on teardown

    @MainActor
    func testH16_PositionLookupsUseCoalescerAndDropStaleRequestsOnTeardown() throws {
        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let urlA = isolation.rootDirectory.appendingPathComponent("h16-a.md")
        let urlB = isolation.rootDirectory.appendingPathComponent("h16-b.md")
        try "# A".write(to: urlA, atomically: true, encoding: .utf8)
        try "# B".write(to: urlB, atomically: true, encoding: .utf8)
        coord.bindForTesting(webView: webView, fileURL: urlA, rendererReady: true)

        // Seed a pending position request for unrelated document B so `hasPendingNavigation` is true!
        DocumentPositionStore.shared.set(.anchor("sec-1"), for: urlB)
        defer { _ = DocumentPositionStore.shared.consume(for: urlB) }

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let lock = NSLock()
        var resolverCalls = 0
        coord.canonicalPathResolverForTesting = { url in
            let first: Bool = lock.withLock {
                resolverCalls += 1
                return resolverCalls == 1
            }
            if first {
                entered.signal()
                _ = release.wait(timeout: .now() + 5.0)
            }
            return url.path
        }

        // Trigger 6 repeated position checks while canonical lookup is stalled!
        for _ in 0..<6 {
            coord.applyPendingPosition(in: webView, for: urlA)
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        XCTAssertLessThanOrEqual(coord.activeCanonicalLookupWorkerCountForTesting, 1)
        XCTAssertLessThanOrEqual(coord.retainedCanonicalLookupWaiterCountForTesting, 1,
                                 "H-16: Repeated stalled position lookups must coalesce to <= 1 waiter")

        coord.teardown(webView: webView)
        XCTAssertEqual(coord.retainedCanonicalLookupWaiterCountForTesting, 0,
                       "H-16: Teardown must remove all retained position canonical-lookup waiters")
        release.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        XCTAssertEqual(lock.withLock { resolverCalls }, 1,
                       "H-16: Stale coalesced position lookups must not execute after teardown")
    }

    // MARK: - H-17 (P2): Malformed v2 ledger without valid absolute expectedExtensionPath refuses rollback

    func testH17_MalformedV2LedgerWithoutValidExpectedExtensionPathRefusesRollback() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h17-malformed-v2.json")
        let otherExtPath = "/Users/example/OtherCopy/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"
        let malformedV2: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-malformed-v2",
            "transactionState": "active",
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": true,
            "pluginElectionRollbackState": "pending",
            "priorPluginElection": "disabled",
            "expectedExtensionPath": 12345 // non-string path!
        ]
        try JSONSerialization.data(withJSONObject: malformedV2).write(to: ledgerURL)

        var mutationCalls = 0
        let runner: QuickLookRegistration.Runner = { _, args in
            if args.contains("-e") { mutationCalls += 1 }
            return RegistrationCommandResult(status: 0, output: "+ com.xykong.Markdown.QuickLook(1.0)\t\(otherExtPath)\n")
        }

        let outcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            runner: runner,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) }
        )
        XCTAssertEqual(outcome, .unresolved,
                       "H-17: Malformed v2 ledger with non-string expectedExtensionPath must be rejected as unresolved")
        XCTAssertEqual(mutationCalls, 0,
                       "H-17: Malformed v2 ledger must NEVER issue pluginkit -e ignore against another copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))
    }

    // MARK: - H-18 (P2): Manual Keep Disabled Setting routes to startup reconciliation + CLI provides explicit path

    @MainActor
    func testH18_ManualKeepDisabledSettingRoutesToExplicitStartupReconciliationAndCLIGivesGuidance() throws {
        var repairCalls = 0
        var startupCalls: [Bool] = []
        var capturedRecovery: (() -> Void)?
        var capturedRecoveryTitle: String?

        ErrorFeedback.alertPresenterForTesting = { _, _, recoveryTitle, recovery in
            capturedRecoveryTitle = recoveryTitle
            capturedRecovery = recovery
        }

        let controller = QuickLookRepairController.shared
        controller.repairRunnerForTesting = {
            repairCalls += 1
            return QuickLookRepairResult(errors: ["repair-startup-recovery-divergent-election"])
        }
        controller.startupReconcilerDetailedForTesting = { acceptDisabled in
            startupCalls.append(acceptDisabled)
            return .reconciled
        }

        // Trigger manual Help -> Repair Quick Look, which hits divergent disabled election.
        controller.show()
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedRecovery != nil })
        XCTAssertEqual(repairCalls, 1)
        XCTAssertEqual(capturedRecoveryTitle, "Keep Disabled Setting")

        // Clicking Keep Disabled Setting MUST route to startup reconciliation with acceptDivergentDisabledElection == true (NOT re-enter show()!).
        capturedRecovery?()
        XCTAssertTrue(waitUntil(timeout: 3.0) { startupCalls.count == 1 })
        XCTAssertEqual(startupCalls, [true],
                       "H-18: Manual Keep Disabled Setting must invoke runStartupReconciliation(acceptDivergentDisabledElection: true)")
        XCTAssertEqual(repairCalls, 1, "H-18: Manual Keep Disabled Setting must NOT re-enter show() in a loop")

        // CLI guidance for repair-startup-recovery-divergent-election must direct users to Keep Disabled Setting or System Settings.
        let cliOutput = CLIErrorGuidance.formatQuickLookRepairFailure(
            result: QuickLookRepairResult(errors: ["repair-startup-recovery-divergent-election"]),
            languagePreference: "en"
        )
        XCTAssertTrue(cliOutput.contains("Keep Disabled Setting"),
                      "H-18: CLI guidance must tell users how to resolve divergent disabled election")
        XCTAssertTrue(cliOutput.contains("System Settings"),
                      "H-18: CLI guidance must mention System Settings alternative")
    }

    // MARK: - H-19 (P3): Byte-exact repair clears snapshotCorrupted quarantine across relaunch


    // MARK: - H-20 (P3): Unrelated missing-heading notice never hides a timed-out Find failure

    @MainActor
    func testH20_UnrelatedMissingHeadingNoticeDoesNotHideTimedOutFindFailure() throws {
        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 320), configuration: WKWebViewConfiguration())
        let mdURL = isolation.rootDirectory.appendingPathComponent("h20.md")
        try "# Intro\n".write(to: mdURL, atomically: true, encoding: .utf8)
        coord.bindForTesting(webView: webView, fileURL: mdURL, rendererReady: true)

        // Display an unrelated missing-heading notice (kind: .search, distinct noticeGroupKey)!
        let missingHeadingIncident = ErrorFeedback.capture(.search, stage: "position-heading-missing")
        let missingNotice = IncidentNotice(
            draft: IncidentDraft(missingHeadingIncident),
            guidance: "Heading not found.",
            recoveryTitle: "Find in Document",
            recovery: {},
            noticeGroupKey: "missing-position-heading"
        )
        webView.addSubview(missingNotice)

        // Invoke Find while Help overlay keeps `showSearchExplicitly` returning `false` and `waitForSearchAvailable` returning `false`!
        coord.showSearchExplicitly(
            in: webView,
            allowOverlayWait: true,
            evaluator: { _, cb in cb(false, nil) },
            waitEvaluator: { _, cb in cb(.success(false)) }
        )

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains {
                $0.failureKind == .search && $0.noticeGroupKey == "document-find"
            }
        }, "H-20: Unrelated missing-heading notice must NOT suppress presenting a Find failure notice")
        XCTAssertTrue(webView.subviews.contains(missingNotice),
                      "H-20: Unrelated missing-heading notice must remain intact")
    }
}
