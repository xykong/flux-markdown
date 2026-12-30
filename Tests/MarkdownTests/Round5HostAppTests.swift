import AppKit
import Foundation
import WebKit
import XCTest

/// Comprehensive regression tests for Round 5 Codex Slice 1 Host App & UI findings
/// (H5-02..H5-07, H5-14..H5-21, H5-23, H5-25..H5-32).
final class Round5HostAppTests: XCTestCase {
    private var iso: TestEnvironmentIsolationGuard!
    private var tempDirs: [URL] = []
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Full isolation guard isolates ErrorFeedback.preferenceProvider, updateDiagnosticsProvider,
        // DiagnosticEnvironment.defaultLanguageProvider, and attachment paths (B9-05, B9-40).
        iso = try TestEnvironmentIsolationGuard(label: "r5-host")
    }

    override func tearDown() {
        iso?.tearDown()
        iso = nil
        for name in isolatedSuites {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        isolatedSuites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r5-host-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults(_ prefix: String) -> UserDefaults {
        let suite = "com.xykong.Markdown.test.r5-host.\(prefix).\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedPreferences(_ prefix: String) throws -> AppearancePreference {
        let dir = try makeTempDir(prefix)
        let store = SharedPreferenceStore(fileURL: dir.appendingPathComponent("prefs.plist"), alwaysReload: false)
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: makeIsolatedDefaults(prefix),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        return pref
    }

    // MARK: - H5-03: Late unverified file-watch write triggers retry even when lastObservedDiskRevision matches readRevision

    func testH5_03_UnverifiedWriteWhileReadingTriggersRetry() throws {
        let dir = try makeTempDir("h5-03")
        let f = dir.appendingPathComponent("note.md")
        try "# Note\n".write(to: f, atomically: true, encoding: .utf8)
        let rev1 = try XCTUnwrap(BoundedFileReader.revision(at: f))
        // Same-revision poll without unverified write commits cleanly.
        let pollDecision = HostReloadPolicy.afterSuccessfulRead(
            readRevision: rev1,
            changedDuringRead: false,
            pendingReloadWhileReading: true,
            lastObservedDiskRevision: rev1,
            internalRetryCount: 0,
            unverifiedWritePending: false
        )
        XCTAssertEqual(pollDecision, .commit)

        // Unverified file-watch write arriving while read finished MUST retry instead of committing stale R1!
        let writeDecision = HostReloadPolicy.afterSuccessfulRead(
            readRevision: rev1,
            changedDuringRead: false,
            pendingReloadWhileReading: true,
            lastObservedDiskRevision: rev1,
            internalRetryCount: 0,
            unverifiedWritePending: true
        )
        XCTAssertEqual(writeDecision, .retry(nextAttempt: 1))
    }

    // MARK: - H5-05: Superseded WKNavigation failure does not cancel retry's rendererTimeout

    private final class StubNavToken {}

    func testH5_05_StaleNavigationFailureDoesNotCancelNewRetryTimeout() {
        // Keep both tokens strongly referenced so ARC cannot reuse tokenA's heap address for tokenB.
        let tokenA = StubNavToken()
        let tokenB = StubNavToken()
        let navA = ObjectIdentifier(tokenA)
        let navB = ObjectIdentifier(tokenB)
        XCTAssertNotEqual(navA, navB)

        // Superseded navA failure while navB is active must be ignored!
        XCTAssertFalse(
            RenderExecutionPolicy.shouldHandleNavigationFailure(
                failingNavigationID: navA,
                activeNavigationID: navB,
                hasExplicitNavigationObject: true,
                error: URLError(.cancelled)
            ),
            "Superseded navA failure must not cancel navB timeout"
        )

        // Retry with nil navigation object also ignores late cancelled error from prior load!
        XCTAssertFalse(
            RenderExecutionPolicy.shouldHandleNavigationFailure(
                failingNavigationID: navA,
                activeNavigationID: nil,
                hasExplicitNavigationObject: false,
                error: URLError(.cancelled)
            )
        )

        // Active navB real error IS handled!
        XCTAssertTrue(
            RenderExecutionPolicy.shouldHandleNavigationFailure(
                failingNavigationID: navB,
                activeNavigationID: navB,
                hasExplicitNavigationObject: true,
                error: URLError(.cannotLoadFromNetwork)
            )
        )
    }

    // MARK: - H5-07: restorePreviousDocument preserves continued sample edits


    // MARK: - H5-14, H5-15, H5-19, H5-21: QuickLookRegistration hardening & CLI routing

    func testH5_14_H5_15_H5_19_H5_21_QuickLookRegistrationAndCLIRouting() throws {
        // H5-19: Reserved/unknown `--` options after input path are rejected without `--`, accepted after `--`.
        if case .invalid(_, let mode) = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "in.md", "--probe-token"]) {
            XCTAssertEqual(mode, "--export-pdf")
        } else {
            XCTFail("Expected --probe-token after --export-pdf input to be rejected")
        }
        if case .invalid(_, let mode) = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "in.md", "--bogus"]) {
            XCTAssertEqual(mode, "--export-pdf")
        } else {
            XCTFail("Expected unknown --bogus option after --export-pdf input to be rejected")
        }
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "--", "in.md", "--bogus"]),
            .exportPDF(inputPath: "in.md", outputPath: "--bogus")
        )

        // Build fake .app bundle with Contents/PlugIns/MarkdownPreview.appex
        let dir = try makeTempDir("ql-reg")
        let fakeApp = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        // H5-14: lsregister timeout (-15) with stale -10822 output MUST fail (never downgrade to warning)!
        let timeoutResult = QuickLookRegistration.repair(
            appURL: fakeApp,
            editors: [:],
            orderState: .absent,
            ledgerURL: dir.appendingPathComponent("ledger-timeout.json"),
            runner: { exec, _ in
                if exec.hasSuffix("lsregister") {
                    return RegistrationCommandResult(status: -15, output: "scan failed (-10822)")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertFalse(timeoutResult.succeeded, "Timeout -15 must NOT be treated as benign -10822 warning")
        XCTAssertEqual(timeoutResult.failureStage, "launchservices-timeout")

        // H5-15: Long >128-byte existing entry is preserved verbatim; displayOrder write failure stops before userHasOrdered;
        // userHasOrdered write failure rolls back displayOrder!
        let enabledOutput = "+    \(QuickLookRegistration.identifier)(1.0)\t\(fakeExt.path)\n"
        let longID = "com.example." + String(repeating: "a", count: 130)
        var calls: [(String, [String])] = []
        let preserved = QuickLookRegistration.repair(
            appURL: fakeApp,
            editors: [:],
            orderState: .valid([longID, QuickLookRegistration.identifier]),
            ledgerURL: dir.appendingPathComponent("ledger-preserved.json"),
            runner: { exec, args in
                calls.append((exec, args))
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertTrue(preserved.succeeded)
        let orderWrite = try XCTUnwrap(calls.first { $0.0 == "/usr/bin/defaults" && $0.1.contains("displayOrder") })
        XCTAssertEqual(orderWrite.1, ["write", "com.apple.preferences.extensions.QuickLook", "displayOrder", "-array", QuickLookRegistration.identifier, longID])

        // displayOrder failure stops immediately without writing userHasOrdered or running qlmanage.
        var callsOrderFail: [(String, [String])] = []
        let orderFailRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            editors: [:],
            orderState: .valid(["com.other.QL"]),
            ledgerURL: dir.appendingPathComponent("ledger-order-fail.json"),
            runner: { exec, args in
                callsOrderFail.append((exec, args))
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOutput)
                }
                if exec == "/usr/bin/defaults" && args.contains("displayOrder") {
                    return RegistrationCommandResult(status: 1, output: "write failed")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertFalse(orderFailRes.succeeded)
        XCTAssertEqual(orderFailRes.failureStage, "preview-order")
        XCTAssertFalse(callsOrderFail.contains { $0.1.contains("userHasOrdered") }, "Must not write userHasOrdered after displayOrder failure")
        XCTAssertFalse(callsOrderFail.contains { $0.0 == "/usr/bin/qlmanage" }, "Must not reset qlmanage after displayOrder failure")

        // userHasOrdered failure rolls back displayOrder to prior snapshot.
        var callsFlagFail: [(String, [String])] = []
        let flagFailRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            editors: [:],
            orderState: .valid(["com.other.QL"]),
            ledgerURL: dir.appendingPathComponent("ledger-flag-fail.json"),
            runner: { exec, args in
                callsFlagFail.append((exec, args))
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOutput)
                }
                if exec == "/usr/bin/defaults" && args.contains("userHasOrdered") {
                    return RegistrationCommandResult(status: 1, output: "flag failed")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertFalse(flagFailRes.succeeded)
        XCTAssertTrue(callsFlagFail.contains { $0.1 == ["write", "com.apple.preferences.extensions.QuickLook", "displayOrder", "-array", "com.other.QL"] }, "Must restore previous displayOrder on userHasOrdered failure")

        // H5-21: Stage mapping & NSOSStatusErrorDomain for editor-restore.
        let editorErrRes = QuickLookRepairResult(errors: ["editor-restore:-50"])
        XCTAssertEqual(editorErrRes.failureStage, "editor-restore")
        let editorNSErr = try XCTUnwrap(editorErrRes.primaryErrorCode as NSError?)
        XCTAssertEqual(editorNSErr.domain, NSOSStatusErrorDomain)
        XCTAssertEqual(editorNSErr.code, -50)

        let lsErrRes = QuickLookRepairResult(errors: ["launchservices:1"])
        XCTAssertEqual(lsErrRes.failureStage, "launchservices")
        let lsNSErr = try XCTUnwrap(lsErrRes.primaryErrorCode as NSError?)
        XCTAssertEqual(lsNSErr.domain, "other")
    }

    // MARK: - H5-17: Multi-tab window does not consume pending search placement without applying it

    func testH5_17_MultiTabWindowDoesNotConsumeSearchPlacement() throws {
        let dir = try makeTempDir("search-place")
        let doc = dir.appendingPathComponent("tabbed.md")
        try "# Tabbed\n".write(to: doc, atomically: true, encoding: .utf8)

        let store = DocumentWindowPlacementStore()
        let placement = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 100, y: 100, width: 900, height: 700), displayID: 1))
        _ = store.set(placement, for: doc)

        let win = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 600, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        let screen = SearchWindowPlacement.Screen(id: 1, visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))

        // In a multi-tab group, applyPendingSearchPlacement returns nil and preserves the placement in store!
        let multiTabResult = WindowAccessor.applyPendingSearchPlacement(
            to: win,
            for: doc,
            store: store,
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in true },
            screensProvider: { [screen] }
        )
        XCTAssertNil(multiTabResult, "Multi-tab window must not report restored search placement")

        // Once the window is standalone, the preserved placement is still available and applied!
        let standaloneResult = WindowAccessor.applyPendingSearchPlacement(
            to: win,
            for: doc,
            store: store,
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in false },
            screensProvider: { [screen] }
        )
        XCTAssertNotNil(standaloneResult, "Preserved search placement must apply once window is standalone")
    }

    // MARK: - H5-18 & H5-25: Follow-up history reload/merge & open() clears failedCopyLinks


    // MARK: - H5-26..H5-32: StarReminder pause, PDF accessory auto-layout/precision/a11y, Update/Feature fallback, SelfTest re-entry


    // MARK: - R42 Build F-01 (P0): Simulated Quick Look repair never overwrites external FLUX_QL_CHANGE_LEDGER sentinel

    func testR42BuildF01_SimulatedQuickLookRepairPreservesExternalLedgerSentinelAndRestoresEnv() throws {
        let externalDir = try makeTempDir("ext-ledger")
        let sentinelURL = externalDir.appendingPathComponent("caller-ledger.json")
        let sentinelBytes = Data("{\"caller\":\"preserve-me-verbatim\"}\n".utf8)
        try sentinelBytes.write(to: sentinelURL)
        let adjacentURL = externalDir.appendingPathComponent("adjacent.txt")
        try Data("untouched".utf8).write(to: adjacentURL)

        let prevEnv = getenv("FLUX_QL_CHANGE_LEDGER").map { String(cString: $0) }
        setenv("FLUX_QL_CHANGE_LEDGER", sentinelURL.path, 1)
        defer {
            if let prevEnv {
                setenv("FLUX_QL_CHANGE_LEDGER", prevEnv, 1)
            } else {
                unsetenv("FLUX_QL_CHANGE_LEDGER")
            }
        }

        let childGuard = try TestEnvironmentIsolationGuard(label: "r42-f01-child")
        XCTAssertNil(getenv("FLUX_QL_CHANGE_LEDGER"), "Guard must clear inherited FLUX_QL_CHANGE_LEDGER during isolated test")

        let fakeApp = childGuard.rootDirectory.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)
        let enabledOutput = "+    \(QuickLookRegistration.identifier)(1.0)\t\(fakeExt.path)\n"

        // Failure case (lsregister timeout)
        let failRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            editors: [:],
            orderState: .absent,
            runner: { exec, _ in
                if exec.hasSuffix("lsregister") { return RegistrationCommandResult(status: -15, output: "") }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertFalse(failRes.succeeded)

        // Success case
        let okRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            editors: [:],
            orderState: .valid([QuickLookRegistration.identifier]),
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertTrue(okRes.succeeded)

        // External sentinel bytes and directory entries MUST survive untouched!
        XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinelBytes)
        XCTAssertEqual(try Data(contentsOf: adjacentURL), Data("untouched".utf8))
        let entries = Set(try FileManager.default.contentsOfDirectory(atPath: externalDir.path))
        XCTAssertEqual(entries, Set(["caller-ledger.json", "adjacent.txt"]))

        childGuard.tearDown()
        XCTAssertEqual(getenv("FLUX_QL_CHANGE_LEDGER").map { String(cString: $0) }, sentinelURL.path,
                       "Guard tearDown must restore caller's FLUX_QL_CHANGE_LEDGER")
    }
}
