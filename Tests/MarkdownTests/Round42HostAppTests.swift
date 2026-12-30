import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 42 Wave R42-3 (Host App: F-01..F-17).
final class Round42HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r42-host")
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
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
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
        QuickLookRegistration.inheritedGlobalLockFDForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        ErrorFeedback.materialPresenter = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }


    /// R43 F-16: Route ZIP extraction through the shared bounded subprocess runner.
    private func extractZIPEntryBytes(from zipURL: URL, entry: String) throws -> Data {
        try extractZIPEntryBytesBounded(from: zipURL, entry: entry)
    }

    /// R43 F-27: Verify both raw-byte absence AND valid UTF-8 decoding so a malformed/invalid-UTF-8
    /// prefix before a leaked marker can never falsely pass cleared-history checks.
    private func validateCleanUTF8DiagnosticsBytes(_ data: Data, forbidding marker: String) -> String? {
        if data.range(of: Data(marker.utf8)) != nil {
            return "Raw diagnostics bytes contain forbidden marker '\(marker)'"
        }
        guard let decoded = String(data: data, encoding: .utf8) else {
            return "Diagnostics entry is not valid UTF-8 (\(data.count) bytes)"
        }
        if decoded.contains(marker) {
            return "Decoded diagnostics text contains forbidden marker '\(marker)'"
        }
        return nil
    }

    // MARK: - F-01 (P0): Retrying a failed draft load never overwrites newer local notes/diagnostics with higher disk rev


    // MARK: - F-02 (P1): Missing target generation never blesses shortened or foreign-origin sibling as exact copy


    // MARK: - F-03 (P1): Delayed metadata-only promotion retires superseded generation N so dismissed row never returns


    // MARK: - F-04 (P1): Sparse role-handlers snapshot with only `all` set restores external default when live is self

    func testF04_SparseAllOnlyRoleSnapshotRestoresExternalDefaultAcrossRepairDelayedVerifyAndInterruptedLedger() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f04-ql", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let appexURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: appexURL, withIntermediateDirectories: true)

        let selfID = "com.xykong.Markdown"
        let externalID = "com.example.Editor"
        let thirdPartyViewer = "com.example.DistinctViewer"

        // Live roles all start at self (and stay at self across lsregister).
        var liveAll: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, selfID) })
        var liveViewer: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, selfID) })
        var liveEditor: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, selfID) })

        // Sparse snapshot: ONLY "all" set (omitting "viewer" and "editor", just like captureRoleHandlers omits nil roles).
        var sparseRoles: [String: [String: String]] = [:]
        var flatEditors: [String: String] = [:]
        for uti in QuickLookRegistration.types {
            sparseRoles[uti] = ["all": externalID]
            flatEditors[uti] = externalID
        }
        // Keep one UTI with a distinct live third-party viewer to verify it is still preserved!
        let distinctUTI = "net.daringfireball.markdown"
        liveViewer[distinctUTI] = thirdPartyViewer

        let extID = QuickLookRegistration.identifier
        let mockOrderSnapshot = QuickLookRegistration.OrderPreferencesSnapshot(
            displayOrder: .valid([extID]),
            userHasOrdered: .valid(true)
        )
        let mockPluginKitOutput = "+    \(extID)(1.0)\tUUID\t\(appexURL.path)\n"
        let ledgerURL = dir.appendingPathComponent("ledger.json")

        let res = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: flatEditors,
            explicitEditorRoles: sparseRoles,
            captureEditors: { liveAll },
            currentEditorProvider: { liveAll[$0] },
            setEditorProvider: { uti, handler in
                liveAll[uti] = handler
                liveViewer[uti] = handler
                liveEditor[uti] = handler
                return noErr
            },
            orderSnapshotProvider: { mockOrderSnapshot },
            runner: { cmd, args in
                if cmd.hasSuffix("pluginkit"), args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: mockPluginKitOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { uti in
                QuickLookRegistration.EditorRoleHandlers(all: liveAll[uti], viewer: liveViewer[uti], editor: liveEditor[uti])
            },
            setRoleHandlerProvider: { uti, mask, handler in
                if mask == .all {
                    liveAll[uti] = handler
                    liveViewer[uti] = handler
                    liveEditor[uti] = handler
                } else if mask == .viewer {
                    liveViewer[uti] = handler
                } else if mask == .editor {
                    liveEditor[uti] = handler
                }
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(res.succeeded, "F-04 sparse repair errors: \(res.errors)")
        XCTAssertEqual(res.editorVerificationStatus, QuickLookRepairResult.EditorVerificationStatus.preserved)
        XCTAssertEqual(liveAll["public.markdown"], externalID)
        XCTAssertEqual(liveViewer["public.markdown"], externalID, "F-04: Omitted viewer role must fall back to saved `all` when live is self")
        XCTAssertEqual(liveEditor["public.markdown"], externalID, "F-04: Omitted editor role must fall back to saved `all` when live is self")
        XCTAssertEqual(liveViewer[distinctUTI], thirdPartyViewer, "F-04: Distinct live third-party viewer must still be preserved")
        XCTAssertEqual(liveEditor[distinctUTI], externalID)

        // Explicit self choice in viewer MUST still be preserved when explicitly present in snapshot!
        var explicitSelfRoles = sparseRoles
        explicitSelfRoles["public.markdown"] = ["all": externalID, "viewer": selfID]
        liveAll["public.markdown"] = selfID
        liveViewer["public.markdown"] = selfID
        liveEditor["public.markdown"] = selfID
        let resExplicitSelf = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: flatEditors,
            explicitEditorRoles: explicitSelfRoles,
            captureEditors: { liveAll },
            currentEditorProvider: { liveAll[$0] },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { mockOrderSnapshot },
            runner: { cmd, args in
                if cmd.hasSuffix("pluginkit"), args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: mockPluginKitOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { uti in
                QuickLookRegistration.EditorRoleHandlers(all: liveAll[uti], viewer: liveViewer[uti], editor: liveEditor[uti])
            },
            setRoleHandlerProvider: { uti, mask, handler in
                if mask == .all { liveAll[uti] = handler }
                if mask == .viewer { liveViewer[uti] = handler }
                if mask == .editor { liveEditor[uti] = handler }
                return noErr
            },
            ledgerURL: dir.appendingPathComponent("ledger-explicit-self.json")
        )
        XCTAssertTrue(resExplicitSelf.succeeded, "F-04 explicit self errors: \(resExplicitSelf.errors)")
        XCTAssertEqual(liveViewer["public.markdown"], selfID, "F-04: Explicit self viewer choice must be preserved")
        XCTAssertEqual(liveEditor["public.markdown"], externalID, "F-04: Omitted editor role must still restore saved `all`")
    }

    // MARK: - F-05 (P1): Clearing settings history while draft A is archived strips cleared event from open materials ZIP


    // MARK: - F-06 (P1): Discarding report B never strands archived report A in loading state


    // MARK: - F-07 (P1): Missing recovery spill produces missing-draft failure instead of blank "Previous draft restored."


    // MARK: - F-08 (P1): Parent Try Again has its own watchdog timeout and fences late stalled reads


    // MARK: - F-09 (P1): Cached preference view getters perform zero synchronous disk I/O under stalled storage

    @MainActor
    func testF09_CachedPreferenceViewGettersNeverBlockMainThreadOnStalledPreferenceFile() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        store.set("de", forKey: "uiLanguage")
        store.set("left", forKey: "contentsSide")
        store.set(19.0, forKey: "baseFontSize")
        store.set(15.0, forKey: "finderPaneFontSize")
        store.set("github", forKey: "codeHighlightTheme")
        store.set(false, forKey: "enableMermaid")
        store.set(true, forKey: "showLineNumbers")
        store.set("markdown", forKey: "defaultCopyFormat")
        _ = store.synchronize()

        let suite = "com.xykong.Markdown.test.r42.f09.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)

        let gate = DispatchSemaphore(value: 0)
        var mainDiskReads = 0
        store.diskDataReaderForTesting = { _ in
            if Thread.isMainThread { mainDiskReads += 1 }
            _ = gate.wait(timeout: .now() + 2.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        defer { gate.signal() }

        let t0 = Date()
        XCTAssertEqual(pref.cachedUILanguage, "de")
        XCTAssertEqual(pref.cachedContentsSide, .left)
        XCTAssertEqual(pref.cachedBaseFontSize, 19.0)
        XCTAssertEqual(pref.cachedFinderPaneFontSize, 15.0)
        XCTAssertEqual(pref.cachedCodeHighlightTheme, "github")
        XCTAssertFalse(pref.cachedEnableMermaid)
        XCTAssertTrue(pref.cachedShowLineNumbers)
        XCTAssertEqual(pref.cachedDefaultCopyFormat, .markdown)
        _ = pref.cachedDiagnosticSettings
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.2, "F-09: Cached view getters must complete immediately without disk wait")
        XCTAssertEqual(mainDiskReads, 0, "F-09: Cached view getters must perform zero synchronous disk reads on main")

        // Verify updating preferences asynchronously still reflects immediately in cached getters.
        pref.uiLanguage = "fr"
        pref.baseFontSize = 20.0
        pref.contentsSide = .right
        XCTAssertEqual(pref.cachedUILanguage, "fr")
        XCTAssertEqual(pref.cachedBaseFontSize, 20.0)
        XCTAssertEqual(pref.cachedContentsSide, .right)
    }

    // MARK: - F-10 (P1): Error capture, UpdateRecoveryPanel, and FollowUp failures never block on stalled preference store

    @MainActor
    func testF10_QuitUpdateRelaunchAndFollowUpErrorCapturesUseCachedPreferencesUnderStalledStore() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f10-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        store.set("es", forKey: "uiLanguage")
        _ = store.synchronize()

        let suite = "com.xykong.Markdown.test.r42.f10.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)

        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { pref }
        defer { ErrorFeedback.preferenceProvider = prevProvider }

        let gate = DispatchSemaphore(value: 0)
        var mainDiskReads = 0
        store.diskDataReaderForTesting = { _ in
            if Thread.isMainThread { mainDiskReads += 1 }
            _ = gate.wait(timeout: .now() + 2.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        defer { gate.signal() }

        let t0 = Date()
        // 1) UpdateErrorUserDriver + UpdateRecoveryPanel
        var presentedPanel: UpdateRecoveryPanel?
        let driver = UpdateErrorUserDriver(
            hostBundle: Bundle(for: FeedbackMaterialWindow.self),
            presentRecovery: { panel in
                presentedPanel = panel
                return .alertThirdButtonReturn
            }
        )
        let ack = expectation(description: "updater ack")
        driver.showUpdaterError(NSError(domain: "SparkleTest", code: 7)) {
            ack.fulfill()
        }
        wait(for: [ack], timeout: 1.0)
        XCTAssertNotNil(presentedPanel)
        XCTAssertEqual(presentedPanel?.draftForTesting.incident.kind, .update)

        // 2) Direct UpdateRecoveryPanel default init
        let panelDirect = UpdateRecoveryPanel(draft: IncidentDraft(ErrorFeedback.capture(.update, useCachedPreferences: true)))
        XCTAssertEqual(panelDirect.draftForTesting.incident.kind, .update)

        // 3) AppRelaunchCoordinator failed preference flush capture
        var relaunchIncident: ErrorIncident?
        let coord = AppRelaunchCoordinator(
            flushPreferences: { cb in cb(false) },
            launchReplacement: { _, cb in cb(true, nil) },
            terminateApp: {},
            presentFailure: { inc, _, _ in relaunchIncident = inc },
            presentHistoryWarning: { _, _, _ in },
            deferLaunchUntilTerminationConfirmed: false,
            synchronizeStandardDefaults: { true }
        )
        coord.requestRelaunch()
        XCTAssertTrue(waitUntil(timeout: 1.0) { relaunchIncident != nil })
        XCTAssertEqual(relaunchIncident?.stage, "preference-save")

        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5, "F-10: Recovery captures and panel creation must not block on stalled store")
        XCTAssertEqual(mainDiskReads, 0, "F-10: Must perform zero synchronous preference disk reads on main")
    }

    // MARK: - F-11 (P1): Restart Now runs UserDefaults.standard.synchronize() off-main with bounded timeout at both checkpoints

    @MainActor
    func testF11_RestartNowBoundsStandardDefaultsSyncOffMainAtBothCheckpointsWithoutLateLaunch() {
        // Checkpoint 1: continueRelaunchAfterPreferencesSaved
        let stateLock = NSLock()
        let gate1 = DispatchSemaphore(value: 0)
        var entered1 = false
        var syncOnMain1 = true
        var presented1: ErrorIncident?
        var terminated1 = false
        var launched1 = false

        let coord1 = AppRelaunchCoordinator(
            flushPreferences: { cb in cb(true) },
            launchReplacement: { _, cb in launched1 = true; cb(true, nil) },
            terminateApp: { terminated1 = true },
            presentFailure: { inc, _, _ in presented1 = inc },
            presentHistoryWarning: { _, _, _ in },
            deferLaunchUntilTerminationConfirmed: true,
            synchronizeStandardDefaults: {
                stateLock.lock()
                syncOnMain1 = Thread.isMainThread
                entered1 = true
                stateLock.unlock()
                _ = gate1.wait(timeout: .now() + 2.0)
                return true
            },
            standardDefaultsSyncTimeout: 0.08
        )
        coord1.requestRelaunch()
        XCTAssertTrue(waitUntil(timeout: 1.5) {
            stateLock.lock(); defer { stateLock.unlock() }
            return entered1
        })
        XCTAssertFalse(syncOnMain1, "F-11: Checkpoint 1 standard defaults sync must run off main")
        // Verify main RunLoop stays responsive while sync is blocked and times out cleanly!
        XCTAssertTrue(waitUntil(timeout: 1.5) { presented1 != nil && !coord1.isRelaunching })
        XCTAssertEqual(presented1?.stage, "preference-save")
        XCTAssertFalse(terminated1)
        XCTAssertFalse(launched1)
        // Releasing late sync must NEVER trigger late terminate or replacement launch!
        gate1.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(terminated1)
        XCTAssertFalse(launched1)

        // Checkpoint 2: launchPendingReplacementAfterConfirmedTermination
        let gate2 = DispatchSemaphore(value: 0)
        var entered2 = false
        var syncOnMain2 = true
        var presented2: ErrorIncident?
        var launched2 = false

        let coord2 = AppRelaunchCoordinator(
            flushPreferences: { cb in cb(true) },
            launchReplacement: { _, cb in launched2 = true; cb(true, nil) },
            terminateApp: {},
            presentFailure: { inc, _, _ in presented2 = inc },
            presentHistoryWarning: { _, _, _ in },
            deferLaunchUntilTerminationConfirmed: true,
            synchronizeStandardDefaults: {
                stateLock.lock()
                syncOnMain2 = Thread.isMainThread
                entered2 = true
                stateLock.unlock()
                _ = gate2.wait(timeout: .now() + 2.0)
                return true
            },
            standardDefaultsSyncTimeout: 0.08
        )
        coord2.setPendingConfirmedBundleURLForTesting(Bundle.main.bundleURL)
        let done2 = expectation(description: "checkpoint 2 timeout")
        var completionResult2: Bool?
        coord2.launchPendingReplacementAfterConfirmedTermination { ok in
            completionResult2 = ok
            done2.fulfill()
        }
        XCTAssertTrue(waitUntil(timeout: 1.5) {
            stateLock.lock(); defer { stateLock.unlock() }
            return entered2
        })
        XCTAssertFalse(syncOnMain2, "F-11: Checkpoint 2 standard defaults sync must run off main")
        wait(for: [done2], timeout: 1.5)
        XCTAssertEqual(completionResult2, false)
        XCTAssertNotNil(presented2)
        XCTAssertFalse(launched2)
        // Releasing late sync must NEVER trigger a late replacement launch!
        gate2.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(launched2, "F-11: Late standard defaults sync must never spawn a late replacement")
    }

    // MARK: - F-12 (P1): QuickLookSelfTest runs fixture setup & cleanup off-main with bounded timeout and single callback

    @MainActor
    func testF12_QuickLookSelfTestRunsSetupAndCleanupOffMainWithBoundedTimeoutsAndSingleCallback() {
        // Case 1: Slow createDirectory runs off-main and times out cleanly -> single .setupFailed callback
        let lock = NSLock()
        let tester1 = QuickLookSelfTest()
        tester1.setupTimeoutForTesting = 0.08
        var createEntered = false
        let createRelease = DispatchSemaphore(value: 0)
        var createOnMain = true
        tester1.createDirectoryForTesting = { _ in
            lock.lock()
            createOnMain = Thread.isMainThread
            createEntered = true
            lock.unlock()
            _ = createRelease.wait(timeout: .now() + 2.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        var outcomes1: [QuickLookSelfTest.Outcome] = []
        tester1.startWithOutcome { outcome in
            outcomes1.append(outcome)
        }
        XCTAssertTrue(waitUntil(timeout: 1.5) { lock.lock(); defer { lock.unlock() }; return createEntered })
        XCTAssertFalse(createOnMain, "F-12: Fixture directory creation must run off main")
        XCTAssertTrue(waitUntil(timeout: 1.5) { !outcomes1.isEmpty && !tester1.isRunning })
        createRelease.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(outcomes1, [.setupFailed], "F-12: Setup timeout must deliver exactly one .setupFailed callback")

        // Case 2: Slow writeFixture can be cancelled via user close -> single .cancelled callback
        let tester2 = QuickLookSelfTest()
        tester2.setupTimeoutForTesting = 2.0
        var writeEntered = false
        let writeRelease = DispatchSemaphore(value: 0)
        var writeOnMain = true
        tester2.createDirectoryForTesting = { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        tester2.writeFixtureForTesting = { _, _ in
            lock.lock()
            writeOnMain = Thread.isMainThread
            writeEntered = true
            lock.unlock()
            _ = writeRelease.wait(timeout: .now() + 2.0)
        }
        var outcomes2: [QuickLookSelfTest.Outcome] = []
        tester2.startWithOutcome { outcome in
            outcomes2.append(outcome)
        }
        XCTAssertTrue(waitUntil(timeout: 1.5) { lock.lock(); defer { lock.unlock() }; return writeEntered })
        XCTAssertFalse(writeOnMain, "F-12: Fixture write must run off main")
        tester2.simulateUserWindowCloseForTesting()
        XCTAssertTrue(waitUntil(timeout: 1.5) { !outcomes2.isEmpty && !tester2.isRunning })
        writeRelease.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(outcomes2, [.cancelled], "F-12: Cancel during setup must deliver exactly one .cancelled callback")

        // Case 3: Slow removeDirectory on finish runs off-main under cleanupTimeout -> single .passed callback
        let tester3 = QuickLookSelfTest()
        tester3.cleanupTimeoutForTesting = 0.08
        var removeEntered = false
        let removeRelease = DispatchSemaphore(value: 0)
        var removeOnMain = true
        tester3.defaultsStoreForTesting = isolation.defaults
        tester3.pollRunnerForTesting = { _, _, _, done in done(true) }
        tester3.removeDirectoryForTesting = { url in
            lock.lock()
            removeOnMain = Thread.isMainThread
            removeEntered = true
            lock.unlock()
            _ = removeRelease.wait(timeout: .now() + 2.0)
            try? FileManager.default.removeItem(at: url)
        }
        var outcomes3: [QuickLookSelfTest.Outcome] = []
        tester3.startWithOutcome { outcome in
            outcomes3.append(outcome)
        }
        XCTAssertTrue(waitUntil(timeout: 2.5) { lock.lock(); defer { lock.unlock() }; return removeEntered })
        XCTAssertFalse(removeOnMain, "F-12: Fixture cleanup must run off main")
        XCTAssertTrue(waitUntil(timeout: 1.5) { !outcomes3.isEmpty && !tester3.isRunning })
        removeRelease.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(outcomes3, [.passed], "F-12: Slow cleanup must deliver exactly one .passed callback within cleanup timeout")
    }

    // MARK: - F-13 (P2): Retrying a recovery failure preserves per-incident diagnostics opt-out


    // MARK: - F-14 (P2): saveReportAsyncDetailed refuses partial silent backup while saved draft is still loading


    // MARK: - F-15 (P2): Changing Default Copy Format skips redundant full Source render for Markdown and TSV

    @MainActor
    func testF15_DefaultCopyFormatChangeSkipsFullSourceRenderForMarkdownAndTSVWhileThemeChangeStillRenders() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f15-source", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("doc.md")
        let tsvURL = dir.appendingPathComponent("table.tsv")
        let mdText = "# Hello Source\nLine two\n"
        let tsvText = "a\tb\n1\t2\n"
        try mdText.write(to: mdURL, atomically: true, encoding: .utf8)
        try tsvText.write(to: tsvURL, atomically: true, encoding: .utf8)

        for (fileURL, text, label) in [(mdURL, mdText, "Markdown"), (tsvURL, tsvText, "TSV")] {
            let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
            coord.bindForTesting(webView: webView, fileURL: fileURL, rendererReady: true)
            var renderScripts: [String] = []
            coord.renderJavaScriptEvaluatorForTesting = { script, done in
                renderScripts.append(script)
                done(.success(["status": "completed"]))
            }
            // Initial Source render + commit.
            coord.render(
                webView: webView,
                content: text,
                fileURL: fileURL,
                viewMode: .source,
                appearanceMode: .light,
                baseFontSize: 16,
                enableMermaid: false,
                enableKatex: false,
                enableEmoji: false,
                enableTypst: false,
                codeHighlightTheme: "github",
                collapseBlockquotesByDefault: false,
                showLineNumbers: true,
                showCopyButtons: true
            )
            XCTAssertTrue(waitUntil(timeout: 2.0) { renderScripts.count == 1 && coord.committedDOMGenerationForTesting != nil }, "\(label): initial Source render")
            let scopeBefore = coord.currentScopeForTesting

            // Simulate Settings changing ONLY Default Copy Format (independent setter runs before render()).
            coord.render(
                webView: webView,
                content: text,
                fileURL: fileURL,
                viewMode: .source,
                appearanceMode: .light,
                baseFontSize: 16,
                enableMermaid: false,
                enableKatex: false,
                enableEmoji: false,
                enableTypst: false,
                codeHighlightTheme: "github",
                collapseBlockquotesByDefault: false,
                showLineNumbers: true,
                showCopyButtons: true
            )
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(renderScripts.count, 1, "F-15 (\(label)): Healthy committed Source view must NOT re-invoke renderSource when only independent setter changed")
            XCTAssertEqual(coord.currentScopeForTesting, scopeBefore, "F-15 (\(label)): Export generation / scope must remain stable")

            // Actual Source presentation change (line numbers toggled) MUST still trigger a full Source render!
            coord.render(
                webView: webView,
                content: text,
                fileURL: fileURL,
                viewMode: .source,
                appearanceMode: .light,
                baseFontSize: 16,
                enableMermaid: false,
                enableKatex: false,
                enableEmoji: false,
                enableTypst: false,
                codeHighlightTheme: "github",
                collapseBlockquotesByDefault: false,
                showLineNumbers: false,
                showCopyButtons: true
            )
            XCTAssertTrue(waitUntil(timeout: 2.0) { renderScripts.count == 2 }, "F-15 (\(label)): Source presentation change must still re-render Source")
        }
    }

    // MARK: - F-16 (P2): Switching Preview <-> Source on same file still reports failed external editor launch

    @MainActor
    func testF16_ViewSwitchOnSameFilePreservesFailedExternalEditorNoticeWhileDocumentSwitchSuppressesIt() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f16-ext-editor", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("docA.md")
        let docB = dir.appendingPathComponent("docB.md")
        try "# Doc A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: docB, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Doc A\n", fileURL: docA, appearanceMode: .light, resolvedTheme: "light")

        // Hold external editor completion while switching Preview -> Source on the SAME document A.
        var pendingCompletion1: ((Int32, Error?) -> Void)?
        coord.externalEditorRunnerForTesting = { _, cb in
            pendingCompletion1 = cb
            return nil
        }
        coord.performOpenInExternalEditor()
        XCTAssertNotNil(pendingCompletion1)

        // Simulate same-file Preview -> Source render rotating errorRegistry.scope!
        let newGen = coord.stageDocumentScopeForTesting()
        coord.handleDOMCommittedForTesting(generation: newGen)

        // Now complete with nonzero exit -> MUST still present external-editor failure notice!
        pendingCompletion1?(17, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.draftForTesting.incident.stage == "external-editor" })
        }, "F-16: Same-file view switch must NOT hide failed external editor launch")

        // Clear notices and repeat across a REAL document switch (docA -> docB) -> MUST suppress!
        for notice in webView.subviews.compactMap({ $0 as? IncidentNotice }) {
            notice.removeFromSuperview()
        }
        var pendingCompletion2: ((Int32, Error?) -> Void)?
        coord.externalEditorRunnerForTesting = { _, cb in
            pendingCompletion2 = cb
            return nil
        }
        coord.performOpenInExternalEditor()
        XCTAssertNotNil(pendingCompletion2)

        // Switch to a different document B!
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Doc B\n", fileURL: docB, appearanceMode: .light, resolvedTheme: "light")
        pendingCompletion2?(17, nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.draftForTesting.incident.stage == "external-editor" }),
            "F-16: Real document switch must suppress stale external editor failure from previous document"
        )
    }

    // MARK: - F-17 (P3): --reconcile-editor-state unexpected option error is localized in all 6 locales & accepts -- escape

    func testF17_ReconcileEditorStateUnexpectedOptionLocalizedInAllSixLocalesAndAcceptsEscapedFilename() {
        let parsedBad = CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "--bad"])
        guard case .invalid(let msg, let mode) = parsedBad else {
            XCTFail("F-17: Expected invalid invocation for unescaped --bad, got \(parsedBad)")
            return
        }
        XCTAssertEqual(mode, "--reconcile-editor-state")

        let enFormatted = CLIErrorGuidance.localizeInvalidInvocationMessage(msg, languagePreference: "en")
        XCTAssertTrue(enFormatted.contains("`--`"))
        XCTAssertTrue(enFormatted.contains("`./--name`"))

        for locale in ["zh-Hans", "de", "es", "fr", "ar"] {
            let localized = CLIErrorGuidance.localizeInvalidInvocationMessage(msg, languagePreference: locale)
            XCTAssertNotEqual(localized, enFormatted, "F-17: Locale \(locale) must translate the message instead of falling back to English")
            XCTAssertTrue(localized.contains("`--`"), "F-17: Locale \(locale) must preserve `--` example")
            XCTAssertTrue(localized.contains("`./--name`"), "F-17: Locale \(locale) must preserve `./--name` example")
            XCTAssertFalse(localized.contains("Unexpected option after"), "F-17: Locale \(locale) must not leave English cause text untranslated")
        }

        // Verify `--reconcile-editor-state -- --bad` IS accepted as a filename!
        let parsedEscaped = CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "--", "--bad"])
        XCTAssertEqual(parsedEscaped, .reconcileEditorState(baselinePath: "--bad"),
                       "F-17: `--reconcile-editor-state -- --bad` must accept `--bad` as a filename")
    }
}
