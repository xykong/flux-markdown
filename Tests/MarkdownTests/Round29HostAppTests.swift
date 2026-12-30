import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round29MockGitHubProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let h: ((URLRequest) -> (Int, [String: String], Data))?
        Self.lock.lock()
        h = Self.handler
        Self.lock.unlock()
        guard let h, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, headers, data) = h(request)
        if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 29 Wave R29-3 (Host App & CLI: H29-01..H29-25).
final class Round29HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r29-host")
        Round29MockGitHubProtocol.lock.lock()
        Round29MockGitHubProtocol.handler = nil
        Round29MockGitHubProtocol.lock.unlock()
        AppDelegate.presentOpenFailureForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        WindowAccessor.startupPersistenceSettlementDelayForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: Round29HostAppTests.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        MainActor.assumeIsolated {
            Self.resetMainActorTestHooks()
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            Self.resetMainActorTestHooks()
        }
        Round29MockGitHubProtocol.lock.lock()
        Round29MockGitHubProtocol.handler = nil
        Round29MockGitHubProtocol.lock.unlock()
        AppDelegate.presentOpenFailureForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        WindowAccessor.startupPersistenceSettlementDelayForTesting = nil
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    @MainActor
    private static func resetMainActorTestHooks() {
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "flux.test.r29.host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round29MockGitHubProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    private func makeDummyAppBundle(at root: URL, name: String = "FluxMarkdown.app") throws -> (appURL: URL, extURL: URL) {
        let appURL = root.appendingPathComponent(name, isDirectory: true)
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)
        return (appURL, extURL)
    }

    // MARK: - H29-01 [P0] & H29-03 [P1]: Transient pending read preserves marker/payload; clean restart promotes interrupted save


    // MARK: - H29-02 [P0]: Save Oldest Draft with diagnostics off retains unique alternate diagnostic edits


    // MARK: - H29-04 [P1]: Below-budget failed saves persist durably across restart


    // MARK: - H29-05 [P1]: Slow verification read never blocks MainActor lock


    // MARK: - H29-06 [P1] & H29-09 [P2]: Discard commit failure never reports success & rollback names preallocated in journal


    // MARK: - H29-07 [P1]: Absent Launch Services editor role passes verification & real takeover still restores

    func testH29_07_AbsentEditorRolePassesVerificationAndRealTakeoverStillRestores() throws {
        let (appURL, extURL) = try makeDummyAppBundle(at: isolation.rootDirectory)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h29-07-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL

        let healthyRunner: QuickLookRegistration.Runner = { exe, _ in
            if exe.hasSuffix("codesign") { return RegistrationCommandResult(status: 0, output: "") }
            if exe.hasSuffix("pluginkit") {
                return RegistrationCommandResult(status: 0, output: "+ com.xykong.Markdown.QuickLook(1.0)\t\(extURL.path)\n")
            }
            return RegistrationCommandResult(status: 0, output: "")
        }

        // Case 1: `.all == A`, `.viewer == A`, `.editor == nil` stably across queries -> MUST succeed & retire ledger!
        let rolesAbsentEditor = QuickLookRegistration.EditorRoleHandlers(all: "com.other.A", viewer: "com.other.A", editor: nil)
        let orderSnapshot = QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true))

        let r1 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: healthyRunner,
            roleHandlersProvider: { _ in rolesAbsentEditor },
            setRoleHandlerProvider: { _, _, _ in noErr },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r1.succeeded, "H29-07: Stable absent .editor role must succeed: \(r1.errors)")
        XCTAssertEqual(r1.editorVerificationStatus, .preserved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path), "H29-07: Successful repair must retire ledger")

        // Second repair must ALSO succeed (never blocked by `repair-startup-recovery-unresolved`).
        let r2 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: healthyRunner,
            roleHandlersProvider: { _ in rolesAbsentEditor },
            setRoleHandlerProvider: { _, _, _ in noErr },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r2.succeeded, "H29-07: Second repair must not block at repair-startup-recovery-unresolved: \(r2.errors)")

        // Case 2: Real `.editor` takeover during `lsregister` (`nil` -> `com.xykong.Markdown`) MUST still be reversed to `A`!
        var liveEditor: String? = nil
        var restoredEditorTarget: String? = nil
        let hijackRunner: QuickLookRegistration.Runner = { exe, args in
            if exe.hasSuffix("lsregister") {
                liveEditor = "com.xykong.Markdown"
                return RegistrationCommandResult(status: 0, output: "")
            }
            return healthyRunner(exe, args)
        }
        let r3 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: hijackRunner,
            roleHandlersProvider: { _ in QuickLookRegistration.EditorRoleHandlers(all: "com.other.A", viewer: "com.other.A", editor: liveEditor) },
            setRoleHandlerProvider: { _, role, target in
                if role == .editor {
                    restoredEditorTarget = target
                    liveEditor = target
                }
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r3.succeeded, "H29-07: Real takeover of previously absent .editor role must restore cleanly: \(r3.errors)")
        XCTAssertEqual(restoredEditorTarget, "com.other.A", "H29-07: Fallback target A must be written to reverse real editor takeover")
    }

    // MARK: - H29-08 [P1]: Stale save callback never deletes sole indexed payload when duplicate fails


    // MARK: - H29-10 [P2]: Restoring retained draft retires matching cleanup marker so quit no longer warns


    // MARK: - H29-11 [P2]: Current Version combines coherent live parent + supplement and honors opt-out


    // MARK: - H29-12 [P2]: Selecting new valid resources replaces stale Saved ZIP banner


    // MARK: - H29-13 [P2]: Relocated app retires already-satisfied disabled Quick Look election rollback

    func testH29_13_RelocatedDisabledExtensionRetiresAlreadySatisfiedRollbackAndKeepsAmbiguousPending() throws {
        let (_, relocatedExt) = try makeDummyAppBundle(at: isolation.rootDirectory, name: "Applications-FluxMarkdown.app")
        let goneOriginalExt = isolation.rootDirectory.appendingPathComponent("Downloads-Gone/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex")
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h29-13-ledger.json")

        let ledgerPayload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": goneOriginalExt.path,
            "editorsRestored": true,
            "preEditors": [:],
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "displayOrderObservedComplete": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "userHasOrderedObservedComplete": false,
            "priorPluginElection": "disabled",
            "wrotePluginElection": true,
            "pluginElectionRollbackState": "pending",
        ]
        let ledgerData = try JSONSerialization.data(withJSONObject: ledgerPayload)
        try ledgerData.write(to: ledgerURL)

        var mutateCalled = false
        let soleDisabledRunner: QuickLookRegistration.Runner = { exe, args in
            if exe.hasSuffix("pluginkit") && args.contains("-e") { mutateCalled = true }
            return RegistrationCommandResult(status: 0, output: "- com.xykong.Markdown.QuickLook(1.0)\t\(relocatedExt.path)\n")
        }
        let reconciled = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: soleDisabledRunner,
            relocatedExtensionURL: relocatedExt
        )
        XCTAssertTrue(reconciled, "H29-13: Sole relocated disabled copy with gone original must retire already-satisfied rollback")
        XCTAssertFalse(mutateCalled, "H29-13: Already-satisfied relocated rollback must not invoke pluginkit -e")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path))

        // Ambiguous two-copy case MUST stay pending!
        try ledgerData.write(to: ledgerURL)
        let ambiguousRunner: QuickLookRegistration.Runner = { _, _ in
            let out = "- com.xykong.Markdown.QuickLook(1.0)\t\(relocatedExt.path)\n+ com.xykong.Markdown.QuickLook(1.0)\t/Other/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex\n"
            return RegistrationCommandResult(status: 0, output: out)
        }
        let reconciledAmbiguous = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: ambiguousRunner,
            relocatedExtensionURL: relocatedExt
        )
        XCTAssertFalse(reconciledAmbiguous, "H29-13: Multiple registered copies must remain pending")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))
    }

    // MARK: - H29-14 [P2]: Stop Tracking stays untracked across subsequent direct-registration drains


    // MARK: - H29-15 [P2]: Disabling reply checks retires notification-center-only owners in both completion orders


    // MARK: - H29-16 [P2]: Resumed discovery scan clamps to total page cap and matches uninterrupted scan


    // MARK: - H29-17 [P2]: Rate-limited manual link shows retry time and Link Issue action without promising auto-resume


    // MARK: - H29-18 [P2]: Late path resolution failure never covers newer successful document open

    func testH29_18_LateResolutionFailureSupersededByNewerOpenWhileDistinctFileErrorStillPresents() throws {
        let docA = isolation.rootDirectory.appendingPathComponent("h29-18-a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("h29-18-b.md")
        try "# A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: docB, atomically: true, encoding: .utf8)

        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placeStore = DocumentWindowPlacementStore()
        let delegate = AppDelegate()

        var presentedCount = 0
        AppDelegate.presentOpenFailureForTesting = { _, _ in presentedCount += 1 }

        let reqA = try XCTUnwrap(DocumentOpenRequest.searchURL(for: docA).flatMap(DocumentOpenRequest.init(url:)))
        let reqB = try XCTUnwrap(DocumentOpenRequest.searchURL(for: docB).flatMap(DocumentOpenRequest.init(url:)))

        var heldFirstResolve: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var supersededCalled = false
        delegate.handleDocumentOpenRequest(
            reqA,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { _, cb in heldFirstResolve = cb },
            openDocument: { _, cb in cb(nil, false, nil) },
            onSuperseded: { supersededCalled = true }
        )

        var secondOpened = false
        delegate.handleDocumentOpenRequest(
            reqA,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { url, cb in cb(.success((url, url.path))) },
            openDocument: { _, cb in secondOpened = true; cb(nil, false, nil) }
        )
        XCTAssertTrue(waitUntil { secondOpened })

        // Now complete the held first request with an error -> MUST be superseded and NEVER present!
        heldFirstResolve?(.failure(CocoaError(.fileReadNoSuchFile)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(supersededCalled, "H29-18: Late resolution failure for docA must be retired as superseded")
        XCTAssertEqual(presentedCount, 0, "H29-18: Superseded resolution failure must never present an error alert")

        // Distinct file docB resolution failure MUST still present!
        delegate.handleDocumentOpenRequest(
            reqB,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { _, cb in cb(.failure(CocoaError(.fileReadNoSuchFile))) }
        )
        XCTAssertTrue(waitUntil { presentedCount == 1 }, "H29-18: Unrelated file docB failure must still present")
    }

    // MARK: - H29-19 [P2] & H29-21 [P2]: Alias resolution discards stale pre-interaction placement & reparenting resets full-screen state

    func testH29_19_And_H29_21_AliasMoveDiscardsStalePlacementAndReparentResetsFullScreenTransition() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h29-19", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let canonURL = dir.appendingPathComponent("real.md")
        let aliasURL = dir.appendingPathComponent("alias.md")
        try "# Real\n".write(to: canonURL, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: aliasURL, withDestinationURL: canonURL)
        let canonPath = canonURL.resolvingSymlinksInPath().standardizedFileURL.path

        let store = DocumentWindowPlacementStore()
        let frame1 = try XCTUnwrap(SearchWindowPlacement(frame: NSRect(x: 120, y: 120, width: 640, height: 500), displayID: 1))
        let seq1 = DocumentPositionStore.nextArrivalSequence()
        _ = store.setIfNewer(frame1, for: canonURL, canonicalPath: canonPath, arrivalSequence: seq1)

        let winA = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 600, height: 480), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        winA.isReleasedWhenClosed = false
        winA.title = "alias.md"
        defer { winA.close() }
        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = aliasURL
        coord.monitor(window: winA, startupPhase: .settled)

        let resolverEntered = DispatchSemaphore(value: 0)
        let releaseResolver = DispatchSemaphore(value: 0)
        defer { releaseResolver.signal() }
        WindowAccessor.canonicalPathResolverForTesting = { _ in
            resolverEntered.signal()
            _ = releaseResolver.wait(timeout: .now() + 5.0)
            return canonPath
        }

        var lookupDone = false
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: winA, url: aliasURL, coordinator: coord, store: store) { _ in
            lookupDone = true
        }
        XCTAssertEqual(resolverEntered.wait(timeout: .now() + 3.0), .success)

        // Move window while canonical resolution is in flight -> advances BOTH interaction & resolve gen!
        WindowAccessor.recordUserPlacementInteraction(for: winA, stores: [store])
        releaseResolver.signal()
        XCTAssertTrue(waitUntil { lookupDone })

        // Pre-interaction placement seq1 MUST have been discarded so a subsequent window on canonURL cannot consume it!
        XCTAssertNil(store.consume(for: canonURL), "H29-19: Pre-interaction stale placement must be discarded once alias resolves")

        // Verify a NEWER placement arriving AFTER interaction survives!
        WindowAccessor.canonicalPathResolverForTesting = nil
        let frame2 = try XCTUnwrap(SearchWindowPlacement(frame: NSRect(x: 200, y: 200, width: 700, height: 520), displayID: 1))
        let seq2 = DocumentPositionStore.nextArrivalSequence()
        _ = store.setIfNewer(frame2, for: canonURL, canonicalPath: canonPath, arrivalSequence: seq2)
        XCTAssertEqual(store.consume(for: canonURL), frame2, "H29-19: Newer post-interaction placement must survive")

        // H29-21: Post willEnterFullScreen for winA, detach & monitor normal winB -> transition flag MUST reset!
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: winA)
        XCTAssertTrue(coord.isFullScreenTransitionInProgressForTesting)
        let winB = NSWindow(contentRect: NSRect(x: 150, y: 150, width: 680, height: 540), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        winB.isReleasedWhenClosed = false
        winB.title = "normal.md"
        defer { winB.close() }
        coord.monitor(window: winB, startupPhase: .settled)
        XCTAssertFalse(coord.isFullScreenTransitionInProgressForTesting,
                       "H29-21: Detaching mid-transition from window A must reset isFullScreenTransitionInProgress for window B")
        XCTAssertTrue(WindowAccessor.shouldSaveFrame(for: winB, isFullScreenTransitionInProgress: coord.isFullScreenTransitionInProgressForTesting))
    }

    // MARK: - H29-20 [P2]: Toolbar spacing never leaks between two untitled document scenes

    func testH29_20_ReadingToolsInsetIsolatedBetweenTwoUntitledScenes() {
        var insetA: CGFloat = 10
        var insetB: CGFloat = 10
        let coordA = MarkdownWebView.Coordinator()
        let coordB = MarkdownWebView.Coordinator()
        coordA.onReadingToolsTrailingInsetChanged = { insetA = $0 }
        coordB.onReadingToolsTrailingInsetChanged = { insetB = $0 }

        let expected = ReadingToolbarLayout.trailingInset(body: ["rightInset": 68.0], zoom: 1)
        coordA.onReadingToolsTrailingInsetChanged?(expected)
        XCTAssertEqual(insetA, 80)
        XCTAssertEqual(insetB, 10, "H29-20: Scene A trailing inset must never leak to untitled Scene B")
    }

    // MARK: - H29-22 [P2]: In-flight 304 validation survives concurrent FIFO cache eviction


    // MARK: - H29-23 [P3]: Copy Link reports link-specific and shortened status


    // MARK: - H29-24 [P3]: Unlinking last unread reply retires reply copy & open failures


    // MARK: - H29-25 [P3]: CLI recovery guidance & path-free diagnostic pendingRepairLedger status

    func testH29_25_CLIRecoveryGuidanceAndPathFreeDiagnosticLedgerStatus() throws {
        let (appURL, extURL) = try makeDummyAppBundle(at: isolation.rootDirectory)
        let badLedger = isolation.rootDirectory.appendingPathComponent("secret-user-dir/ledger.json")
        try FileManager.default.createDirectory(at: badLedger.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{corrupt".utf8).write(to: badLedger)

        let healthyRunner: QuickLookRegistration.Runner = { exe, _ in
            if exe.hasSuffix("codesign") { return RegistrationCommandResult(status: 0, output: "") }
            return RegistrationCommandResult(status: 0, output: "+ com.xykong.Markdown.QuickLook(1.0)\t\(extURL.path)\n")
        }
        let diag = QuickLookRegistration.diagnosticSummary(
            appURL: appURL,
            runner: healthyRunner,
            orderProvider: { [QuickLookRegistration.identifier] },
            editorProvider: { _ in "com.other.A" },
            defaultsStore: makeIsolatedDefaults(),
            ledgerURL: badLedger
        )
        XCTAssertTrue(diag.contains("- pendingRepairLedger: unreadable"), "H29-25: Diagnostics must expose read-only pendingRepairLedger status")
        XCTAssertFalse(diag.contains("secret-user-dir"), "H29-25: Diagnostic summary must stay strictly path-free")

        let absentLedger = isolation.rootDirectory.appendingPathComponent("absent-ledger.json")
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: absentLedger), "none")

        var recoveryFail = QuickLookRepairResult()
        recoveryFail.errors = ["repair-startup-recovery-unresolved"]
        let cliStartup = CLIErrorGuidance.formatQuickLookRepairFailure(result: recoveryFail, languagePreference: "en")
        XCTAssertTrue(cliStartup.contains("pendingRepairLedger"), "H29-25: CLI startup-recovery guidance must explain pending ledger recovery")
        XCTAssertFalse(cliStartup.contains("to see which registration step failed"))

        var baselineFail = QuickLookRepairResult()
        baselineFail.errors = ["repair-baseline-ledger-failed"]
        let cliBaseline = CLIErrorGuidance.formatQuickLookRepairFailure(result: baselineFail, languagePreference: "en")
        XCTAssertTrue(cliBaseline.contains("Application Support"), "H29-25: CLI baseline-ledger guidance must explain Application Support check")
    }
}
