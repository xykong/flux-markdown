import AppKit

private final class RegisterOnlyAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // B14-14, H22-24: Emit per-run completion acknowledgment on stdout through the bounded
        // SIGPIPE-safe terminal writer once AppKit launch succeeds, failing with a defined nonzero
        // exit code if a mandatory machine acknowledgment cannot be delivered.
        let env = ProcessInfo.processInfo.environment
        if let token = env["FLUX_REGISTER_ONLY_ACK_TOKEN"], !token.isEmpty {
            let delivered = CLITerminalIO.emitRegisterOnlyAcknowledgment(token: token)
            if !delivered {
                exit(1)
            }
        }
        NSApplication.shared.terminate(nil)
    }
}

// H22-24: Establish SIGPIPE policy BEFORE any CLI mode parses arguments or writes stdout/stderr.
CLITerminalIO.installPipePolicy()

/// R53 Host F-02: Arms a process-wide wall-clock deadline BEFORE non-export CLI modes perform
/// any preference-file lookup or system query so stalled storage or daemons cannot hang automation.
private func armCLIModeDeadline(seconds: TimeInterval = 60.0, modeLabel: String) {
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    timer.schedule(deadline: .now() + max(1.0, seconds))
    timer.setEventHandler {
        let msg = "Error: FluxMarkdown CLI mode '\(modeLabel)' timed out after \(Int(seconds))s.\n"
        _ = CLITerminalIO.writeBounded(Data(msg.utf8), to: STDERR_FILENO)
        _exit(124)
    }
    timer.resume()
    // Keep timer alive for the lifetime of this short-lived CLI process.
    _cliModeDeadlineTimer = timer
}
private var _cliModeDeadlineTimer: DispatchSourceTimer?

// Strictly route mutually exclusive CLI modes before any side effects occur.
switch CLIArgumentRouter.parse(CommandLine.arguments) {
case .invalid(let message, let mode):
    armCLIModeDeadline(seconds: 15.0, modeLabel: "invalid-arguments")
    let lang = AppearancePreference.readOnlyUILanguage()
    let text = CLIErrorGuidance.formatInvalidInvocation(message: message, mode: mode, languagePreference: lang)
    _ = CLITerminalIO.writeBounded(Data(text.utf8), to: STDERR_FILENO)
    exit(2)

case .defaultMDState:
    armCLIModeDeadline(seconds: 30.0, modeLabel: "default-md-state")
    let lang = AppearancePreference.readOnlyUILanguage()
    switch QuickLookRegistration.captureValidatedEditorState() {
    case .valid(let state):
        let exitCode = try CLITerminalIO.deliverDefaultMDStateResult(
            state: state,
            languagePreference: lang
        )
        exit(exitCode)
    case .unrepresentable(let invalidTypes):
        let errText = CLIErrorGuidance.formatUnrepresentableEditorState(
            invalidTypes: invalidTypes,
            languagePreference: lang
        )
        _ = CLITerminalIO.writeBounded(Data(errText.utf8), to: STDERR_FILENO)
        exit(2)
    }

case .defaultMDRoles:
    armCLIModeDeadline(seconds: 30.0, modeLabel: "default-md-roles")
    let lang = AppearancePreference.readOnlyUILanguage()
    switch QuickLookRegistration.captureValidatedEditorRoleState() {
    case .valid(let roles):
        let exitCode = try CLITerminalIO.deliverDefaultMDRolesResult(
            roles: roles,
            languagePreference: lang
        )
        exit(exitCode)
    case .unrepresentable(let invalidTypes):
        let errText = CLIErrorGuidance.formatUnrepresentableEditorState(
            invalidTypes: invalidTypes,
            stage: "default-md-roles-capture",
            languagePreference: lang
        )
        _ = CLITerminalIO.writeBounded(Data(errText.utf8), to: STDERR_FILENO)
        exit(2)
    }

case .reconcileEditorState(let baselinePath):
    armCLIModeDeadline(seconds: 30.0, modeLabel: "reconcile-editor-state")
    let lang = AppearancePreference.readOnlyUILanguage()
    switch QuickLookRegistration.reconcileEditorBaselineDetailed(from: URL(fileURLWithPath: baselinePath)) {
    case .succeeded:
        exit(0)
    case .failed(let stage, let reason):
        let errText = CLIErrorGuidance.formatReconcileEditorStateFailure(
            stage: stage,
            reason: reason,
            languagePreference: lang
        )
        _ = CLITerminalIO.writeBounded(Data(errText.utf8), to: STDERR_FILENO)
        exit(1)
    }

case .repairQuickLook(let editorStateJSON):
    // R59 H-F09: Propagate a 52s monotonic operation budget inside the 60s outer last-resort
    // deadline so repair can reap children, settle/preserve its ledger, and emit localized output.
    let repairDeadline = ProcessInfo.processInfo.systemUptime + 52.0
    armCLIModeDeadline(seconds: 60.0, modeLabel: "repair-quicklook")
    let lang = AppearancePreference.readOnlyUILanguage()
    LocalizationManager.bootstrapInProcess(initialPreference: lang)
    var editors: [String: String]?
    var editorRoles: [String: [String: String]]?
    if let json = editorStateJSON {
        guard let parsed = QuickLookRegistration.parseExplicitEditorStateArgument(json) else {
            // Use localized validation-stage Quick Look incident guidance without echoing supplied JSON (H10-29).
            let errText = CLIErrorGuidance.formatInvalidEditorState(languagePreference: lang)
            _ = CLITerminalIO.writeBounded(Data(errText.utf8), to: STDERR_FILENO)
            exit(2)
        }
        editors = parsed.flatEditors
        editorRoles = parsed.roleMap
    }
    let result = QuickLookRegistration.repairCurrentApp(
        editors: editors,
        editorRoles: editorRoles,
        deadlineUptime: repairDeadline
    )
    let stdoutPayload = Data("editor_verification=\(result.editorVerificationStatus.rawValue)\n".utf8)
    var stderrString = ""
    for error in result.errors { stderrString += error + "\n" }
    for warning in result.warnings { stderrString += warning + "\n" }
    if !result.succeeded {
        stderrString += CLIErrorGuidance.formatQuickLookRepairFailure(result: result, languagePreference: lang)
    } else if !result.warnings.isEmpty {
        // Keep exit 0 and machine-readable warning tokens while providing actionable warning guidance and report link (H9-41).
        stderrString += CLIErrorGuidance.formatQuickLookRepairWarnings(result: result, languagePreference: lang)
    }
    let exitCode = CLITerminalIO.deliverMandatoryStdoutResult(
        operationExitCode: result.succeeded ? 0 : 1,
        stdout: stdoutPayload,
        stderr: stderrString.isEmpty ? nil : Data(stderrString.utf8),
        stdoutDeliveryFailureNotice: CLIErrorGuidance.localized(
            "Quick Look repair completed, but its stdout result could not be written.",
            languagePreference: lang
        )
    )
    exit(exitCode)

case .quickLookDiagnostics:
    // R62 H-F08: Propagate a shared 25s monotonic inner budget inside the 30s outer last-resort
    // deadline so sequential `pluginkit` + `codesign` probes clamp to remaining time, reap children
    // cleanly, and deliver structured diagnostics before the process timer expires.
    let diagnosticsDeadline = ProcessInfo.processInfo.systemUptime + 25.0
    armCLIModeDeadline(seconds: 30.0, modeLabel: "quicklook-diagnostics")
    let lang = AppearancePreference.readOnlyUILanguage()
    let summary = QuickLookRegistration.diagnosticSummary(deadlineUptime: diagnosticsDeadline)
    let exitCode = CLITerminalIO.deliverQuickLookDiagnosticsResult(
        summary: summary,
        languagePreference: lang
    )
    exit(exitCode)

case .quickLookSelfTest(let probeToken):
    // R59 H-F09: Propagate a 52s monotonic operation budget inside the 60s outer last-resort
    // deadline so self-test cleans up its temporary fixture and emits localized output cleanly.
    let selfTestDeadline = ProcessInfo.processInfo.systemUptime + 52.0
    armCLIModeDeadline(seconds: 60.0, modeLabel: "quicklook-self-test")
    let lang = AppearancePreference.readOnlyUILanguage()
    LocalizationManager.bootstrapInProcess(initialPreference: lang)
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    DispatchQueue.main.async {
        QuickLookSelfTest.shared.startWithResult(probeToken: probeToken, deadlineUptime: selfTestDeadline) { result in
            let formatted = CLIErrorGuidance.formatQuickLookSelfTestResult(result: result, languagePreference: lang)
            let exitCode = CLITerminalIO.deliverMandatoryStdoutResult(
                operationExitCode: formatted.exitCode,
                stdout: Data(formatted.stdout.utf8),
                stderr: formatted.stderr.isEmpty ? nil : Data(formatted.stderr.utf8),
                stdoutDeliveryFailureNotice: CLIErrorGuidance.localized(
                    "Quick Look self-test finished, but its stdout result could not be written.",
                    languagePreference: lang
                )
            )
            exit(exitCode)
        }
    }
    app.run()

case .exportPDF(let inputPath, let outputPath):
    // H-11: Arm the wall-clock deadline BEFORE any working-directory lookup, shared-preference
    // I/O, or AppKit startup so a stalled mount cannot hang past the 60s CLI deadline.
    let exporter = CLIExporter.prepareCommandExporter(
        rawInputPath: inputPath,
        rawOutputPath: outputPath
    )
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    DispatchQueue.main.async {
        exporter.run()
    }
    withExtendedLifetime(exporter) {
        app.run()
    }

case .registerOnly:
    // Use a minimal NSApplicationDelegate without instantiating MarkdownApp/SwiftUI scenes so
    // noninteractive registration never creates or migrates writable preference/follow-up stores (H8-08).
    AppDelegate.isRegisterOnlyLaunch = true
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = RegisterOnlyAppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }

case .gui:
    // R42 Host F-09, R46 F-11 & F-12, R51 Host F-01, R57 F-01: Await one bounded off-main
    // `AppleLanguages` hydration before creating the SwiftUI/AppKit application so launch-time
    // menus honor a persisted language override without blocking indefinitely if `cfprefsd` stalls.
    let preference = AppearancePreference.shared
    let initialLanguage = LocalizationManager.resolveColdLaunchBootstrapLanguage(
        preference: preference,
        defaults: .standard,
        timeout: 0.2
    )
    // R59 H-F15: Capture the pre-bootstrap `AppleLanguages` snapshot BEFORE `bootstrap` writes
    // any new override; keep `"unknown"` if the bounded pre-bootstrap read was unavailable.
    let preBootstrapAppLanguages = LocalizationManager.preBootstrapApplicationLanguagesDiagnosticValue(defaults: .standard)
    LocalizationManager.bootstrap(
        initialPreference: initialLanguage,
        preservePersistedOverride: !preference.hasAuthoritativeDiskSnapshot
    )

    // Install the AppKit restore override before SwiftUI creates its application singleton,
    // and warm the restoration preference off-main under a bounded deadline (R55 Q-03).
    _ = LaunchRestorationApplication.shared
    LaunchDocumentRestoration.hydrateAsync(in: .standard)
    var environment = DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: initialLanguage)
    environment["applicationLanguagesBeforeBootstrap"] = preBootstrapAppLanguages
    preference.startDiagnosticSession(environment: environment)
    DiagnosticEnvironment.refreshAsync(languagePreference: initialLanguage) { refreshed in
        var updates: [String: String] = [:]
        if let appLangs = refreshed["applicationLanguages"] {
            // R59 H-F15: Update ONLY post-bootstrap `applicationLanguages`; never overwrite
            // `applicationLanguagesBeforeBootstrap` with the post-bootstrap domain value!
            updates["applicationLanguages"] = appLangs
        }
        if let globalLangs = refreshed["globalLanguages"] {
            updates["globalLanguages"] = globalLangs
        }
        preference.mergeStartupDiagnosticEnvironment(updates)
    }
    MarkdownApp.main()
}
