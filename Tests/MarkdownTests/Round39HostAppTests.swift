import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R39HostGitHubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func setHandler(_ handler: ((URLRequest) -> (Int, [String: String], Data))?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> (Int, [String: String], Data))? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let (code, headers, data) = handler?(request) ?? (200, ["Content-Type": "application/json"], Data("[]".utf8))
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 39 Wave R39-3 (Host App & CLI: F-01..F-15).
final class Round39HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r39-host")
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
        R39HostGitHubURLProtocol.setHandler(nil)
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
        let suite = "com.xykong.Markdown.test.r39host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }



    // MARK: - F-01 (P1): Newer parent opt-out updates active alternate B, omits diagnostics in ZIP, and persists across rotations


    // MARK: - F-02 (P1): Synchronizing three saved versions (A, B, C) never overwrites unrelated alternate C


    // MARK: - F-03 (P1): Closing materials window before quitting preserves active B and updates only parent-owned A


    // MARK: - F-04 (P1): Quick Look repair rejects invalid split-role identifiers before any mutation

    func testF04_QuickLookRepairRejectsUnrepresentableSplitRoleBeforeAnyMutationAndRoundTripsValidSplitRole() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f04", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fakeApp = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeAppex = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeAppex, withIntermediateDirectories: true)

        let lockURL = dir.appendingPathComponent("global.lock")
        let ledgerURL = dir.appendingPathComponent("ql-repair-ledger.json")
        QuickLookRegistration.globalRepairLockURLForTesting = lockURL

        // 1. Invalid split viewer role ("Editor" — no dot!) AND >128-byte role identifier -> ZERO mutation commands!
        for badViewer in ["Editor", "com.example." + String(repeating: "a", count: 120)] {
            var commands: [(String, [String])] = []
            let res = QuickLookRegistration.repair(
                appURL: fakeApp,
                runner: { exe, args in
                    commands.append((exe, args))
                    return .init(status: 0, output: "")
                },
                roleHandlersProvider: { uti in
                    uti == "net.daringfireball.markdown"
                        ? .init(all: "com.example.Writer", viewer: badViewer, editor: "com.example.Writer")
                        : .init(all: "com.example.Writer", viewer: "com.example.Writer", editor: "com.example.Writer")
                },
                setRoleHandlerProvider: { _, _, _ in XCTFail("F-04: Must not mutate roles"); return noErr },
                ledgerURL: ledgerURL
            )
            XCTAssertFalse(res.succeeded)
            XCTAssertEqual(res.failureStage, "repair-baseline-unrepresentable")
            XCTAssertFalse(commands.contains(where: { $0.0.contains("lsregister") || $0.0.contains("pluginkit") || $0.0.contains("defaults") }),
                           "F-04 (\(badViewer)): Must execute ZERO registration/system mutations on unrepresentable split role")
            XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path),
                           "F-04 (\(badViewer)): Must not write an invalid active ledger on disk")
            let cliGuidance = CLIErrorGuidance.formatQuickLookRepairFailure(result: res, languagePreference: "en")
            XCTAssertTrue(cliGuidance.contains("repair-baseline-unrepresentable"))
        }

        // 2. Positive control: valid split-role baseline writes a ledger that startup recovery accepts cleanly!
        var hitLS = false
        let interruptedRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            runner: { exe, _ in
                if exe.hasSuffix("codesign") { return .init(status: 0, output: "") }
                if exe.hasSuffix("lsregister") { hitLS = true; return .init(status: 1, output: "simulated fail") }
                return .init(status: 0, output: "")
            },
            roleHandlersProvider: { uti in
                uti == "net.daringfireball.markdown"
                    ? .init(all: "com.example.Writer", viewer: "com.example.Viewer", editor: "com.example.Writer")
                    : .init(all: "com.example.Writer", viewer: "com.example.Writer", editor: "com.example.Writer")
            },
            setRoleHandlerProvider: { _, _, _ in noErr },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(hitLS)
        XCTAssertFalse(interruptedRes.succeeded)
        // Startup reconciliation of any active valid split-role ledger succeeds cleanly (never unresolved)!
        let validLedger = dir.appendingPathComponent("valid-split-ledger.json")
        let validPayload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": fakeAppex.path,
            "editorsRestored": false,
            "preEditors": ["net.daringfireball.markdown": "com.example.Writer"],
            "preEditorRoles": [
                "net.daringfireball.markdown": [
                    "all": "com.example.Writer",
                    "viewer": "com.example.Viewer",
                    "editor": "com.example.Writer"
                ]
            ],
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "displayOrderObservedComplete": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "userHasOrderedObservedComplete": false,
            "priorPluginElection": "unknown",
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "unknown"
        ]
        try JSONSerialization.data(withJSONObject: validPayload).write(to: validLedger)
        let startupOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: validLedger,
            roleHandlersProvider: { _ in .init(all: "com.example.Writer", viewer: "com.example.Viewer", editor: "com.example.Writer") },
            setRoleHandlerProvider: { _, _, _ in noErr }
        )
        XCTAssertEqual(startupOutcome, .reconciled, "F-04: Valid split-role active ledger must round-trip through startup recovery cleanly")
    }

    // MARK: - F-05 (P2): Repeated identical failed saves keep RAM under budget and allow rescan corruption refresh


    // MARK: - F-06 (P2): Damaged report snapshot still exposes Restore Saved Materials independently


    // MARK: - F-07 (P2): Pending write marker cannot resurrect a dismissed/retired report when cleanup deletion fails


    // MARK: - F-08 (P2): Retrying Clear Error History preserves feedback edits and explicit diagnostics opt-out

    @MainActor
    func testF08_RetryingClearErrorHistoryPreservesEditedNotesAndDiagnosticsOptOut() throws {
        var clearCalls = 0
        var alertCalls = 0
        var reportedDraft: IncidentDraft?

        MarkdownApp.clearErrorHistoryWithRecovery(
            clearAction: {
                clearCalls += 1
                return false
            },
            presentAlert: { alert in
                alertCalls += 1
                if alertCalls == 1 {
                    let controls = alert.accessoryView as? IncidentFeedbackControls
                    XCTAssertNotNil(controls)
                    controls?.setIncludeDiagnosticsForTesting(false)
                    controls?.applyReviewedNotesForTesting("User detailed notes before Try Again")
                    return .alertFirstButtonReturn // Try Again
                }
                return .alertSecondButtonReturn // Report This Problem
            },
            reportIncident: { draft in
                reportedDraft = draft
            }
        )

        XCTAssertEqual(clearCalls, 2)
        XCTAssertEqual(alertCalls, 2)
        let delivered = try XCTUnwrap(reportedDraft)
        XCTAssertFalse(delivered.includeDiagnostics, "F-08: Explicit diagnostics opt-out must survive Try Again")
        XCTAssertEqual(delivered.notes, "User detailed notes before Try Again", "F-08: Edited notes must survive Try Again")
    }

    // MARK: - F-09 (P2): Materials editor opt-out strips auto-inserted app version identically to direct alert opt-out


    // MARK: - F-10 (P2): Re-enabling diagnostics on a restored opted-out general draft populates diagnostics once


    // MARK: - F-11 (P2): Repeated view updates coalesce canonical lookups and skip obsolete work before resolving

    @MainActor
    func testF11_RepeatedUpdatesCoalesceCanonicalLookupAndDetachedWorkSkipsBlockingResolver() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url1 = dir.appendingPathComponent("slow-doc.md")
        let url2 = dir.appendingPathComponent("fast-doc.md")
        try "# 1\n".write(to: url1, atomically: true, encoding: .utf8)
        try "# 2\n".write(to: url2, atomically: true, encoding: .utf8)

        let store = DocumentWindowPlacementStore()
        let pendingTarget = dir.appendingPathComponent("other-pending.md")
        let pendingPlacement = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 100, y: 100, width: 700, height: 500), displayID: 1))
        store.set(pendingPlacement, for: pendingTarget)

        let win1 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let win2 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(contentsOf: [win1, win2])

        let coord1 = WindowAccessor.Coordinator()
        coord1.currentFileURL = url1
        coord1.monitor(window: win1, startupPhase: .settled)

        let coord2 = WindowAccessor.Coordinator()
        coord2.currentFileURL = url2
        coord2.monitor(window: win2, startupPhase: .settled)

        let lock = NSLock()
        var url1Calls = 0
        var url2Calls = 0
        var enteredURL1 = false
        let releaseURL1 = DispatchSemaphore(value: 0)
        defer { releaseURL1.signal() }

        WindowAccessor.canonicalPathResolverForTesting = { url in
            if url == url1 {
                let first: Bool = lock.withLock {
                    url1Calls += 1
                    let isFirst = (url1Calls == 1)
                    if isFirst { enteredURL1 = true }
                    return isFirst
                }
                if first {
                    _ = releaseURL1.wait(timeout: .now() + 5.0)
                }
                return url.standardizedFileURL.path
            }
            lock.withLock { url2Calls += 1 }
            return url.standardizedFileURL.path
        }

        // Schedule initial lookup for win1, wait until resolver is blocked inside call 1,
        // then simulate 10 repeated SwiftUI view updates for the SAME URL on win1!
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: win1, url: url1, coordinator: coord1, store: store)
        XCTAssertTrue(waitUntil { lock.withLock { enteredURL1 } })
        for _ in 0..<10 {
            WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: win1, url: url1, coordinator: coord1, store: store)
        }

        // Enqueue win2's lookup and detach win1 while call 1 is still running!
        var win2Completed = false
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: win2, url: url2, coordinator: coord2, store: store) { _ in
            win2Completed = true
        }
        coord1.stopMonitoring()
        releaseURL1.signal()

        XCTAssertTrue(waitUntil { win2Completed })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(lock.withLock { url1Calls }, 1, "F-11: Repeated updates for unchanged URL must coalesce to ONE resolver call")
        XCTAssertEqual(lock.withLock { url2Calls }, 1, "F-11: Second window lookup must run promptly without waiting behind duplicate calls")
        XCTAssertNil(WindowAccessor.cachedCanonicalPathForTesting(for: win1, url: url1),
                     "F-11: Detached window must not mutate cache after release")
    }

    // MARK: - F-12 (P2): CLI reconciliation distinguishes permanent lock-file collision from busy lock in all 6 locales

    func testF12_CLIReconciliationDistinguishesLockPathCollisionFromBusyLockInAllSixLocales() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f12", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        QuickLookRegistration.lockAcquireTimeoutForTesting = 0.08

        let baselineCollision = dir.appendingPathComponent("baseline-collision.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: baselineCollision, atomically: true, encoding: .utf8)
        // Create a DIRECTORY at `<baseline>.lock` -> permanent lock path failure!
        let lockDirCollision = URL(fileURLWithPath: baselineCollision.path + ".lock")
        try FileManager.default.createDirectory(at: lockDirCollision, withIntermediateDirectories: true)

        var roleWrites = 0
        let collisionOutcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baselineCollision,
            setRoleHandlerProvider: { _, _, _ in roleWrites += 1; return noErr }
        )
        XCTAssertEqual(collisionOutcome, .failed(stage: "reconcile-lock-failed", reason: .operationFailed))
        XCTAssertEqual(roleWrites, 0)

        // Genuine contention: hold `<baseline-busy>.lock` with exclusive flock!
        let baselineBusy = dir.appendingPathComponent("baseline-busy.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: baselineBusy, atomically: true, encoding: .utf8)
        let busyLockPath = baselineBusy.path + ".lock"
        let heldFD = Darwin.open(busyLockPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(heldFD, 0)
        XCTAssertEqual(flock(heldFD, LOCK_EX | LOCK_NB), 0)
        defer {
            _ = flock(heldFD, LOCK_UN)
            Darwin.close(heldFD)
        }
        let busyOutcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baselineBusy,
            setRoleHandlerProvider: { _, _, _ in roleWrites += 1; return noErr }
        )
        XCTAssertEqual(busyOutcome, .failed(stage: "reconcile-lock-busy", reason: .operationFailed))
        XCTAssertEqual(roleWrites, 0)

        // Verify distinct localized guidance in ALL 6 languages!
        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            let failedMsg = CLIErrorGuidance.formatReconcileEditorStateFailure(
                stage: "reconcile-lock-failed",
                reason: .operationFailed,
                languagePreference: lang
            )
            let busyMsg = CLIErrorGuidance.formatReconcileEditorStateFailure(
                stage: "reconcile-lock-busy",
                reason: .operationFailed,
                languagePreference: lang
            )
            XCTAssertTrue(failedMsg.contains("Stage: reconcile-lock-failed"), "F-12 (\(lang)): missing failed stage")
            XCTAssertTrue(busyMsg.contains("Stage: reconcile-lock-busy"), "F-12 (\(lang)): missing busy stage")
            XCTAssertNotEqual(failedMsg, busyMsg, "F-12 (\(lang)): lock-failed and lock-busy guidance must be distinct")
        }
    }

    // MARK: - F-13 (P3): Malformed reply body rejects page without advancing comment scan watermark


    // MARK: - F-14 (P3): Host disclosures and accessibility help reflect live diagnostics opt-out across all 6 locales


    // MARK: - F-15 (P3): Saving a damaged text snapshot preserves corruption warning and reports incomplete-copy salvage

}
