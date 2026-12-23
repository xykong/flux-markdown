import Darwin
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

/// B22-71 & B23-37: Shared bounded subprocess helper that captures stdout/stderr via disposable
/// temp files (avoiding pipe-buffer deadlocks), feeds optional stdin from a file, launches the
/// child in its own POSIX process group (`POSIX_SPAWN_SETPGROUP`), enforces a finite monotonic
/// deadline (`DispatchTime.now().uptimeNanoseconds`), escalates bounded TERM -> KILL -> reap
/// against the entire process group (including surviving descendants after a zero-exit leader),
/// and preserves unresolved evidence on disk without deleting the workspace if cleanup cannot
/// confirm group emptiness.
struct BoundedSubprocessResult {
    let terminationStatus: Int32
    let timedOut: Bool
    let stdout: Data
    let stderr: Data
    let killedSurvivingDescendants: Bool
    let unresolvedOwnership: Bool
    let preservedEvidenceDirectory: URL?

    init(
        terminationStatus: Int32,
        timedOut: Bool,
        stdout: Data,
        stderr: Data,
        killedSurvivingDescendants: Bool = false,
        unresolvedOwnership: Bool = false,
        preservedEvidenceDirectory: URL? = nil
    ) {
        self.terminationStatus = terminationStatus
        self.timedOut = timedOut
        self.stdout = stdout
        self.stderr = stderr
        self.killedSurvivingDescendants = killedSurvivingDescendants
        self.unresolvedOwnership = unresolvedOwnership
        self.preservedEvidenceDirectory = preservedEvidenceDirectory
    }

    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

private func monotonicDeadlineNanos(after seconds: TimeInterval) -> UInt64 {
    let clamped = max(0.01, seconds.isFinite ? seconds : 0.01)
    let deltaNanos = UInt64(clamped * 1_000_000_000.0)
    let (deadline, overflow) = DispatchTime.now().uptimeNanoseconds.addingReportingOverflow(deltaNanos)
    return overflow ? UInt64.max : deadline
}

private func processGroupIsAlive(_ pgid: pid_t) -> Bool {
    guard pgid > 0 else { return false }
    if kill(-pgid, 0) == 0 { return true }
    return errno == EPERM
}

private func pollLeaderReaped(_ pid: pid_t, reaped: inout Bool, rawStatus: inout Int32) -> Bool {
    if reaped { return true }
    let wp = waitpid(pid, &rawStatus, WNOHANG)
    if wp == pid {
        reaped = true
        return true
    }
    if wp == -1 && errno == ECHILD {
        reaped = true
        return true
    }
    return false
}

private func decodeWaitStatus(_ rawStatus: Int32) -> Int32 {
    let low7 = rawStatus & 0x7f
    if low7 == 0 {
        return (rawStatus >> 8) & 0xff
    }
    if low7 != 0x7f {
        return 128 + low7
    }
    return 1
}

func runBoundedSubprocess(
    executable: String,
    arguments: [String],
    currentDirectory: URL? = nil,
    environment: [String: String]? = nil,
    stdinData: Data? = nil,
    timeout: TimeInterval = 30.0,
    termGrace: TimeInterval = 1.0,
    killGrace: TimeInterval = 1.5
) throws -> BoundedSubprocessResult {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("flux-subproc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    let outURL = tmpDir.appendingPathComponent("stdout.bin")
    let errURL = tmpDir.appendingPathComponent("stderr.bin")
    let inURL = tmpDir.appendingPathComponent("stdin.bin")
    FileManager.default.createFile(atPath: outURL.path, contents: Data())
    FileManager.default.createFile(atPath: errURL.path, contents: Data())
    let stdinPath: String
    if let stdinData {
        try stdinData.write(to: inURL)
        stdinPath = inURL.path
    } else {
        stdinPath = "/dev/null"
    }

    var fileActions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&fileActions) == 0 else {
        try? FileManager.default.removeItem(at: tmpDir)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { posix_spawn_file_actions_destroy(&fileActions) }

    let openInRc = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, stdinPath, O_RDONLY, 0)
    let openOutRc = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, outURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    let openErrRc = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, errURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    if openInRc != 0 || openOutRc != 0 || openErrRc != 0 {
        try? FileManager.default.removeItem(at: tmpDir)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(openInRc != 0 ? openInRc : (openOutRc != 0 ? openOutRc : openErrRc)))
    }
    if let currentDirectory {
        let chdirRc = posix_spawn_file_actions_addchdir_np(&fileActions, currentDirectory.path)
        if chdirRc != 0 {
            try? FileManager.default.removeItem(at: tmpDir)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(chdirRc))
        }
    }

    var spawnAttr: posix_spawnattr_t?
    guard posix_spawnattr_init(&spawnAttr) == 0 else {
        try? FileManager.default.removeItem(at: tmpDir)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { posix_spawnattr_destroy(&spawnAttr) }

    let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
    _ = posix_spawnattr_setflags(&spawnAttr, flags)
    _ = posix_spawnattr_setpgroup(&spawnAttr, 0)

    let argvStrings = [executable] + arguments
    var argvPointers: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
    argvPointers.append(nil)
    defer {
        for ptr in argvPointers { if let ptr { free(ptr) } }
    }

    let envMap = environment ?? ProcessInfo.processInfo.environment
    var envPointers: [UnsafeMutablePointer<CChar>?] = envMap.map { strdup("\($0.key)=\($0.value)") }
    envPointers.append(nil)
    defer {
        for ptr in envPointers { if let ptr { free(ptr) } }
    }

    var childPid: pid_t = 0
    let spawnRc = posix_spawn(&childPid, executable, &fileActions, &spawnAttr, &argvPointers, &envPointers)
    guard spawnRc == 0, childPid > 0 else {
        try? FileManager.default.removeItem(at: tmpDir)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(spawnRc))
    }

    var leaderReaped = false
    var rawStatus: Int32 = 0
    var timedOut = false
    var killedSurvivingDescendants = false
    var unresolvedOwnership = false

    let mainDeadline = monotonicDeadlineNanos(after: max(0.05, timeout))
    while !pollLeaderReaped(childPid, reaped: &leaderReaped, rawStatus: &rawStatus)
        && DispatchTime.now().uptimeNanoseconds < mainDeadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    if !leaderReaped {
        timedOut = true
    }

    // If the leader exited before deadline, give a brief monotonic grace for normal kernel group
    // teardown; any process still alive in `-childPid` is an unsupervised descendant and MUST be
    // terminated and reaped before returning so delayed children cannot mutate fixtures afterwards!
    if leaderReaped && !timedOut && processGroupIsAlive(childPid) {
        let exitTeardownGrace = monotonicDeadlineNanos(after: 0.02)
        while processGroupIsAlive(childPid) && DispatchTime.now().uptimeNanoseconds < exitTeardownGrace {
            Thread.sleep(forTimeInterval: 0.005)
        }
        if processGroupIsAlive(childPid) {
            killedSurvivingDescendants = true
        }
    }

    if !leaderReaped || processGroupIsAlive(childPid) {
        _ = kill(-childPid, SIGTERM)
        let termDeadline = monotonicDeadlineNanos(after: max(0.05, termGrace))
        while (!pollLeaderReaped(childPid, reaped: &leaderReaped, rawStatus: &rawStatus) || processGroupIsAlive(childPid))
            && DispatchTime.now().uptimeNanoseconds < termDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if !leaderReaped || processGroupIsAlive(childPid) {
            _ = kill(-childPid, SIGKILL)
            let killDeadline = monotonicDeadlineNanos(after: max(0.05, killGrace))
            while (!pollLeaderReaped(childPid, reaped: &leaderReaped, rawStatus: &rawStatus) || processGroupIsAlive(childPid))
                && DispatchTime.now().uptimeNanoseconds < killDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        if !leaderReaped || processGroupIsAlive(childPid) {
            unresolvedOwnership = true
        }
    }

    let outData = (try? Data(contentsOf: outURL)) ?? Data()
    let errData = (try? Data(contentsOf: errURL)) ?? Data()

    if unresolvedOwnership {
        let record: [String: Any] = [
            "executable": executable,
            "pid": Int(childPid),
            "pgid": Int(childPid),
            "timedOut": timedOut,
            "leaderReaped": leaderReaped,
            "groupAlive": processGroupIsAlive(childPid),
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) {
            try? jsonData.write(to: tmpDir.appendingPathComponent("unresolved-ownership.json"))
        }
        return BoundedSubprocessResult(
            terminationStatus: 125,
            timedOut: timedOut,
            stdout: outData,
            stderr: errData,
            killedSurvivingDescendants: killedSurvivingDescendants,
            unresolvedOwnership: true,
            preservedEvidenceDirectory: tmpDir
        )
    }

    try? FileManager.default.removeItem(at: tmpDir)
    let exitCode: Int32 = timedOut ? 124 : decodeWaitStatus(rawStatus)
    return BoundedSubprocessResult(
        terminationStatus: exitCode,
        timedOut: timedOut,
        stdout: outData,
        stderr: errData,
        killedSurvivingDescendants: killedSurvivingDescendants,
        unresolvedOwnership: false,
        preservedEvidenceDirectory: nil
    )
}
