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
    exit(result.succeeded ? 0 : 1)

case .quickLookDiagnostics:
    print(QuickLookRegistration.diagnosticSummary())
    exit(0)

case .quickLookSelfTest(let probeToken):
    LocalizationManager.bootstrap(initialPreference: AppearancePreference.shared.uiLanguage)
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    DispatchQueue.main.async {
        QuickLookSelfTest.shared.start(probeToken: probeToken) { passed in
            print("quicklook_preview=\(passed ? "rendered" : "unconfirmed")")
            exit(passed ? 0 : 1)
        }
    }
    app.run()

case .exportPDF(let inputPath, let outputPath):
    LocalizationManager.bootstrap(initialPreference: AppearancePreference.shared.uiLanguage)
    // Construct file URLs with explicit `isDirectory: false` to avoid blocking stat I/O on slow volumes,
    // and arm the wall-clock deadline before AppKit startup and async path resolution.
    let rawInputURL = URL(fileURLWithPath: inputPath, isDirectory: false)
    let outputURL = outputPath.map { URL(fileURLWithPath: $0, isDirectory: false).standardizedFileURL }
        ?? rawInputURL.standardizedFileURL.deletingPathExtension().appendingPathExtension("pdf")
    let exporter = CLIExporter(rawInputURL: rawInputURL, outputURL: outputURL)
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
    LocalizationManager.bootstrap(initialPreference: AppearancePreference.shared.uiLanguage)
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
