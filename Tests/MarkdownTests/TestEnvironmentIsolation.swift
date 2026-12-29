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
    let readingJourneyStore: ReadingJourneyStore

    private let savedPrefProvider: () -> AppearancePreference
    private let savedLanguageProvider: () -> String
    private let savedUpdateDiagProvider: () -> UpdateDiagnostics
    private let savedAttachmentJobsDir: URL?
    private let savedAttachmentStagingDir: URL?
    private let savedQLPrefProvider: () -> AppearancePreference
    private let savedQLLocBootstrapper: (String) -> Void
    private let savedMagnifyingPrefProvider: () -> AppearancePreference
    private let savedQLLedgerURL: URL?
    private let savedQLLedgerEnv: String?
    private let savedQLGlobalLockURL: URL?
    private let savedMaterialSpillDir: URL?
    private let savedReadingJourneyStore: ReadingJourneyStore?
    private let savedRecentDocumentHistory: RecentDocumentHistory?
    let recentDocumentHistory: RecentDocumentHistory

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

    /// R45 F-18: Throwing initializer ensures recoverable storage or UserDefaults allocation
    /// errors fail the test cleanly via `setUpWithError()` / throwing test methods instead of
    /// trapping the entire XCTest runner process with `preconditionFailure`, while keeping
    /// isolation mandatory (global providers are installed ONLY after allocation succeeds).
    init(
        label: String = "isolated",
        baseDirectory: URL = FileManager.default.temporaryDirectory,
        defaultsFactory: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) throws {
        let created = try Self.createIsolatedStorage(
            label: label,
            baseDirectory: baseDirectory,
            defaultsFactory: defaultsFactory
        )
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
        let journeyStore = ReadingJourneyStore(defaults: localDefaults)
        self.readingJourneyStore = journeyStore
        let recentHistory = RecentDocumentHistory(defaults: localDefaults)
        self.recentDocumentHistory = recentHistory

        self.savedPrefProvider = ErrorFeedback.preferenceProvider
        self.savedLanguageProvider = DiagnosticEnvironment.defaultLanguageProvider
        self.savedUpdateDiagProvider = ErrorFeedback.updateDiagnosticsProvider
        self.savedAttachmentJobsDir = FeedbackAttachmentJob.directoryOverride
        self.savedAttachmentStagingDir = IncidentDraft.attachmentDirectoryOverride
        self.savedQLPrefProvider = PreviewViewController.defaultAppearancePreferencesProvider
        self.savedQLLocBootstrapper = PreviewViewController.localizationBootstrapper
        self.savedMagnifyingPrefProvider = NativeMagnifyingWebView.defaultAppearancePreferencesProvider
        self.savedQLLedgerURL = QuickLookRegistration.defaultLedgerURLForTesting
        self.savedQLLedgerEnv = getenv("FLUX_QL_CHANGE_LEDGER").map { String(cString: $0) }
        self.savedQLGlobalLockURL = QuickLookRegistration.globalRepairLockURLForTesting
        self.savedMaterialSpillDir = FeedbackMaterialWindow.spillDirectoryForTesting
        self.savedReadingJourneyStore = ReadingJourneyStore.sharedOverrideForTesting
        self.savedRecentDocumentHistory = RecentDocumentHistory.sharedOverrideForTesting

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
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        QuickLookRegistration.defaultLedgerURLForTesting = root.appendingPathComponent("QuickLookRepairLedger.json")
        QuickLookRegistration.globalRepairLockURLForTesting = root.appendingPathComponent("QuickLookRepairGlobal.lock")
        FeedbackMaterialWindow.spillDirectoryForTesting = root.appendingPathComponent("FeedbackMaterialSpill", isDirectory: true)
        ReadingJourneyStore.sharedOverrideForTesting = journeyStore
        RecentDocumentHistory.sharedOverrideForTesting = recentHistory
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
        if let prevLedgerEnv = savedQLLedgerEnv {
            setenv("FLUX_QL_CHANGE_LEDGER", prevLedgerEnv, 1)
        } else {
            unsetenv("FLUX_QL_CHANGE_LEDGER")
        }
        QuickLookRegistration.globalRepairLockURLForTesting = savedQLGlobalLockURL
        FeedbackMaterialWindow.spillDirectoryForTesting = savedMaterialSpillDir
        ReadingJourneyStore.sharedOverrideForTesting = savedReadingJourneyStore
        RecentDocumentHistory.sharedOverrideForTesting = savedRecentDocumentHistory
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDirectory.path)
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    /// R46 F-10: Safely tear down an optional `TestEnvironmentIsolationGuard` when `setUpWithError()`
    /// may have thrown before assigning the guard, ensuring neither localization reset nor
    /// `tearDown()` ever force-unwraps `nil` or touches live `UserDefaults.standard`.
    static func tearDownIfPresent(
        _ guardRef: inout TestEnvironmentIsolationGuard?,
        resetLocalization: Bool = true,
        extraCleanup: ((TestEnvironmentIsolationGuard) -> Void)? = nil
    ) {
        guard let active = guardRef else { return }
        guardRef = nil
        extraCleanup?(active)
        if resetLocalization {
            LocalizationManager.resetForTesting(defaults: active.defaults)
        }
        active.tearDown()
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
    let leaderReaped: Bool
    let statusUnavailable: Bool
    let stdoutExceededLimit: Bool
    let stderrExceededLimit: Bool
    let outputReadError: String?

    init(
        terminationStatus: Int32,
        timedOut: Bool,
        stdout: Data,
        stderr: Data,
        killedSurvivingDescendants: Bool = false,
        unresolvedOwnership: Bool = false,
        preservedEvidenceDirectory: URL? = nil,
        leaderReaped: Bool = true,
        statusUnavailable: Bool = false,
        stdoutExceededLimit: Bool = false,
        stderrExceededLimit: Bool = false,
        outputReadError: String? = nil
    ) {
        self.terminationStatus = terminationStatus
        self.timedOut = timedOut
        self.stdout = stdout
        self.stderr = stderr
        self.killedSurvivingDescendants = killedSurvivingDescendants
        self.unresolvedOwnership = unresolvedOwnership
        self.preservedEvidenceDirectory = preservedEvidenceDirectory
        self.leaderReaped = leaderReaped
        self.statusUnavailable = statusUnavailable
        self.stdoutExceededLimit = stdoutExceededLimit
        self.stderrExceededLimit = stderrExceededLimit
        self.outputReadError = outputReadError
    }

    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

internal func monotonicDeadlineNanos(after seconds: TimeInterval, from startNanos: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64 {
    let clamped = max(0.01, seconds.isFinite ? seconds : 0.01)
    // B33-46: Saturate before Double -> UInt64 conversion so oversized finite budgets (such as
    // 20_000_000_000 seconds -> 2e19 ns > UInt64.max) NEVER trap with integer overflow!
    let maxConvertibleSeconds = Double(UInt64.max / 1_000_000_000) - 1.0
    if clamped >= maxConvertibleSeconds {
        return UInt64.max
    }
    let deltaDouble = clamped * 1_000_000_000.0
    guard deltaDouble.isFinite, deltaDouble < Double(UInt64.max) else {
        return UInt64.max
    }
    let deltaNanos = UInt64(deltaDouble)
    let (deadline, overflow) = startNanos.addingReportingOverflow(deltaNanos)
    return overflow ? UInt64.max : deadline
}

/// B24-43 & B25-45: Testable monotonic deadline, wait-status integrity, and group-quiescence
/// coordinator shared by `runBoundedSubprocess`.
internal enum LeaderPollResult: Equatable {
    case running
    case exited(Int32)
    case statusUnavailable
}

internal struct BoundedWaitOutcome {
    let terminationStatus: Int32
    let timedOut: Bool
    let killedSurvivingDescendants: Bool
    let unresolvedOwnership: Bool
    let leaderReaped: Bool
    let statusUnavailable: Bool

    init(
        terminationStatus: Int32,
        timedOut: Bool,
        killedSurvivingDescendants: Bool,
        unresolvedOwnership: Bool,
        leaderReaped: Bool,
        statusUnavailable: Bool = false
    ) {
        self.terminationStatus = terminationStatus
        self.timedOut = timedOut
        self.killedSurvivingDescendants = killedSurvivingDescendants
        self.unresolvedOwnership = unresolvedOwnership
        self.leaderReaped = leaderReaped
        self.statusUnavailable = statusUnavailable
    }
}

internal func evaluateBoundedSubprocessWait(
    mainDeadline: UInt64,
    termGrace: TimeInterval,
    killGrace: TimeInterval,
    nowNanos: () -> UInt64,
    sleepSeconds: (TimeInterval) -> Void,
    pollLeader: () -> Int32?,
    isGroupAlive: () -> Bool,
    sendTerm: () -> Void,
    sendKill: () -> Void
) -> BoundedWaitOutcome {
    evaluateBoundedSubprocessWaitDetailed(
        mainDeadline: mainDeadline,
        termGrace: termGrace,
        killGrace: killGrace,
        nowNanos: nowNanos,
        sleepSeconds: sleepSeconds,
        pollLeader: {
            if let st = pollLeader() {
                return .exited(st)
            }
            return .running
        },
        isGroupAlive: isGroupAlive,
        sendTerm: sendTerm,
        sendKill: sendKill
    )
}

internal func evaluateBoundedSubprocessWaitDetailed(
    mainDeadline: UInt64,
    termGrace: TimeInterval,
    killGrace: TimeInterval,
    nowNanos: () -> UInt64,
    sleepSeconds: (TimeInterval) -> Void,
    pollLeader: () -> LeaderPollResult,
    isGroupAlive: () -> Bool,
    sendTerm: () -> Void,
    sendKill: () -> Void
) -> BoundedWaitOutcome {
    var leaderReaped = false
    var statusObtained = false
    var statusUnavailable = false
    var rawStatus: Int32 = 0
    var timedOut = false
    var killedSurvivingDescendants = false
    var unresolvedOwnership = false

    func checkLeader() -> Bool {
        if leaderReaped { return true }
        switch pollLeader() {
        case .running:
            return false
        case .exited(let st):
            rawStatus = st
            leaderReaped = true
            statusObtained = true
            return true
        case .statusUnavailable:
            leaderReaped = true
            statusObtained = false
            statusUnavailable = true
            return true
        }
    }

    while true {
        if checkLeader() {
            if nowNanos() > mainDeadline {
                timedOut = true
            }
            break
        }
        if nowNanos() >= mainDeadline {
            timedOut = true
            break
        }
        sleepSeconds(0.01)
    }

    // B31-21: Cap natural descendant drain strictly at the remaining mainDeadline (never grant a
    // fresh post-deadline grace window) and recheck deadline expiry after natural exit.
    if leaderReaped && !timedOut && isGroupAlive() {
        let rawGrace = monotonicDeadlineNanos(after: 0.02, from: nowNanos())
        let exitTeardownGrace = min(rawGrace, mainDeadline)
        while isGroupAlive() && nowNanos() < exitTeardownGrace {
            sleepSeconds(0.005)
        }
        let afterDrain = nowNanos()
        if afterDrain > mainDeadline || (isGroupAlive() && afterDrain >= mainDeadline) {
            timedOut = true
        } else if isGroupAlive() {
            killedSurvivingDescendants = true
        }
    }

    if !leaderReaped || isGroupAlive() {
        sendTerm()
        let termDeadline = monotonicDeadlineNanos(after: max(0.05, termGrace), from: nowNanos())
        while (!checkLeader() || isGroupAlive()) && nowNanos() < termDeadline {
            sleepSeconds(0.01)
        }
        if !leaderReaped || isGroupAlive() {
            sendKill()
            let killDeadline = monotonicDeadlineNanos(after: max(0.05, killGrace), from: nowNanos())
            while (!checkLeader() || isGroupAlive()) && nowNanos() < killDeadline {
                sleepSeconds(0.01)
            }
        }
        if !leaderReaped || isGroupAlive() {
            unresolvedOwnership = true
        }
    }

    if unresolvedOwnership {
        return BoundedWaitOutcome(
            terminationStatus: 125,
            timedOut: timedOut,
            killedSurvivingDescendants: killedSurvivingDescendants,
            unresolvedOwnership: true,
            leaderReaped: leaderReaped,
            statusUnavailable: statusUnavailable
        )
    }
    if timedOut {
        return BoundedWaitOutcome(
            terminationStatus: 124,
            timedOut: true,
            killedSurvivingDescendants: killedSurvivingDescendants,
            unresolvedOwnership: false,
            leaderReaped: leaderReaped,
            statusUnavailable: statusUnavailable
        )
    }
    // B25-45: If the child's wait status was lost (e.g., ECHILD), NEVER decode default 0 as exit 0!
    if statusUnavailable || !statusObtained {
        return BoundedWaitOutcome(
            terminationStatus: 125,
            timedOut: false,
            killedSurvivingDescendants: killedSurvivingDescendants,
            unresolvedOwnership: false,
            leaderReaped: leaderReaped,
            statusUnavailable: true
        )
    }
    let exitCode: Int32 = decodeWaitStatus(rawStatus)
    return BoundedWaitOutcome(
        terminationStatus: exitCode,
        timedOut: false,
        killedSurvivingDescendants: killedSurvivingDescendants,
        unresolvedOwnership: false,
        leaderReaped: leaderReaped,
        statusUnavailable: false
    )
}

private func processGroupIsAlive(_ pgid: pid_t) -> Bool {
    guard pgid > 0 else { return false }
    if kill(-pgid, 0) == 0 { return true }
    return errno == EPERM
}

/// B25-45: Poll waitpid retrying EINTR and distinguishing real obtained status from ECHILD/error.
internal func pollLeaderWithWaitCall(
    expectedPid: pid_t,
    waitCall: () -> (pid_t, Int32, Int32)
) -> LeaderPollResult {
    while true {
        let (wp, status, err) = waitCall()
        if wp == expectedPid {
            return .exited(status)
        }
        if wp == 0 {
            return .running
        }
        if wp == -1 && err == EINTR {
            continue
        }
        return .statusUnavailable
    }
}

private func pollLeaderReaped(_ pid: pid_t) -> LeaderPollResult {
    pollLeaderWithWaitCall(expectedPid: pid) {
        var st: Int32 = 0
        errno = 0
        let wp = waitpid(pid, &st, WNOHANG)
        return (wp, st, errno)
    }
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
    killGrace: TimeInterval = 1.5,
    temporaryParentDirectory: URL? = nil,
    writeStdin: ((Data, URL) throws -> Void)? = nil,
    maxStdoutBytes: Int? = 8 * 1024 * 1024,
    maxStderrBytes: Int? = 8 * 1024 * 1024,
    maxBytesPerDrainPass: Int = 256 * 1024,
    configureNonblockingFD: ((Int32) -> Int32)? = nil
) throws -> BoundedSubprocessResult {
    // B24-43, B33-46 & R59 B-F15: Compute ONE absolute monotonic deadline BEFORE spawning and
    // enforce optional stdout/stderr byte budgets DURING execution via nonblocking pipes so an
    // oversized writer is terminated and reaped immediately instead of exhausting disk or RAM!
    let mainDeadline = monotonicDeadlineNanos(after: max(0.05, timeout))
    let parentDir = temporaryParentDirectory ?? FileManager.default.temporaryDirectory
    let tmpDir = parentDir
        .appendingPathComponent("flux-subproc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    var preserveTmpDir = false
    defer {
        if !preserveTmpDir {
            try? FileManager.default.removeItem(at: tmpDir)
        }
    }
    let inURL = tmpDir.appendingPathComponent("stdin.bin")
    let stdinPath: String
    if let stdinData {
        if let writeStdin {
            try writeStdin(stdinData, inURL)
        } else {
            try stdinData.write(to: inURL)
        }
        stdinPath = inURL.path
    } else {
        stdinPath = "/dev/null"
    }

    var outPipe: [Int32] = [-1, -1]
    var errPipe: [Int32] = [-1, -1]
    guard Darwin.pipe(&outPipe) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    guard Darwin.pipe(&errPipe) == 0 else {
        let code = errno
        Darwin.close(outPipe[0]); Darwin.close(outPipe[1])
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    func closePipeEnd(_ fd: inout Int32) {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
    defer {
        closePipeEnd(&outPipe[0]); closePipeEnd(&outPipe[1])
        closePipeEnd(&errPipe[0]); closePipeEnd(&errPipe[1])
    }
    for fd in [outPipe[0], outPipe[1], errPipe[0], errPipe[1]] {
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
    // R60 B-F12: Require nonblocking setup to succeed BEFORE spawning so a silent child can never
    // block the first `read()` indefinitely!
    let setupNonblocking: (Int32) -> Int32 = configureNonblockingFD ?? { readFD in
        let curFlags = fcntl(readFD, F_GETFL)
        if curFlags < 0 { return errno == 0 ? EBADF : errno }
        if fcntl(readFD, F_SETFL, curFlags | O_NONBLOCK) < 0 {
            return errno == 0 ? EIO : errno
        }
        return 0
    }
    for readFD in [outPipe[0], errPipe[0]] {
        let nbErr = setupNonblocking(readFD)
        if nbErr != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(nbErr))
        }
    }

    var fileActions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&fileActions) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { posix_spawn_file_actions_destroy(&fileActions) }

    let openInRc = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, stdinPath, O_RDONLY, 0)
    let dupOutRc = posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
    let dupErrRc = posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], STDERR_FILENO)
    if openInRc != 0 || dupOutRc != 0 || dupErrRc != 0 {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(openInRc != 0 ? openInRc : (dupOutRc != 0 ? dupOutRc : dupErrRc)))
    }
    if let currentDirectory {
        let chdirRc = posix_spawn_file_actions_addchdir_np(&fileActions, currentDirectory.path)
        if chdirRc != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(chdirRc))
        }
    }

    var spawnAttr: posix_spawnattr_t?
    guard posix_spawnattr_init(&spawnAttr) == 0 else {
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

    if DispatchTime.now().uptimeNanoseconds >= mainDeadline {
        return BoundedSubprocessResult(
            terminationStatus: 124,
            timedOut: true,
            stdout: Data(),
            stderr: Data(),
            killedSurvivingDescendants: false,
            unresolvedOwnership: false,
            preservedEvidenceDirectory: nil,
            leaderReaped: true,
            statusUnavailable: false
        )
    }

    var childPid: pid_t = 0
    let spawnRc = posix_spawn(&childPid, executable, &fileActions, &spawnAttr, &argvPointers, &envPointers)
    guard spawnRc == 0, childPid > 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(spawnRc))
    }
    // Close write ends in the parent immediately so EOF is observed as soon as the child group exits!
    closePipeEnd(&outPipe[1])
    closePipeEnd(&errPipe[1])

    var outData = Data()
    var errData = Data()
    var stdoutOverflow = false
    var stderrOverflow = false
    var readErrorMsg: String?
    var chunk = [UInt8](repeating: 0, count: 65_536)

    let passBudget = max(4096, maxBytesPerDrainPass)

    // R60 B-F12: Enforce a per-pass byte budget AND check the active phase's absolute monotonic
    // deadline inside `drainFD` (including on `EINTR`) so a continuously readable stdout can NEVER
    // starve stderr or bypass the phase deadline!
    func drainFD(
        _ fd: inout Int32,
        into buffer: inout Data,
        limit: Int?,
        overflowFlag: inout Bool,
        label: String,
        deadline: UInt64
    ) {
        guard fd >= 0 else { return }
        var passBytes = 0
        while passBytes < passBudget {
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                return
            }
            let remainingPass = passBudget - passBytes
            let toRead = min(chunk.count, remainingPass)
            let n = Darwin.read(fd, &chunk, toRead)
            if n > 0 {
                if let limit {
                    if buffer.count + n > limit {
                        overflowFlag = true
                        closePipeEnd(&fd)
                        return
                    }
                }
                buffer.append(chunk, count: n)
                passBytes += n
            } else if n == 0 {
                closePipeEnd(&fd)
                return
            } else {
                let err = errno
                if err == EINTR {
                    if DispatchTime.now().uptimeNanoseconds >= deadline {
                        return
                    }
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK { return }
                if readErrorMsg == nil {
                    readErrorMsg = "\(label) read failed (errno=\(err))"
                }
                closePipeEnd(&fd)
                return
            }
        }
    }

    func drainPipes(deadline: UInt64) {
        drainFD(&outPipe[0], into: &outData, limit: maxStdoutBytes, overflowFlag: &stdoutOverflow, label: "stdout", deadline: deadline)
        drainFD(&errPipe[0], into: &errData, limit: maxStderrBytes, overflowFlag: &stderrOverflow, label: "stderr", deadline: deadline)
    }

    var leaderReaped = false
    var statusObtained = false
    var statusUnavailable = false
    var rawStatus: Int32 = 0
    var timedOut = false
    var killedSurvivingDescendants = false
    var unresolvedOwnership = false
    var abortedForOutputOverflow = false

    func checkLeader() -> Bool {
        if leaderReaped { return true }
        switch pollLeaderReaped(childPid) {
        case .running:
            return false
        case .exited(let st):
            rawStatus = st
            leaderReaped = true
            statusObtained = true
            return true
        case .statusUnavailable:
            leaderReaped = true
            statusObtained = false
            statusUnavailable = true
            return true
        }
    }

    while true {
        drainPipes(deadline: mainDeadline)
        if stdoutOverflow || stderrOverflow {
            abortedForOutputOverflow = true
            closePipeEnd(&outPipe[0])
            closePipeEnd(&errPipe[0])
            break
        }
        if checkLeader() {
            if DispatchTime.now().uptimeNanoseconds > mainDeadline {
                timedOut = true
            }
            break
        }
        if DispatchTime.now().uptimeNanoseconds >= mainDeadline {
            timedOut = true
            break
        }
        Thread.sleep(forTimeInterval: 0.005)
    }

    if !abortedForOutputOverflow && leaderReaped && !timedOut && processGroupIsAlive(childPid) {
        let rawGrace = monotonicDeadlineNanos(after: 0.02, from: DispatchTime.now().uptimeNanoseconds)
        let exitTeardownGrace = min(rawGrace, mainDeadline)
        while processGroupIsAlive(childPid) && DispatchTime.now().uptimeNanoseconds < exitTeardownGrace {
            drainPipes(deadline: exitTeardownGrace)
            if stdoutOverflow || stderrOverflow {
                abortedForOutputOverflow = true
                closePipeEnd(&outPipe[0])
                closePipeEnd(&errPipe[0])
                break
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        let afterDrain = DispatchTime.now().uptimeNanoseconds
        if !abortedForOutputOverflow {
            if afterDrain > mainDeadline || (processGroupIsAlive(childPid) && afterDrain >= mainDeadline) {
                timedOut = true
            } else if processGroupIsAlive(childPid) {
                killedSurvivingDescendants = true
            }
        }
    }

    if abortedForOutputOverflow || !leaderReaped || processGroupIsAlive(childPid) {
        _ = kill(-childPid, SIGTERM)
        let termDeadline = monotonicDeadlineNanos(after: max(0.05, termGrace), from: DispatchTime.now().uptimeNanoseconds)
        while (!checkLeader() || processGroupIsAlive(childPid)) && DispatchTime.now().uptimeNanoseconds < termDeadline {
            if !abortedForOutputOverflow { drainPipes(deadline: termDeadline) }
            Thread.sleep(forTimeInterval: 0.01)
        }
        if !leaderReaped || processGroupIsAlive(childPid) {
            _ = kill(-childPid, SIGKILL)
            let killDeadline = monotonicDeadlineNanos(after: max(0.05, killGrace), from: DispatchTime.now().uptimeNanoseconds)
            while (!checkLeader() || processGroupIsAlive(childPid)) && DispatchTime.now().uptimeNanoseconds < killDeadline {
                if !abortedForOutputOverflow { drainPipes(deadline: killDeadline) }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        if !leaderReaped || processGroupIsAlive(childPid) {
            unresolvedOwnership = true
        }
    }

    if !abortedForOutputOverflow {
        let finalDrainDeadline = monotonicDeadlineNanos(after: 0.25, from: DispatchTime.now().uptimeNanoseconds)
        while (outPipe[0] >= 0 || errPipe[0] >= 0) && DispatchTime.now().uptimeNanoseconds < finalDrainDeadline {
            let beforeOut = outData.count
            let beforeErr = errData.count
            drainPipes(deadline: finalDrainDeadline)
            if stdoutOverflow || stderrOverflow {
                abortedForOutputOverflow = true
                closePipeEnd(&outPipe[0])
                closePipeEnd(&errPipe[0])
                break
            }
            if outData.count == beforeOut && errData.count == beforeErr {
                break
            }
        }
    }

    if unresolvedOwnership {
        preserveTmpDir = true
        try? outData.write(to: tmpDir.appendingPathComponent("stdout.bin"))
        try? errData.write(to: tmpDir.appendingPathComponent("stderr.bin"))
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
            preservedEvidenceDirectory: tmpDir,
            leaderReaped: leaderReaped,
            statusUnavailable: statusUnavailable,
            stdoutExceededLimit: stdoutOverflow,
            stderrExceededLimit: stderrOverflow,
            outputReadError: readErrorMsg
        )
    }

    if stdoutOverflow || stderrOverflow {
        return BoundedSubprocessResult(
            terminationStatus: 2,
            timedOut: false,
            stdout: outData,
            stderr: errData,
            killedSurvivingDescendants: killedSurvivingDescendants,
            unresolvedOwnership: false,
            preservedEvidenceDirectory: nil,
            leaderReaped: leaderReaped,
            statusUnavailable: statusUnavailable,
            stdoutExceededLimit: stdoutOverflow,
            stderrExceededLimit: stderrOverflow,
            outputReadError: readErrorMsg
        )
    }

    if timedOut {
        return BoundedSubprocessResult(
            terminationStatus: 124,
            timedOut: true,
            stdout: outData,
            stderr: errData,
            killedSurvivingDescendants: killedSurvivingDescendants,
            unresolvedOwnership: false,
            preservedEvidenceDirectory: nil,
            leaderReaped: leaderReaped,
            statusUnavailable: statusUnavailable,
            stdoutExceededLimit: false,
            stderrExceededLimit: false,
            outputReadError: readErrorMsg
        )
    }

    if statusUnavailable || !statusObtained {
        return BoundedSubprocessResult(
            terminationStatus: 125,
            timedOut: false,
            stdout: outData,
            stderr: errData,
            killedSurvivingDescendants: killedSurvivingDescendants,
            unresolvedOwnership: false,
            preservedEvidenceDirectory: nil,
            leaderReaped: leaderReaped,
            statusUnavailable: true,
            stdoutExceededLimit: false,
            stderrExceededLimit: false,
            outputReadError: readErrorMsg
        )
    }

    return BoundedSubprocessResult(
        terminationStatus: decodeWaitStatus(rawStatus),
        timedOut: false,
        stdout: outData,
        stderr: errData,
        killedSurvivingDescendants: killedSurvivingDescendants,
        unresolvedOwnership: false,
        preservedEvidenceDirectory: nil,
        leaderReaped: leaderReaped,
        statusUnavailable: false,
        stdoutExceededLimit: false,
        stderrExceededLimit: false,
        outputReadError: readErrorMsg
    )
}

/// R43 F-16 & R59 B-F15: Shared bounded ZIP extraction helper built on `runBoundedSubprocess` that
/// enforces `maxBytes` and a bounded stderr diagnostic cap DURING subprocess execution, terminates
/// and reaps the group immediately on overflow, and surfaces pipe read errors instead of returning empty `Data()`.
func extractZIPEntryBytesBounded(
    from zipURL: URL,
    entry: String,
    executable: String = "/usr/bin/unzip",
    timeout: TimeInterval = 15.0,
    maxBytes: Int = 2 * 1024 * 1024
) throws -> Data {
    let result = try runBoundedSubprocess(
        executable: executable,
        arguments: ["-p", zipURL.path, entry],
        timeout: timeout,
        maxStdoutBytes: maxBytes,
        maxStderrBytes: 256 * 1024
    )
    if result.unresolvedOwnership {
        throw NSError(
            domain: "ZIPExtract",
            code: 125,
            userInfo: [NSLocalizedDescriptionKey: "unzip -p left unresolved child ownership for '\(entry)'"]
        )
    }
    if result.stdoutExceededLimit {
        throw NSError(
            domain: "ZIPExtract",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Entry '\(entry)' exceeded \(maxBytes)-byte limit during streaming extraction"]
        )
    }
    if result.stderrExceededLimit {
        throw NSError(
            domain: "ZIPExtract",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "unzip -p stderr exceeded diagnostic byte limit for '\(entry)'"]
        )
    }
    if let readErr = result.outputReadError {
        throw NSError(
            domain: "ZIPExtract",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "unzip -p output read failed for '\(entry)': \(readErr)"]
        )
    }
    if result.timedOut {
        throw NSError(
            domain: "ZIPExtract",
            code: 124,
            userInfo: [NSLocalizedDescriptionKey: "unzip -p timed out after \(timeout)s for '\(entry)'"]
        )
    }
    if result.killedSurvivingDescendants || !result.leaderReaped || result.statusUnavailable {
        throw NSError(
            domain: "ZIPExtract",
            code: 126,
            userInfo: [NSLocalizedDescriptionKey: "unzip -p required forced descendant cleanup or had incomplete exit state for '\(entry)'"]
        )
    }
    guard result.terminationStatus == 0 else {
        let errText = String(data: result.stderr, encoding: .utf8) ?? ""
        throw NSError(
            domain: "ZIPExtract",
            code: Int(result.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "unzip -p failed (status=\(result.terminationStatus)) for '\(entry)': \(errText)"]
        )
    }
    if result.stdout.count > maxBytes {
        throw NSError(
            domain: "ZIPExtract",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Entry '\(entry)' exceeded \(maxBytes)-byte limit (got \(result.stdout.count))"]
        )
    }
    return result.stdout
}

/// R43 F-16: Shared bounded ZIP creation helper built on `runBoundedSubprocess`.
func createZIPArchiveBounded(
    at zipURL: URL,
    fromDirectory directory: URL,
    files: [String],
    executable: String = "/usr/bin/zip",
    timeout: TimeInterval = 15.0
) throws {
    let result = try runBoundedSubprocess(
        executable: executable,
        arguments: ["-q", zipURL.path] + files,
        currentDirectory: directory,
        timeout: timeout
    )
    if result.unresolvedOwnership || result.timedOut || result.killedSurvivingDescendants || !result.leaderReaped || result.statusUnavailable || result.terminationStatus != 0 {
        let errText = String(data: result.stderr, encoding: .utf8) ?? ""
        throw NSError(
            domain: "ZIPCreate",
            code: Int(result.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "zip failed (status=\(result.terminationStatus), timedOut=\(result.timedOut), killedDescendants=\(result.killedSurvivingDescendants)): \(errText)"]
        )
    }
}
