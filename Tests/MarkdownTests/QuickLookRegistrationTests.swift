import XCTest

final class QuickLookRegistrationTests: XCTestCase {
    func testRegistrationFailureIsReportedAndEditorStateIsRestored() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = directory.appendingPathComponent("FluxMarkdown.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex"), withIntermediateDirectories: true)
        defer {
            // B22-75: Do not clobber QuickLookRegistration.defaultLedgerURLForTesting when passing explicit ledgerURL!
            try? FileManager.default.removeItem(at: directory)
        }
        let ledgerURL = directory.appendingPathComponent("ql-ledger.json")
        let editors = ["net.daringfireball.markdown":"com.microsoft.VSCode"]
        var restored: [String:String] = [:], calls: [String] = []
        let result = QuickLookRegistration.repair(appURL: app, editors: editors, order: [], ledgerURL: ledgerURL, runner: { executable, args in
            calls.append(executable)
            return RegistrationCommandResult(status: args.first == "-a" ? 9 : 0, output: "")
        }, restore: { restored = $0; return [] })
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.errors, ["extension-add:9"])
        XCTAssertEqual(restored, editors)
        XCTAssertFalse(calls.contains("/usr/bin/defaults"))
    }

    func testOnlyKnownSpotlightErrorIsToleratedAndOrderPreservesOtherProviders() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = directory.appendingPathComponent("FluxMarkdown.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        defer {
            // B22-75: Do not clobber QuickLookRegistration.defaultLedgerURLForTesting when passing explicit ledgerURL!
            try? FileManager.default.removeItem(at: directory)
        }
        let ledgerURL = directory.appendingPathComponent("ql-ledger.json")
        var arguments: [[String]] = []
        let result = QuickLookRegistration.repair(appURL: app, editors: [:], order: ["com.example.Other",QuickLookRegistration.identifier], ledgerURL: ledgerURL, runner: { executable, args in
            arguments.append(args)
            if executable.hasSuffix("lsregister") {
                return RegistrationCommandResult(status: 1, output: "scan failed (-10822)")
            }
            if executable.hasSuffix("pluginkit") && args.first == "-m" {
                return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
            }
            return RegistrationCommandResult(status: 0, output: "")
        }, restore: { _ in [] })
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.warnings, ["launchservices-spotlight-scan"])
        let order = try XCTUnwrap(arguments.first { $0.contains("displayOrder") })
        XCTAssertEqual(Array(order.suffix(2)), [QuickLookRegistration.identifier,"com.example.Other"])
        XCTAssertTrue(arguments.contains(["-e","use","-i",QuickLookRegistration.identifier]))
    }

    func testExplicitIsolatedLedgerNeverOverwritesInheritedEnvLedger() throws {
        // H17-46: Passing explicit `ledgerURL:` isolates simulated repair from any inherited FLUX_QL_CHANGE_LEDGER!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ql-h17-46-\(UUID().uuidString)")
        let app = directory.appendingPathComponent("FluxMarkdown.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        let callerJournal = directory.appendingPathComponent("caller-env-ledger.json")
        let isolatedJournal = directory.appendingPathComponent("isolated-test-ledger.json")
        let sentinelBytes = Data("{\"sentinel\":\"preserve-caller-journal-byte-for-byte\"}\n".utf8)
        try sentinelBytes.write(to: callerJournal)

        let priorEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        let priorGlobalLock = QuickLookRegistration.globalRepairLockURLForTesting
        setenv("FLUX_QL_CHANGE_LEDGER", callerJournal.path, 1)
        QuickLookRegistration.globalRepairLockURLForTesting = directory.appendingPathComponent("global.lock")
        defer {
            if let priorEnv {
                setenv("FLUX_QL_CHANGE_LEDGER", priorEnv, 1)
            } else {
                unsetenv("FLUX_QL_CHANGE_LEDGER")
            }
            QuickLookRegistration.globalRepairLockURLForTesting = priorGlobalLock
            try? FileManager.default.removeItem(at: directory)
        }

        let result = QuickLookRegistration.repair(
            appURL: app,
            editors: [:],
            order: ["com.example.Other"],
            ledgerURL: isolatedJournal,
            runner: { executable, args in
                if executable.hasSuffix("pluginkit") && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertTrue(result.succeeded)
        let afterBytes = try Data(contentsOf: callerJournal)
        XCTAssertEqual(afterBytes, sentinelBytes, "Simulated repair with explicit ledgerURL must preserve caller FLUX_QL_CHANGE_LEDGER byte-for-byte")
    }

    func testMalformedEditorStateIsRejectedBeforeCommands() {
        XCTAssertFalse(QuickLookRegistration.validEditorState(["arbitrary":"com.example.Editor"]))
        XCTAssertFalse(QuickLookRegistration.validEditorState(["net.daringfireball.markdown":"/Users/private/file"]))
        XCTAssertTrue(QuickLookRegistration.validEditorState(["net.daringfireball.markdown":"com.microsoft.VSCode"]))
    }
    func testUnchangedEditorHandlersDoNotRequireUnsupportedAliasWrites() {
        var writes = 0
        let errors = QuickLookRegistration.restoreEditors(["public.markdown":"com.microsoft.Word"],
            current: { _ in "com.microsoft.Word" }, set: { _, _ in writes += 1; return -50 })
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(writes, 0)
    }

    func testSuccessfulReturnCodeDoesNotHideAnUnappliedEditorChange() {
        let errors = QuickLookRegistration.restoreEditors(["net.daringfireball.markdown":"com.microsoft.VSCode"],
            current: { _ in "com.xykong.Markdown" }, set: { _, _ in 0 })
        XCTAssertEqual(errors, ["editor-restore-unconfirmed"])
    }

    func testInstallerSnapshotPreservesExplicitSelfDuringTemporaryRemoval() {
        let handlers: [[String: Any]] = [["LSHandlerContentType": "net.daringfireball.markdown", "LSHandlerRoleAll": "com.xykong.markdown"]]
        let state = QuickLookRegistration.editorState(current: { type in
            type == "net.daringfireball.markdown" ? "com.apple.dt.Xcode" : "com.microsoft.Word"
        }, handlers: handlers)
        XCTAssertEqual(state["net.daringfireball.markdown"], "com.xykong.Markdown")
        XCTAssertEqual(state["public.markdown"], "com.microsoft.Word")
    }

    func testSnapshotDoesNotOverrideOtherEditorsOrConflictingSpecificRoles() {
        for handlers: [[String: Any]] in [
            [["LSHandlerContentType": "net.daringfireball.markdown", "LSHandlerRoleAll": "com.microsoft.VSCode"]],
            [["LSHandlerContentType": "net.daringfireball.markdown", "LSHandlerRoleAll": "com.xykong.Markdown", "LSHandlerRoleViewer": "com.microsoft.VSCode"]],
            []
        ] {
            let state = QuickLookRegistration.editorState(current: { _ in "com.microsoft.VSCode" }, handlers: handlers)
            XCTAssertEqual(state["net.daringfireball.markdown"], "com.microsoft.VSCode")
        }
    }

}

final class QuickLookRegistrationDiagnosticTests: XCTestCase {
    func testDuplicateAndDisabledCopiesDoNotCountAsInstalledEnabled() {
        let ext = URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex")
        let output = "+ com.xykong.Markdown.QuickLook(1.0) id date /Users/private/old/MarkdownPreview.appex\n- com.xykong.Markdown.QuickLook(2.0) id date " + ext.path
        let report = QuickLookRegistration.registrationSummary(output, expectedExtension: ext)
        XCTAssertEqual(report["registeredCopies"], "2")
        XCTAssertEqual(report["installedCopyEnabled"], "false")
        XCTAssertEqual(report["otherRegisteredCopies"], "1")
    }
    func testDiagnosticOutputDoesNotIncludeRegistrationPathsOrClaimRuntimeSuccess() throws {
        let suite = "FluxMarkdown.QLDiagTest.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        let text = QuickLookRegistration.diagnosticSummary(
            appURL: URL(fileURLWithPath: "/tmp/private-name.app"),
            runner: { _, _ in
                RegistrationCommandResult(status: 0, output: "+ com.xykong.Markdown.QuickLook(1.0) id date /Users/private-person/MarkdownPreview.appex")
            },
            orderProvider: { [QuickLookRegistration.identifier] },
            editorProvider: { _ in "com.example.Editor" },
            defaultsStore: isolatedDefaults
        )
        XCTAssertFalse(text.contains("private-person"))
        XCTAssertFalse(text.contains("private-name"))
        XCTAssertTrue(text.contains("unknown-registration-is-not-runtime-proof"))
    }
}
