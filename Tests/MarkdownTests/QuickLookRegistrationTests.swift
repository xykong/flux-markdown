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

    // MARK: - Issue #91: Absent-app LaunchServices role fallbacks during Homebrew upgrade & poisoned ledger self-healing

    func testHomebrewUpgradeIgnoresAbsentAppRoleFallbacksWhenSelfIsDefault() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-issue91-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("FluxMarkdown.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        let priorGlobalLock = QuickLookRegistration.globalRepairLockURLForTesting
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        defer {
            QuickLookRegistration.globalRepairLockURLForTesting = priorGlobalLock
            try? FileManager.default.removeItem(at: dir)
        }

        let uti = "net.daringfireball.markdown"
        let selfID = "com.xykong.Markdown"
        let savedHandlers: [[String: Any]] = [
            ["LSHandlerContentType": uti, "LSHandlerRoleAll": selfID]
        ]

        // Case 1: Exact #91 trace — while /Applications/FluxMarkdown.app is deleted by brew upgrade,
        // LaunchServices returns `all: com.xykong.Markdown, editor: com.apple.dt.Xcode, viewer: net.kovidgoyal.calibre`,
        // then returns all-self once `lsregister` registers the new app.
        for useExplicitState in [true, false] {
            var didRegister = false
            var roleWrites: [(String, LSRolesMask, String)] = []
            let ledgerURL = dir.appendingPathComponent("ledger-\(useExplicitState ? "explicit" : "auto").json")
            let result = QuickLookRegistration.repair(
                appURL: app,
                explicitEditors: useExplicitState ? [uti: selfID] : nil,
                captureEditors: { [uti: selfID] },
                currentEditorProvider: { $0 == uti ? selfID : nil },
                setEditorProvider: { _, _ in XCTFail("Must not overwrite self default"); return noErr },
                orderSnapshotProvider: {
                    QuickLookRegistration.OrderPreferencesSnapshot(
                        displayOrder: .valid([QuickLookRegistration.identifier]),
                        userHasOrdered: .valid(true)
                    )
                },
                runner: { executable, args in
                    if executable.hasSuffix("lsregister") { didRegister = true }
                    if executable.hasSuffix("pluginkit") && args.first == "-m" {
                        return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\tUUID\t\(ext.path)\n")
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                },
                preserveConcurrentExplicitEditors: true,
                roleHandlersProvider: { type in
                    guard type == uti else { return .init(all: nil, viewer: nil, editor: nil) }
                    if didRegister {
                        return .init(all: selfID, viewer: selfID, editor: selfID)
                    }
                    return .init(all: selfID, viewer: "net.kovidgoyal.calibre", editor: "com.apple.dt.Xcode")
                },
                setRoleHandlerProvider: { type, role, handler in
                    roleWrites.append((type, role, handler))
                    return noErr
                },
                ledgerURL: ledgerURL,
                savedHandlersProvider: { savedHandlers }
            )
            XCTAssertTrue(result.succeeded, "Issue #91 repair must succeed (explicit=\(useExplicitState)): \(result.errors)")
            XCTAssertEqual(result.editorVerificationStatus, .preserved)
            XCTAssertTrue(roleWrites.isEmpty, "Must not attempt to restore absent-app fallbacks Xcode/calibre: \(roleWrites)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path), "Ledger must retire cleanly on success")
        }

        // Case 2: Even if `.all` also falls back to Xcode while `.viewer` falls back to calibre during
        // the uninstall gap, an unambiguous saved LSHandlers self preference still preserves FluxMarkdown.
        var didRegister2 = false
        var roleWrites2: [(String, LSRolesMask, String)] = []
        let ledger2 = dir.appendingPathComponent("ledger-all-fallback.json")
        let result2 = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: [uti: selfID],
            captureEditors: { [uti: "com.apple.dt.Xcode"] },
            currentEditorProvider: { $0 == uti ? (didRegister2 ? selfID : "com.apple.dt.Xcode") : nil },
            setEditorProvider: { _, _ in XCTFail("Must not overwrite self default"); return noErr },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .valid([QuickLookRegistration.identifier]),
                    userHasOrdered: .valid(true)
                )
            },
            runner: { executable, args in
                if executable.hasSuffix("lsregister") { didRegister2 = true }
                if executable.hasSuffix("pluginkit") && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\tUUID\t\(ext.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { type in
                guard type == uti else { return .init(all: nil, viewer: nil, editor: nil) }
                if didRegister2 {
                    return .init(all: selfID, viewer: selfID, editor: selfID)
                }
                return .init(all: "com.apple.dt.Xcode", viewer: "net.kovidgoyal.calibre", editor: "com.apple.dt.Xcode")
            },
            setRoleHandlerProvider: { type, role, handler in
                roleWrites2.append((type, role, handler))
                return noErr
            },
            ledgerURL: ledger2,
            savedHandlersProvider: { savedHandlers }
        )
        XCTAssertTrue(result2.succeeded, "Issue #91 split-fallback upgrade must succeed: \(result2.errors)")
        XCTAssertEqual(result2.editorVerificationStatus, .preserved)
        XCTAssertTrue(roleWrites2.isEmpty)
    }

    func testStartupRecoverySelfHealsPoisonedLedgerFromAbsentAppRoleFallbacks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-issue91-heal-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("FluxMarkdown.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        let priorGlobalLock = QuickLookRegistration.globalRepairLockURLForTesting
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        defer {
            QuickLookRegistration.globalRepairLockURLForTesting = priorGlobalLock
            try? FileManager.default.removeItem(at: dir)
        }

        let uti = "net.daringfireball.markdown"
        let selfID = "com.xykong.Markdown"
        let savedHandlers: [[String: Any]] = [
            ["LSHandlerContentType": uti, "LSHandlerRoleAll": selfID]
        ]

        // Seed the exact active ledger left on disk by v1.67.1347 after #91 failed.
        let poisonedLedger = dir.appendingPathComponent("poisoned-v1.67.1347-ledger.json")
        let payload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": ext.path,
            "editorsRestored": false,
            "preEditors": [uti: selfID],
            "preEditorRoles": [
                uti: [
                    "all": selfID,
                    "editor": "com.apple.dt.Xcode",
                    "viewer": "net.kovidgoyal.calibre",
                ]
            ],
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "priorPluginElection": "enabled",
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed",
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        try payloadData.write(to: poisonedLedger)

        // 1) Startup reconciliation retires the poisoned ledger without overwriting FluxMarkdown.
        var roleWrites: [(String, LSRolesMask, String)] = []
        let outcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: poisonedLedger,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { $0 == uti ? selfID : nil },
            setEditorProvider: { _, _ in XCTFail("Must not write fallback editor"); return noErr },
            roleHandlersProvider: { type in
                guard type == uti else { return .init(all: nil, viewer: nil, editor: nil) }
                return .init(all: selfID, viewer: selfID, editor: selfID)
            },
            setRoleHandlerProvider: { type, role, handler in
                roleWrites.append((type, role, handler))
                return noErr
            },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            savedHandlersProvider: { savedHandlers }
        )
        XCTAssertEqual(outcome, .reconciled, "Issue #91 poisoned ledger must self-heal on startup recovery")
        XCTAssertTrue(roleWrites.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: poisonedLedger.path))

        // 2) `--reconcile-editor-state` also succeeds cleanly without overwriting FluxMarkdown.
        let baselineCopy = dir.appendingPathComponent("poisoned-baseline.json")
        try payloadData.write(to: baselineCopy)
        let baselineOutcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baselineCopy,
            currentEditorProvider: { $0 == uti ? selfID : nil },
            setEditorProvider: { _, _ in XCTFail("Must not write fallback editor"); return noErr },
            roleHandlersProvider: { type in
                guard type == uti else { return .init(all: nil, viewer: nil, editor: nil) }
                return .init(all: selfID, viewer: selfID, editor: selfID)
            },
            setRoleHandlerProvider: { type, role, handler in
                roleWrites.append((type, role, handler))
                return noErr
            },
            savedHandlersProvider: { savedHandlers }
        )
        XCTAssertEqual(baselineOutcome, .succeeded)
        XCTAssertTrue(roleWrites.isEmpty)

        // 3) Negative guard: an explicit non-self specific role in LSHandlers is NOT treated as an absent-app fallback.
        let conflictingHandlers: [[String: Any]] = [
            [
                "LSHandlerContentType": uti,
                "LSHandlerRoleAll": selfID,
                "LSHandlerRoleViewer": "com.microsoft.VSCode",
            ]
        ]
        XCTAssertFalse(
            QuickLookRegistration.isAbsentAppSelfRoleFallback(
                for: uti,
                all: selfID,
                viewer: "com.microsoft.VSCode",
                editor: selfID,
                handlers: conflictingHandlers
            )
        )
    }

    func testRepairAndRecoveryAcceptUnassignablePreviouslyAbsentViewerRoleWhenAllIsPreserved() throws {
        // Regression for #91 follow-up (@watchdealer-pavel) and #92 (@pmcarrion):
        // Editor-only apps (Microsoft Word, Sublime Text) own `.all`/`.editor` while `.viewer` is nil.
        // After `lsregister`, FluxMarkdown naturally fills `.viewer` while `.all`/`.editor` stay on
        // Word/Sublime; LaunchServices returns paramErr (-50) or leaves `.viewer` on FluxMarkdown.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-issue91-92-absent-viewer-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("FluxMarkdown.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        let priorGlobalLock = QuickLookRegistration.globalRepairLockURLForTesting
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        defer {
            QuickLookRegistration.globalRepairLockURLForTesting = priorGlobalLock
            try? FileManager.default.removeItem(at: dir)
        }

        let selfID = "com.xykong.Markdown"
        let dfUTI = "net.daringfireball.markdown"
        let iaUTI = "net.ia.markdown"
        let pubUTI = "public.markdown"
        let sublimeID = "com.sublimetext.4"
        let wordID = "com.microsoft.Word"
        let orderSnapshot = QuickLookRegistration.OrderPreferencesSnapshot(
            displayOrder: .valid([QuickLookRegistration.identifier]),
            userHasOrdered: .valid(true)
        )
        let savedHandlers: [[String: Any]] = [
            ["LSHandlerContentType": dfUTI, "LSHandlerRoleAll": selfID]
        ]

        // Case 1: Full Homebrew upgrade (`--editor-state` explicit snapshot) matching @watchdealer-pavel's exact state:
        // - net.ia.markdown: all=Sublime, viewer=nil -> lsregister sets viewer=self; LSSetRole(.viewer, Sublime) returns -50 (paramErr)
        // - public.markdown: all=Word, editor=Word, viewer=nil -> lsregister sets viewer=self; LSSetRole(.viewer, Word) returns noErr but does not stick
        var registered1 = false
        var setCalls1: [(String, LSRolesMask, String)] = []
        let ledger1 = dir.appendingPathComponent("ledger1.json")
        let r1 = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: [dfUTI: selfID, iaUTI: sublimeID, pubUTI: wordID],
            captureEditors: { [dfUTI: selfID, iaUTI: sublimeID, pubUTI: wordID] },
            currentEditorProvider: { type in
                switch type {
                case dfUTI: return selfID
                case iaUTI: return sublimeID
                case pubUTI: return wordID
                default: return nil
                }
            },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: { exec, _ in
                if exec.hasSuffix("lsregister") { registered1 = true }
                if exec.hasSuffix("pluginkit") {
                    return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { type in
                switch type {
                case dfUTI:
                    return .init(all: selfID, viewer: selfID, editor: selfID)
                case iaUTI:
                    return .init(all: sublimeID, viewer: registered1 ? selfID : nil, editor: nil)
                case pubUTI:
                    return .init(all: wordID, viewer: registered1 ? selfID : nil, editor: wordID)
                default:
                    return .init(all: nil, viewer: nil, editor: nil)
                }
            },
            setRoleHandlerProvider: { type, role, target in
                setCalls1.append((type, role, target))
                if type == iaUTI && role == .viewer && target == sublimeID {
                    return OSStatus(paramErr) // -50
                }
                if type == pubUTI && role == .viewer && target == wordID {
                    return noErr // returns 0 but LaunchServices leaves viewer on FluxMarkdown
                }
                return noErr
            },
            ledgerURL: ledger1,
            savedHandlersProvider: { savedHandlers }
        )
        XCTAssertTrue(r1.succeeded, "#91/#92 unassignable previously-absent viewer roles must succeed: \(r1.errors)")
        XCTAssertEqual(r1.editorVerificationStatus, .preserved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger1.path), "Ledger must retire cleanly")
        // Each unassignable UTI should only be attempted once (delayed takeover check must not hammer it again).
        XCTAssertEqual(setCalls1.filter { $0.0 == iaUTI && $0.1 == .viewer }.count, 1)
        XCTAssertEqual(setCalls1.filter { $0.0 == pubUTI && $0.1 == .viewer }.count, 1)

        // Case 2: Stuck active v1.68.1356 ledger self-heals on startup reconciliation and `--reconcile-editor-state`.
        let stuckLedger = dir.appendingPathComponent("stuck-v1.68.1356-ledger.json")
        let stuckPayload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": ext.path,
            "editorsRestored": false,
            "preEditors": [dfUTI: selfID, iaUTI: sublimeID, pubUTI: wordID],
            "preEditorRoles": [
                dfUTI: ["all": selfID, "editor": selfID, "viewer": selfID],
                iaUTI: ["all": sublimeID],
                pubUTI: ["all": wordID, "editor": wordID],
            ],
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "priorPluginElection": "enabled",
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed",
        ]
        let stuckData = try JSONSerialization.data(withJSONObject: stuckPayload)
        try stuckData.write(to: stuckLedger)

        let postRegisterRoleProvider: (String) -> QuickLookRegistration.EditorRoleHandlers = { type in
            switch type {
            case dfUTI: return .init(all: selfID, viewer: selfID, editor: selfID)
            case iaUTI: return .init(all: sublimeID, viewer: selfID, editor: nil)
            case pubUTI: return .init(all: wordID, viewer: selfID, editor: wordID)
            default: return .init(all: nil, viewer: nil, editor: nil)
            }
        }
        let postRegisterRoleSet: (String, LSRolesMask, String) -> OSStatus = { type, role, target in
            if type == iaUTI && role == .viewer && target == sublimeID { return OSStatus(paramErr) }
            return noErr
        }

        let startupOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: stuckLedger,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { type in
                switch type {
                case dfUTI: return selfID
                case iaUTI: return sublimeID
                case pubUTI: return wordID
                default: return nil
                }
            },
            setEditorProvider: { _, _ in noErr },
            roleHandlersProvider: postRegisterRoleProvider,
            setRoleHandlerProvider: postRegisterRoleSet,
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            savedHandlersProvider: { savedHandlers }
        )
        XCTAssertEqual(startupOutcome, .reconciled, "Stuck v1.68.1356 ledger must self-heal on startup recovery")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stuckLedger.path))

        let baselineCopy = dir.appendingPathComponent("stuck-v1.68.1356-baseline.json")
        try stuckData.write(to: baselineCopy)
        let reconcileOutcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baselineCopy,
            currentEditorProvider: { type in
                switch type {
                case dfUTI: return selfID
                case iaUTI: return sublimeID
                case pubUTI: return wordID
                default: return nil
                }
            },
            setEditorProvider: { _, _ in noErr },
            roleHandlersProvider: postRegisterRoleProvider,
            setRoleHandlerProvider: postRegisterRoleSet,
            savedHandlersProvider: { savedHandlers }
        )
        XCTAssertEqual(reconcileOutcome, .succeeded)

        // Case 3 (Negative guard A): If `.viewer` WAS explicitly present before (`calibre`), `-50` MUST still fail!
        var regNegA = false
        let ledgerNegA = dir.appendingPathComponent("ledger-neg-a.json")
        let rNegA = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            captureEditors: { [pubUTI: wordID] },
            currentEditorProvider: { $0 == pubUTI ? wordID : nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: { exec, _ in
                if exec.hasSuffix("lsregister") { regNegA = true }
                if exec.hasSuffix("pluginkit") {
                    return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { type in
                guard type == pubUTI else { return .init(all: nil, viewer: nil, editor: nil) }
                return .init(all: wordID, viewer: regNegA ? selfID : "net.kovidgoyal.calibre", editor: wordID)
            },
            setRoleHandlerProvider: { _, role, _ in role == .viewer ? OSStatus(paramErr) : noErr },
            ledgerURL: ledgerNegA,
            savedHandlersProvider: { [] }
        )
        XCTAssertFalse(rNegA.succeeded, "Failing to restore an originally-present viewer must still fail")
        XCTAssertTrue(rNegA.errors.contains("editor-restore:-50"))

        // Case 4 (Negative guard B): If `LSHandlers` explicitly configured a non-self `LSHandlerRoleViewer`, `-50` MUST still fail!
        var regNegB = false
        let ledgerNegB = dir.appendingPathComponent("ledger-neg-b.json")
        let rNegB = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            captureEditors: { [pubUTI: wordID] },
            currentEditorProvider: { $0 == pubUTI ? wordID : nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: { exec, _ in
                if exec.hasSuffix("lsregister") { regNegB = true }
                if exec.hasSuffix("pluginkit") {
                    return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { type in
                guard type == pubUTI else { return .init(all: nil, viewer: nil, editor: nil) }
                return .init(all: wordID, viewer: regNegB ? selfID : nil, editor: wordID)
            },
            setRoleHandlerProvider: { _, role, _ in role == .viewer ? OSStatus(paramErr) : noErr },
            ledgerURL: ledgerNegB,
            savedHandlersProvider: { [["LSHandlerContentType": pubUTI, "LSHandlerRoleViewer": "net.kovidgoyal.calibre"]] }
        )
        XCTAssertFalse(rNegB.succeeded, "Explicit non-self LSHandlerRoleViewer must not be bypassed")
        XCTAssertTrue(rNegB.errors.contains("editor-restore:-50"))

        // Case 5 (Negative guard C): If `.all` itself stays hijacked by FluxMarkdown, `-50` on `.viewer` MUST still fail!
        var regNegC = false
        let ledgerNegC = dir.appendingPathComponent("ledger-neg-c.json")
        let rNegC = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            captureEditors: { [iaUTI: sublimeID] },
            currentEditorProvider: { $0 == iaUTI ? (regNegC ? selfID : sublimeID) : nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: { exec, _ in
                if exec.hasSuffix("lsregister") { regNegC = true }
                if exec.hasSuffix("pluginkit") {
                    return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { type in
                guard type == iaUTI else { return .init(all: nil, viewer: nil, editor: nil) }
                return .init(all: regNegC ? selfID : sublimeID, viewer: regNegC ? selfID : nil, editor: nil)
            },
            setRoleHandlerProvider: { _, role, _ in role == .viewer ? OSStatus(paramErr) : noErr },
            ledgerURL: ledgerNegC,
            savedHandlersProvider: { [] }
        )
        XCTAssertFalse(rNegC.succeeded, "Unreversed .all takeover must still fail")

        // Case 6 (Negative guard D): A non-paramErr OSStatus failure on an absent role MUST still fail!
        var regNegD = false
        let ledgerNegD = dir.appendingPathComponent("ledger-neg-d.json")
        let rNegD = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: nil,
            captureEditors: { [iaUTI: sublimeID] },
            currentEditorProvider: { $0 == iaUTI ? sublimeID : nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: { exec, _ in
                if exec.hasSuffix("lsregister") { regNegD = true }
                if exec.hasSuffix("pluginkit") {
                    return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { type in
                guard type == iaUTI else { return .init(all: nil, viewer: nil, editor: nil) }
                return .init(all: sublimeID, viewer: regNegD ? selfID : nil, editor: nil)
            },
            setRoleHandlerProvider: { _, role, _ in role == .viewer ? OSStatus(-10814) : noErr },
            ledgerURL: ledgerNegD,
            savedHandlersProvider: { [] }
        )
        XCTAssertFalse(rNegD.succeeded, "Non-paramErr OSStatus error must still fail")
        XCTAssertTrue(rNegD.errors.contains("editor-restore:-10814"))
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
