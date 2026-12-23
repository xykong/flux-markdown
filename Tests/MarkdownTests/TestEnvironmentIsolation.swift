import Foundation
import XCTest

/// Shared test isolation guard that replaces EVERY global preference, language,
/// update-diagnostics, Quick Look, magnification, and attachment directory provider
/// with disposable per-test storage so XCTests can never initialize or mutate live user state (B7-33, B8-01, B8-19).
final class TestEnvironmentIsolationGuard {
    let rootDirectory: URL
    let attachmentJobsDirectory: URL
    let attachmentStagingDirectory: URL
    let suiteName: String
    let defaults: UserDefaults
    let preference: AppearancePreference
    let updateDiagnostics: UpdateDiagnostics

    private let savedPrefProvider: () -> AppearancePreference
    private let savedLanguageProvider: () -> String
    private let savedUpdateDiagProvider: () -> UpdateDiagnostics
    private let savedAttachmentJobsDir: URL?
    private let savedAttachmentStagingDir: URL?
    private let savedQLPrefProvider: () -> AppearancePreference
    private let savedQLLocBootstrapper: (String) -> Void
    private let savedMagnifyingPrefProvider: () -> AppearancePreference
    private let savedQLLedgerURL: URL?
    private let savedQLGlobalLockURL: URL?
    private let savedMaterialSpillDir: URL?

    enum IsolationSetupError: Error, Equatable {
        case directoryCreationFailed(String)
        case defaultsSuiteUnavailable(String)
    }

    /// B22-72: Fail deterministically if either the disposable temp directory or isolated UserDefaults
    /// suite cannot be created; NEVER fall back to the shared process defaults domain!
    static func createIsolatedStorage(
        label: String,
        baseDirectory: URL = FileManager.default.temporaryDirectory,
        defaultsFactory: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) throws -> (root: URL, suiteName: String, defaults: UserDefaults) {
        let uuid = UUID().uuidString
        let root = baseDirectory.appendingPathComponent("flux-test-iso-\(label)-\(uuid)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            throw IsolationSetupError.directoryCreationFailed(error.localizedDescription)
        }
        let suiteName = "flux.test.iso.\(label).\(uuid)"
        guard let localDefaults = defaultsFactory(suiteName) else {
            try? FileManager.default.removeItem(at: root)
            throw IsolationSetupError.defaultsSuiteUnavailable(suiteName)
        }
        return (root, suiteName, localDefaults)
    }

    init(label: String = "isolated") {
        let created: (root: URL, suiteName: String, defaults: UserDefaults)
        do {
            created = try Self.createIsolatedStorage(label: label)
        } catch {
            preconditionFailure("TestEnvironmentIsolationGuard setup failed before installing global providers: \(error)")
        }
        let root = created.root
        let jobsDir = root.appendingPathComponent("jobs", isDirectory: true)
        let stagingDir = root.appendingPathComponent("staging", isDirectory: true)
        self.rootDirectory = root
        self.attachmentJobsDirectory = jobsDir
        self.attachmentStagingDirectory = stagingDir
        self.suiteName = created.suiteName
        let localDefaults = created.defaults
        self.defaults = localDefaults

        let store = SharedPreferenceStore(
            fileURL: root.appendingPathComponent("shared-preferences.plist"),
            alwaysReload: false
        )
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        self.preference = pref
        self.updateDiagnostics = UpdateDiagnostics(defaults: localDefaults)

        self.savedPrefProvider = ErrorFeedback.preferenceProvider
        self.savedLanguageProvider = DiagnosticEnvironment.defaultLanguageProvider
        self.savedUpdateDiagProvider = ErrorFeedback.updateDiagnosticsProvider
        self.savedAttachmentJobsDir = FeedbackAttachmentJob.directoryOverride
        self.savedAttachmentStagingDir = IncidentDraft.attachmentDirectoryOverride
        self.savedQLPrefProvider = PreviewViewController.defaultAppearancePreferencesProvider
        self.savedQLLocBootstrapper = PreviewViewController.localizationBootstrapper
        self.savedMagnifyingPrefProvider = NativeMagnifyingWebView.defaultAppearancePreferencesProvider
        self.savedQLLedgerURL = QuickLookRegistration.defaultLedgerURLForTesting
        self.savedQLGlobalLockURL = QuickLookRegistration.globalRepairLockURLForTesting
        self.savedMaterialSpillDir = FeedbackMaterialWindow.spillDirectoryForTesting

        ErrorFeedback.preferenceProvider = { pref }
        DiagnosticEnvironment.defaultLanguageProvider = { pref.uiLanguage }
        ErrorFeedback.updateDiagnosticsProvider = { [weak updateDiagnostics = self.updateDiagnostics] in
            updateDiagnostics ?? UpdateDiagnostics(defaults: localDefaults)
        }
        FeedbackAttachmentJob.directoryOverride = jobsDir
        IncidentDraft.attachmentDirectoryOverride = stagingDir
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
        NativeMagnifyingWebView.defaultAppearancePreferencesProvider = { pref }
        QuickLookRegistration.defaultLedgerURLForTesting = root.appendingPathComponent("QuickLookRepairLedger.json")
        QuickLookRegistration.globalRepairLockURLForTesting = root.appendingPathComponent("QuickLookRepairGlobal.lock")
        FeedbackMaterialWindow.spillDirectoryForTesting = root.appendingPathComponent("FeedbackMaterialSpill", isDirectory: true)
    }

    func tearDown() {
        ErrorFeedback.preferenceProvider = savedPrefProvider
        DiagnosticEnvironment.defaultLanguageProvider = savedLanguageProvider
        ErrorFeedback.updateDiagnosticsProvider = savedUpdateDiagProvider
        FeedbackAttachmentJob.directoryOverride = savedAttachmentJobsDir
        IncidentDraft.attachmentDirectoryOverride = savedAttachmentStagingDir
        PreviewViewController.defaultAppearancePreferencesProvider = savedQLPrefProvider
        PreviewViewController.localizationBootstrapper = savedQLLocBootstrapper
        NativeMagnifyingWebView.defaultAppearancePreferencesProvider = savedMagnifyingPrefProvider
        QuickLookRegistration.defaultLedgerURLForTesting = savedQLLedgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = savedQLGlobalLockURL
        FeedbackMaterialWindow.spillDirectoryForTesting = savedMaterialSpillDir
        UserDefaults().removePersistentDomain(forName: suiteName)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDirectory.path)
        try? FileManager.default.removeItem(at: rootDirectory)
    }
}

/// B22-71: Shared bounded subprocess helper that captures stdout/stderr via disposable temp files
/// (avoiding pipe-buffer deadlocks), feeds optional stdin from a file, enforces a finite monotonic
/// deadline, and terminates + reaps timed-out children before removing temporary files.
struct BoundedSubprocessResult {
    let terminationStatus: Int32
    let timedOut: Bool
    let stdout: Data
    let stderr: Data

    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

func runBoundedSubprocess(
    executable: String,
    arguments: [String],
    currentDirectory: URL? = nil,
    environment: [String: String]? = nil,
    stdinData: Data? = nil,
    timeout: TimeInterval = 30.0
) throws -> BoundedSubprocessResult {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("flux-subproc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    let outURL = tmpDir.appendingPathComponent("stdout.bin")
    let errURL = tmpDir.appendingPathComponent("stderr.bin")
    let inURL = tmpDir.appendingPathComponent("stdin.bin")
    FileManager.default.createFile(atPath: outURL.path, contents: Data())
    FileManager.default.createFile(atPath: errURL.path, contents: Data())
    let outHandle = try FileHandle(forWritingTo: outURL)
    let errHandle = try FileHandle(forWritingTo: errURL)
    var inHandle: FileHandle?
    if let stdinData {
        try stdinData.write(to: inURL)
        inHandle = try FileHandle(forReadingFrom: inURL)
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = arguments
    if let currentDirectory { proc.currentDirectoryURL = currentDirectory }
    if let environment { proc.environment = environment }
    proc.standardOutput = outHandle
    proc.standardError = errHandle
    proc.standardInput = inHandle ?? FileHandle.nullDevice

    var timedOut = false
    defer {
        try? outHandle.close()
        try? errHandle.close()
        try? inHandle?.close()
        if proc.isRunning {
            proc.terminate()
            let termDeadline = Date().addingTimeInterval(1.0)
            while proc.isRunning && Date() < termDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
            proc.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: tmpDir)
    }

    try proc.run()
    let deadline = Date().addingTimeInterval(max(0.05, timeout))
    while proc.isRunning && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    if proc.isRunning {
        timedOut = true
        proc.terminate()
        let termDeadline = Date().addingTimeInterval(1.5)
        while proc.isRunning && Date() < termDeadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
    }
    proc.waitUntilExit()
    try? outHandle.close()
    try? errHandle.close()
    try? inHandle?.close()

    let outData = (try? Data(contentsOf: outURL)) ?? Data()
    let errData = (try? Data(contentsOf: errURL)) ?? Data()
    return BoundedSubprocessResult(
        terminationStatus: timedOut ? 124 : proc.terminationStatus,
        timedOut: timedOut,
        stdout: outData,
        stderr: errData
    )
}
