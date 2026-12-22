import AppKit

private final class RegisterOnlyAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // B14-14: Emit per-run completion acknowledgment on stdout once AppKit launch succeeds so
        // scripts/install.sh (`open -W -n -g -o ... --env FLUX_REGISTER_ONLY_ACK_TOKEN=...`)
        // confirms real host startup in a sandbox-safe way instead of trusting launcher dispatch alone.
        let env = ProcessInfo.processInfo.environment
        if let token = env["FLUX_REGISTER_ONLY_ACK_TOKEN"], !token.isEmpty {
            FileHandle.standardOutput.write(Data("flux_register_only_ack=\(token)\n".utf8))
            fflush(stdout)
        }
        NSApplication.shared.terminate(nil)
    }
}

// Strictly route mutually exclusive CLI modes before any side effects occur.
switch CLIArgumentRouter.parse(CommandLine.arguments) {
case .invalid(let message, let mode):
    let lang = AppearancePreference.readOnlyUILanguage()
    fputs(CLIErrorGuidance.formatInvalidInvocation(message: message, mode: mode, languagePreference: lang), stderr)
    exit(2)

case .defaultMDState:
    let data = try JSONSerialization.data(withJSONObject: QuickLookRegistration.editorState(), options: [.sortedKeys])
    FileHandle.standardOutput.write(data)
    exit(0)

case .repairQuickLook(let editorStateJSON):
    let lang = AppearancePreference.readOnlyUILanguage()
    LocalizationManager.bootstrapInProcess(initialPreference: lang)
    var editors: [String: String]?
    if let json = editorStateJSON {
        guard let data = json.data(using: .utf8),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              QuickLookRegistration.validEditorState(state) else {
            // Use localized validation-stage Quick Look incident guidance without echoing supplied JSON (H10-29).
            fputs(CLIErrorGuidance.formatInvalidEditorState(languagePreference: lang), stderr)
            exit(2)
        }
        editors = state
    }
    let result = QuickLookRegistration.repairCurrentApp(editors: editors)
    FileHandle.standardOutput.write(Data("editor_verification=\(result.editorVerificationStatus.rawValue)\n".utf8))
    for error in result.errors { FileHandle.standardError.write(Data((error + "\n").utf8)) }
    for warning in result.warnings { FileHandle.standardError.write(Data((warning + "\n").utf8)) }
    if !result.succeeded {
        FileHandle.standardError.write(Data(CLIErrorGuidance.formatQuickLookRepairFailure(result: result, languagePreference: lang).utf8))
    } else if !result.warnings.isEmpty {
        // Keep exit 0 and machine-readable warning tokens while providing actionable warning guidance and report link (H9-41).
        FileHandle.standardError.write(Data(CLIErrorGuidance.formatQuickLookRepairWarnings(result: result, languagePreference: lang).utf8))
    }
    exit(result.succeeded ? 0 : 1)

case .quickLookDiagnostics:
    print(QuickLookRegistration.diagnosticSummary())
    exit(0)

case .quickLookSelfTest(let probeToken):
    let lang = AppearancePreference.readOnlyUILanguage()
    LocalizationManager.bootstrapInProcess(initialPreference: lang)
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    DispatchQueue.main.async {
        QuickLookSelfTest.shared.startWithOutcome(probeToken: probeToken) { outcome in
            let formatted = CLIErrorGuidance.formatQuickLookSelfTestResult(outcome: outcome, languagePreference: lang)
            FileHandle.standardOutput.write(Data(formatted.stdout.utf8))
            if !formatted.stderr.isEmpty {
                FileHandle.standardError.write(Data(formatted.stderr.utf8))
            }
            exit(formatted.exitCode)
        }
    }
    app.run()

case .exportPDF(let inputPath, let outputPath):
    // Arm the wall-clock deadline BEFORE any shared-preference I/O or AppKit startup so a
    // blocked preferences reader is still bounded by the export timeout (H8-09).
    let exporter = CLIExporter(
        rawInputPath: inputPath,
        rawOutputPath: outputPath,
        currentDirectory: FileManager.default.currentDirectoryPath
    )
    exporter.armWallClockDeadline()
    exporter.installTerminationSignalHandlers()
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
    let applicationLanguagesBeforeBootstrap = DiagnosticEnvironment.applicationLanguages()

    // Install the runtime localization swizzle and apply the persisted language
    // preference before any view, menu or scene is built.
    LocalizationManager.bootstrap(initialPreference: AppearancePreference.shared.uiLanguage)

    // Install the AppKit restore override before SwiftUI creates its application singleton.
    _ = LaunchRestorationApplication.shared
    let preference = AppearancePreference.shared
    var environment = DiagnosticEnvironment.current()
    environment["applicationLanguagesBeforeBootstrap"] = applicationLanguagesBeforeBootstrap
    preference.history?.startSession(settings: preference.diagnosticSettings, environment: environment)
    MarkdownApp.main()
}
