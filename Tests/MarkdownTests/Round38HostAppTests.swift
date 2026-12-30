import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 38 Wave R38-3 (Host App & CLI: H-01..H-16).
final class Round38HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r38-host")
        resetHooks()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: AppDelegate.self) }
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
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        WindowAccessor.canonicalPathResolverForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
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
        let suite = "com.xykong.Markdown.test.r38host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }


    // MARK: - H-01 (P0): Quitting after Switch Saved Draft preserves selected version's notes and edited diagnostics


    // MARK: - H-02 (P0): Dead-owner damaged payloads survive two launches with mismatch; absence leaves no phantom


    // MARK: - H-03 (P1): Editor reconciliation rejects unsupported schema / empty-by-filtering baselines and accepts valid shapes

    func testH03_EditorReconciliationRejectsUnsupportedOrEmptyByFilteringBaselineAndAcceptsValidShapes() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h03", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")

        var setterCalls = 0
        let readRoles: (String) -> QuickLookRegistration.EditorRoleHandlers = { _ in
            .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
        }
        let setRoles: (String, LSRolesMask, String) -> OSStatus = { _, _, _ in
            setterCalls += 1
            return noErr
        }

        // 1. Unsupported schemaVersion 99 claiming editorsRestored: true -> MUST FAIL with zero setter calls!
        let badSchema = dir.appendingPathComponent("bad-schema.json")
        try #"{"schemaVersion":99,"editorsRestored":true}"#.write(to: badSchema, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: badSchema,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
        )
        XCTAssertEqual(setterCalls, 0)

        // 2. Unsupported UTI under preEditors -> MUST FAIL with zero setter calls!
        let badUTI = dir.appendingPathComponent("bad-uti.json")
        try #"{"preEditors":{"unsupported.type":"com.example.Editor"}}"#.write(to: badUTI, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: badUTI,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
        )
        XCTAssertEqual(setterCalls, 0)

        // 3. Invalid role name under preEditorRoles -> MUST FAIL with zero setter calls!
        let badRole = dir.appendingPathComponent("bad-role.json")
        try #"{"preEditorRoles":{"public.markdown":{"bogusRole":"com.example.Editor"}}}"#.write(to: badRole, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: badRole,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
        )
        XCTAssertEqual(setterCalls, 0)

        // 4. Valid committed schema-2 ledger -> succeeds with zero setter calls!
        let validCommitted = dir.appendingPathComponent("valid-committed.json")
        try #"{"schemaVersion":2,"transactionID":"tx-1","transactionState":"committed","editorsRestored":true}"#.write(to: validCommitted, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: validCommitted,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .succeeded
        )
        XCTAssertEqual(setterCalls, 0)

        // 5. Valid empty flat snapshot {} -> succeeds with zero setter calls!
        let emptyFlat = dir.appendingPathComponent("empty-flat.json")
        try #"{}"#.write(to: emptyFlat, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: emptyFlat,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .succeeded
        )
        XCTAssertEqual(setterCalls, 0)

        // 6. Valid active flat snapshot requiring readback -> restores and checks post-write readback!
        let activeFlat = dir.appendingPathComponent("active-flat.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: activeFlat, atomically: true, encoding: .utf8)
        var liveHandler = "com.xykong.Markdown"
        let activeResult = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: activeFlat,
            currentEditorProvider: { _ in liveHandler },
            roleHandlersProvider: { _ in .init(all: liveHandler, viewer: liveHandler, editor: liveHandler) },
            setRoleHandlerProvider: { _, _, bundle in
                setterCalls += 1
                liveHandler = bundle
                return noErr
            }
        )
        XCTAssertEqual(activeResult, .succeeded)
        XCTAssertGreaterThan(setterCalls, 0)
        XCTAssertEqual(liveHandler, "com.example.Editor")
    }

    // MARK: - H-04 (P1): Reconciliation CLI errors have dedicated mode, localized usage, and safe stages in all 6 languages

    func testH04_ReconciliationErrorsUseDedicatedModeLocalizedUsageAndSafeStagesAcrossAllSixLanguages() {
        // Missing operand and inline operand both assign mode "--reconcile-editor-state" (NEVER "--repair-quicklook"!).
        for args in [
            ["FluxMarkdown", "--reconcile-editor-state"],
            ["FluxMarkdown", "--reconcile-editor-state=/tmp/secret-user-path.json"]
        ] {
            let parsed = CLIArgumentRouter.parse(args)
            guard case .invalid(let msg, let mode) = parsed else {
                return XCTFail("Expected .invalid for \(args)")
            }
            XCTAssertEqual(mode, "--reconcile-editor-state")
            XCTAssertEqual(msg, "Usage: FluxMarkdown --reconcile-editor-state <path>")

            for lang in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
                let text = CLIErrorGuidance.formatInvalidInvocation(message: msg, mode: mode, languagePreference: lang)
                XCTAssertTrue(text.contains("Stage: reconcile-validate-arguments"), "H-04 (\(lang)): must emit reconcile-validate-arguments")
                XCTAssertTrue(text.contains("--reconcile-editor-state"), "H-04 (\(lang)): must direct retries to --reconcile-editor-state")
                XCTAssertFalse(text.contains("--repair-quicklook"), "H-04 (\(lang)): must NEVER suggest --repair-quicklook")
                XCTAssertFalse(text.contains("secret-user-path"), "H-04 (\(lang)): must never echo private path")
                XCTAssertTrue(text.contains("https://github.com/xykong/flux-markdown/issues/new"), "H-04 (\(lang)): must include contextual report URL")
            }
        }

        // Safe failure stages for lock, read, and restore across all 6 languages.
        for (stage, reason) in [
            ("reconcile-lock-busy", IncidentReason.operationFailed),
            ("reconcile-read-baseline", IncidentReason.invalidInput),
            ("reconcile-restore-failed", IncidentReason.operationFailed),
        ] {
            for lang in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
                let text = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: stage, reason: reason, languagePreference: lang)
                XCTAssertTrue(text.contains("Stage: \(stage)"), "H-04 (\(lang)): expected stage \(stage)")
                XCTAssertTrue(text.contains("--reconcile-editor-state"))
                XCTAssertFalse(text.contains("--repair-quicklook"))
                XCTAssertTrue(text.contains("https://github.com/xykong/flux-markdown/issues/new"))
            }
        }
    }

    // MARK: - H-05 (P1): Failed-save inventory failure captures path-free incident, distinct guidance, reveal & report actions


    // MARK: - H-06 (P1): Notes-only close-time spill failure offers Save Report respecting opted-out diagnostics


    // MARK: - H-07 (P2): Retrying a cancelled quit reuses verified backing and handles parent edit & external conflict


    // MARK: - H-08 (P2): Retry Loading Saved Reports updates corruption status on visible rows immediately


    // MARK: - H-09 (P2): Delayed canonical lookup from symlink target A never delivers A to retargeted B

    @MainActor
    func testH09_DelayedCanonicalLookupFromSymlinkTargetANeverDeliversAToRetargetedB() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h09", isDirectory: true)
        let dirA = dir.appendingPathComponent("targetA", isDirectory: true)
        let dirB = dir.appendingPathComponent("targetB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let realA = dirA.appendingPathComponent("data.tsv")
        let realB = dirB.appendingPathComponent("data.tsv")
        try "col1\tcol2\nA1\tA2\n".write(to: realA, atomically: true, encoding: .utf8)
        try "col1\tcol2\nB1\tB2\n".write(to: realB, atomically: true, encoding: .utf8)

        let linkDir = dir.appendingPathComponent("current")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: dirA)
        let linkFile = linkDir.appendingPathComponent("data.tsv")

        let canonA = realA.resolvingSymlinksInPath().path
        let canonB = realB.resolvingSymlinksInPath().path
        ReadingJourneyStore.shared.save(.init(id: "", hash: "", index: 0, top: 0, scrollY: 111, zoom: 1.2), for: realA, canonicalPath: canonA)
        ReadingJourneyStore.shared.save(.init(id: "", hash: "", index: 0, top: 0, scrollY: 777, zoom: 1.5), for: realB, canonicalPath: canonB)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator()
        coord.tsvCanonicalGraceSecondsForTesting = 0.02

        let lock = NSLock()
        var resolverCalls = 0
        var releaseA = DispatchSemaphore(value: 0)
        var enteredA = false
        defer { releaseA.signal() }
        coord.canonicalPathResolverForTesting = { _ in
            let callIndex: Int = lock.withLock {
                resolverCalls += 1
                return resolverCalls
            }
            if callIndex == 1 {
                lock.withLock { enteredA = true }
                _ = releaseA.wait(timeout: .now() + 5.0)
                return canonA
            }
            return canonB
        }

        var boundDocIDs: [String] = []
        coord.bindReadingIdentityEvaluatorForTesting = { docID, _, _ in
            boundDocIDs.append(docID)
        }

        coord.bindForTesting(webView: webView, fileURL: linkFile, rendererReady: true)
        coord.triggerRenderForTesting(content: "col1\tcol2\nA1\tA2\n", in: webView, fileURL: linkFile)
        XCTAssertTrue(waitUntil { lock.withLock { enteredA } && coord.isDOMMountedForTesting })

        // Seed initial revision for A so the retargeted reload sees a revision change, then retarget symlink A -> B!
        var initReloadDone = false
        coord.triggerReloadFromDiskForTesting(url: linkFile, force: true, isReconciliation: true) { _ in initReloadDone = true }
        XCTAssertTrue(waitUntil { initReloadDone })

        try FileManager.default.removeItem(at: linkDir)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: dirB)

        var reloadBDone = false
        coord.triggerReloadFromDiskForTesting(url: linkFile, force: true) { _ in reloadBDone = true }
        XCTAssertTrue(waitUntil { reloadBDone })

        // Release stale A resolver AFTER B!
        releaseA.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let docIDA = ReadingJourneyStore.documentID(canonicalPath: canonA)
        let docIDB = ReadingJourneyStore.documentID(canonicalPath: canonB)
        XCTAssertFalse(boundDocIDs.contains(docIDA), "H-09: Stale target A must NEVER be bound after retargeting to B")
        XCTAssertTrue(coord.currentCanonicalFilePathForTesting == canonB || boundDocIDs.contains(docIDB), "H-09: Target B must be bound")
        _ = releaseA
    }

    // MARK: - H-10 (P2): Initial matching disk reconciliation retains pending canonical reading restore

    @MainActor
    func testH10_InitialMatchingDiskReconciliationRetainsPendingCanonicalReadingRestore() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h10", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tsv = dir.appendingPathComponent("table.tsv")
        let body = "a\tb\n1\t2\n"
        try body.write(to: tsv, atomically: true, encoding: .utf8)

        let canon = tsv.resolvingSymlinksInPath().path
        ReadingJourneyStore.shared.save(.init(id: "", hash: "", index: 0, top: 0, scrollY: 333, zoom: 1.25), for: tsv, canonicalPath: canon)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator()
        coord.tsvCanonicalGraceSecondsForTesting = 0.02

        let lock = NSLock()
        var resolverEntered = false
        let releaseResolver = DispatchSemaphore(value: 0)
        defer { releaseResolver.signal() }
        coord.canonicalPathResolverForTesting = { _ in
            lock.withLock { resolverEntered = true }
            _ = releaseResolver.wait(timeout: .now() + 5.0)
            return canon
        }

        var boundDocIDs: [String] = []
        coord.bindReadingIdentityEvaluatorForTesting = { docID, _, _ in
            boundDocIDs.append(docID)
        }

        coord.bindForTesting(webView: webView, fileURL: tsv, rendererReady: true)
        coord.triggerRenderForTesting(content: body, in: webView, fileURL: tsv)
        XCTAssertTrue(waitUntil { lock.withLock { resolverEntered } && coord.isDOMMountedForTesting })

        // Finish matching initial disk reconciliation (previousKnownRev == nil) BEFORE resolver returns!
        var reconDone = false
        coord.triggerReloadFromDiskForTesting(url: tsv, force: true, isReconciliation: true) { _ in reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })

        // Now release resolver -> current document canonical identity MUST bind and restore!
        releaseResolver.signal()
        let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: canon)
        XCTAssertTrue(waitUntil(timeout: 3.0) { boundDocIDs.contains(expectedDocID) }, "H-10: Pending canonical reading restore must survive initial matching disk reconciliation")
        XCTAssertEqual(boundDocIDs.filter { $0 == expectedDocID }.count, 1)
    }

    // MARK: - H-11 (P2): Authoritative direct path invalidates stale async lookup and preserves deferred placement

    @MainActor
    func testH11_AuthoritativeDirectPathInvalidatesStaleAsyncWindowLookupAndPreservesDeferredPlacement() {
        let store = DocumentWindowPlacementStore()
        let pURL = isolation.rootDirectory.appendingPathComponent("link.md")
        let canonA = isolation.rootDirectory.appendingPathComponent("realA.md").path
        let canonB = isolation.rootDirectory.appendingPathComponent("realB.md").path

        let win = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        openedWindows.append(win)

        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = pURL
        coord.monitor(window: win, startupPhase: .applyingDefault, ownedFrameVersion: nil)

        // Queue a placement for B and pause A's async lookup.
        let placementB = SearchWindowPlacement(
            frame: NSRect(x: 200, y: 200, width: 700, height: 500),
            displayID: 1
        )!
        store.set(placementB, for: pURL, canonicalPath: canonB)

        let lock = NSLock()
        var enteredA = false
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }
        WindowAccessor.canonicalPathResolverForTesting = { _ in
            lock.withLock { enteredA = true }
            _ = releaseA.wait(timeout: .now() + 5.0)
            return canonA
        }

        var lookupACompleted = false
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(
            for: win,
            url: pURL,
            coordinator: coord,
            store: store
        ) { _ in
            lookupACompleted = true
        }
        XCTAssertTrue(waitUntil { lock.withLock { enteredA } })

        // Authoritative direct path B arrives while window is in simulated full screen -> caches B and defers B's placement!
        _ = WindowAccessor.applyPendingSearchPlacement(
            to: win,
            for: pURL,
            canonicalPath: canonB,
            store: store,
            ownerID: coord.attachmentID,
            fullScreenContextProvider: { _ in true }
        )
        XCTAssertEqual(WindowAccessor.cachedCanonicalPathForTesting(for: win, url: pURL), canonB)
        XCTAssertEqual(WindowAccessor.deferredSearchPlacementCanonicalPathForTesting(for: win), canonB)

        // Release delayed A lookup -> MUST NOT overwrite cache with A or discard B's deferred placement!
        releaseA.signal()
        XCTAssertTrue(waitUntil { lookupACompleted })
        XCTAssertEqual(WindowAccessor.cachedCanonicalPathForTesting(for: win, url: pURL), canonB, "H-11: Cache must remain B")
        XCTAssertEqual(WindowAccessor.deferredSearchPlacementCanonicalPathForTesting(for: win), canonB, "H-11: Deferred placement B must survive delayed A lookup")

        // Leaving simulated full screen consumes B's placement exactly once!
        let screens = [SearchWindowPlacement.Screen(id: 1, visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900))]
        let applied = WindowAccessor.applyPendingSearchPlacement(
            to: win,
            for: pURL,
            canonicalPath: nil,
            store: store,
            ownerID: coord.attachmentID,
            fullScreenContextProvider: { _ in false },
            screensProvider: { screens }
        )
        XCTAssertNotNil(applied, "H-11: Placement B must be applied after leaving full screen")
        XCTAssertNil(store.peekID(for: pURL, canonicalPath: canonB, allowBlockingResolve: false), "H-11: Placement B must be consumed once")
        coord.stopMonitoring()
    }

    // MARK: - H-12 (P2): Attachment Review rejects draft superseded by intervening successful refresh


    // MARK: - H-13 (P2): Relaunch gates both deferred & immediate branches on standard UserDefaults synchronization

    @MainActor
    func testH13_RelaunchAbortsIntoRecoveryWhenStandardDefaultsSynchronizeFailsInBothModes() {
        for deferred in [false, true] {
            var standardSyncOK = false
            var launchCalls = 0
            var terminateCalls = 0
            var failureStages: [String] = []
            var retryClosure: (() -> Void)?

            let coord = AppRelaunchCoordinator(
                flushPreferencesDetailed: { cb in
                    cb(.init(preferencesSaved: true, historySaved: true, historyUnreadableOnDisk: false))
                },
                launchReplacement: { _, done in
                    launchCalls += 1
                    done(true, nil)
                },
                terminateApp: {
                    terminateCalls += 1
                },
                presentFailure: { incident, _, retry in
                    failureStages.append(incident.stage ?? "")
                    retryClosure = retry
                },
                deferLaunchUntilTerminationConfirmed: deferred,
                synchronizeStandardDefaults: { standardSyncOK }
            )

            coord.requestRelaunch()
            XCTAssertTrue(waitUntil { !failureStages.isEmpty })
            XCTAssertEqual(failureStages, ["preference-save"], "H-13 (deferred=\(deferred)): must route false standard sync to preference-save failure")
            XCTAssertEqual(launchCalls, 0)
            XCTAssertEqual(terminateCalls, 0)
            XCTAssertFalse(coord.isRelaunching)
            XCTAssertFalse(coord.hasPendingConfirmedRelaunch)

            // Recover standard sync and invoke retry -> succeeds once!
            standardSyncOK = true
            retryClosure?()
            if deferred {
                XCTAssertTrue(waitUntil { terminateCalls == 1 && coord.hasPendingConfirmedRelaunch })
                XCTAssertEqual(launchCalls, 0)
            } else {
                XCTAssertTrue(waitUntil { launchCalls == 1 && terminateCalls == 1 })
            }
        }
    }

    // MARK: - H-14 (P2): Editor reconciliation bounds slow/growing baseline reads under global lock

    func testH14_EditorReconciliationUsesBoundedLedgerReaderUnderLockForStalledOrGrowingFile() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h14", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")

        let baseline = dir.appendingPathComponent("baseline.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: baseline, atomically: true, encoding: .utf8)

        // 1. Stalled reader bounded by shortened deadline releases lock cleanly!
        let releaseSlow = DispatchSemaphore(value: 0)
        defer { releaseSlow.signal() }
        QuickLookRegistration.ledgerReadTimeoutForTesting = 0.08
        QuickLookRegistration.ledgerFileReaderForTesting = { _, _ in
            _ = releaseSlow.wait(timeout: .now() + 5.0)
            return .data(Data(#"{"public.markdown":"com.example.Editor"}"#.utf8))
        }
        var roleWrites = 0
        let start = ProcessInfo.processInfo.systemUptime
        let outcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baseline,
            setRoleHandlerProvider: { _, _, _ in roleWrites += 1; return noErr }
        )
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertEqual(outcome, .failed(stage: "reconcile-read-baseline", reason: .operationFailed))
        XCTAssertEqual(roleWrites, 0)
        XCTAssertLessThan(elapsed, 2.0, "H-14: Stalled baseline read must time out boundedly")
        releaseSlow.signal()

        // 2. Second operation can immediately acquire global lock and succeed cleanly!
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        let validCommitted = dir.appendingPathComponent("committed.json")
        try #"{"schemaVersion":2,"transactionID":"tx-h14","transactionState":"committed","editorsRestored":true}"#.write(to: validCommitted, atomically: true, encoding: .utf8)
        XCTAssertEqual(QuickLookRegistration.reconcileEditorBaselineDetailed(from: validCommitted), .succeeded)

        // 3. Oversized file exceeding maxLedgerBytes (256 KiB) fails closed without role writes!
        let oversized = dir.appendingPathComponent("oversized.json")
        let hugePayload = Data(repeating: 0x20, count: QuickLookRegistration.maxLedgerBytes + 1024)
        try hugePayload.write(to: oversized)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: oversized,
                setRoleHandlerProvider: { _, _, _ in roleWrites += 1; return noErr }
            ),
            .failed(stage: "reconcile-read-baseline", reason: .operationFailed)
        )
        XCTAssertEqual(roleWrites, 0)
    }

    // MARK: - H-15 (P2): Reopened Settings retains original contextual reporting incident for failed usage preference write

    @MainActor
    func testH15_ReopenedSettingsRetainsContextualReportingIncidentForFailedUsagePreferenceWrite() throws {
        let coordinator = UsageTelemetryWriteCoordinator()
        var writeCalls = 0
        var shouldSave = false
        var alertIncidentID: UUID?

        let controller1 = UsageTelemetrySettingController(
            telemetry: .shared,
            initialLoadState: .resolved(.disabled),
            writeCoordinator: coordinator,
            readAvailability: { cb in cb(.disabled) },
            writeEnabled: { _, cb in
                writeCalls += 1
                cb(shouldSave)
            },
            presentFailure: { _, _ in
                alertIncidentID = coordinator.failedWrite(for: .shared)?.incident.id
            }
        )

        // Fail preference write on controller1.
        controller1.applyEnabled(true)
        XCTAssertTrue(waitUntil { alertIncidentID != nil && controller1.lastFailedWrite != nil })
        let originalIncidentID = try XCTUnwrap(alertIncidentID)
        XCTAssertEqual(controller1.lastFailedWrite?.incident.stage, "usage-enable")
        XCTAssertEqual(writeCalls, 1)

        // Recreate Settings controller (simulating closing & reopening Settings window!).
        let controller2 = UsageTelemetrySettingController(
            telemetry: .shared,
            initialLoadState: .resolved(.disabled),
            writeCoordinator: coordinator,
            readAvailability: { cb in cb(.disabled) },
            writeEnabled: { _, cb in
                writeCalls += 1
                cb(shouldSave)
            },
            presentFailure: { _, _ in }
        )

        var reportedDraft: IncidentDraft?
        controller2.failedWriteReportHandlerForTesting = { d, _ in reportedDraft = d }
        controller2.reportFailedWrite(review: false)

        let reported = try XCTUnwrap(reportedDraft)
        XCTAssertEqual(reported.incident.id, originalIncidentID, "H-15: Reopened Settings must report the exact original incident")
        XCTAssertEqual(reported.incident.stage, "usage-enable")
        XCTAssertEqual(writeCalls, 1, "H-15: Reporting from inline notice must NOT trigger another preference write")

        // Successful retry clears failed write notice and incident!
        shouldSave = true
        controller2.applyEnabled(true)
        XCTAssertTrue(waitUntil { controller2.lastFailedWrite == nil && coordinator.failedWrite(for: .shared) == nil })
        XCTAssertEqual(writeCalls, 2)
    }

    // MARK: - H-16 (P3): Settled link click targets are pruned while held older same-target clicks stay blocked

    @MainActor
    func testH16_LinkClickTargetBookkeepingPrunesSettledTargetsWhileBlockingDelayedOlderClicks() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h16", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let origin = dir.appendingPathComponent("origin.md")
        try "# Origin\n".write(to: origin, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator()
        coord.bindForTesting(webView: webView, fileURL: origin, rendererReady: true)
        coord.setCanonicalFilePathForTesting(origin.resolvingSymlinksInPath().path)

        let heldTarget = dir.appendingPathComponent("race.md")
        try "# Race\n".write(to: heldTarget, atomically: true, encoding: .utf8)

        var heldFirstOpenCallback: ((Error?) -> Void)?
        var completedUnique = 0
        coord.documentOpenerForTesting = { url, done in
            if url.lastPathComponent == "race.md" && heldFirstOpenCallback == nil {
                heldFirstOpenCallback = done
                return
            }
            completedUnique += 1
            done(nil)
        }

        // Start click 1 on race.md (held in flight), then click 2 on race.md (completes immediately).
        coord.handleLinkClickForTesting(href: "race.md")
        XCTAssertTrue(waitUntil { heldFirstOpenCallback != nil })
        coord.handleLinkClickForTesting(href: "race.md")
        XCTAssertTrue(waitUntil { completedUnique == 1 })

        // Complete 25 unique link targets -> all settled targets must be pruned so only held race.md remains!
        for i in 0..<25 {
            let f = dir.appendingPathComponent("target-\(i).md")
            try "# T\(i)\n".write(to: f, atomically: true, encoding: .utf8)
            coord.handleLinkClickForTesting(href: "target-\(i).md")
        }
        XCTAssertTrue(waitUntil { completedUnique == 26 && coord.retainedLinkClickTargetCountForTesting == 1 }, "H-16: All 25 settled targets must be pruned, leaving only held race.md")

        // Now deliver delayed failure on held click 1 of race.md -> must be ignored (no failure notice!) and prune race.md!
        heldFirstOpenCallback?(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError))
        XCTAssertTrue(waitUntil { coord.retainedLinkClickTargetCountForTesting == 0 })
        let notices = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertTrue(notices.isEmpty, "H-16: Delayed older click 1 failure must NOT surface after newer click 2 succeeded")
    }
}
