import AppKit

// Strictly route mutually exclusive CLI modes before any side effects occur.
switch CLIArgumentRouter.parse(CommandLine.arguments) {
case .invalid(let message, let mode):
    fputs(CLIErrorGuidance.formatInvalidInvocation(message: message, mode: mode), stderr)
    exit(2)

case .defaultMDState:
    let data = try JSONSerialization.data(withJSONObject: QuickLookRegistration.editorState(), options: [.sortedKeys])
    FileHandle.standardOutput.write(data)
    exit(0)

case .repairQuickLook(let editorStateJSON):
    var editors: [String: String]?
    if let json = editorStateJSON {
        guard let data = json.data(using: .utf8),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              QuickLookRegistration.validEditorState(state) else {
            fputs("""
            Error: invalid --editor-state value.
            Expected a JSON object mapping Markdown UTIs (net.daringfireball.markdown, public.markdown, net.ia.markdown) to valid bundle identifiers.
            Next step: generate a valid snapshot with `FluxMarkdown --default-md-state`, or omit `--editor-state` to preserve the current default editors automatically.

            """, stderr)
            exit(2)
        }
        editors = state
    }
    let result = QuickLookRegistration.repairCurrentApp(editors: editors)
    for error in result.errors { FileHandle.standardError.write(Data((error + "\n").utf8)) }
    for warning in result.warnings { FileHandle.standardError.write(Data((warning + "\n").utf8)) }
    if !result.succeeded {
        FileHandle.standardError.write(Data(CLIErrorGuidance.formatQuickLookRepairFailure(result: result).utf8))
    }
    exit(result.succeeded ? 0 : 1)

case .quickLookDiagnostics:
    print(QuickLookRegistration.diagnosticSummary())
    exit(0)

case .quickLookSelfTest(let probeToken):
    LocalizationManager.bootstrapInProcess(initialPreference: AppearancePreference.readOnlyUILanguage())
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    DispatchQueue.main.async {
        QuickLookSelfTest.shared.start(probeToken: probeToken) { passed in
            print("quicklook_preview=\(passed ? "rendered" : "unconfirmed")")
            if !passed {
                FileHandle.standardError.write(Data(CLIErrorGuidance.formatQuickLookSelfTestUnconfirmed().utf8))
            }
            exit(passed ? 0 : 1)
        }
    }
    app.run()

case .exportPDF(let inputPath, let outputPath):
    LocalizationManager.bootstrapInProcess(initialPreference: AppearancePreference.readOnlyUILanguage())
    // Preserve raw CLI path strings without Foundation's lexical `symlink/..` collapse (H6-01),
    // and arm the wall-clock deadline before AppKit startup and async POSIX path resolution.
    let exporter = CLIExporter(
        rawInputPath: inputPath,
        rawOutputPath: outputPath,
        currentDirectory: FileManager.default.currentDirectoryPath
    )
    exporter.armWallClockDeadline()
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    DispatchQueue.main.async {
        exporter.run()
    }
    withExtendedLifetime(exporter) {
        app.run()
    }

case .registerOnly:
    AppDelegate.isRegisterOnlyLaunch = true
    LocalizationManager.bootstrapInProcess(initialPreference: AppearancePreference.readOnlyUILanguage())
    _ = LaunchRestorationApplication.shared
    MarkdownApp.main()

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
