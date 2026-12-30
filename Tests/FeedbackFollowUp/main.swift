import Darwin
import Foundation

// R44 F-28 & R48 F-03: Report ordinary assertion, unzip timeout, interruption, and unresolved
// process-group failures as structured errors so defer cleanup runs and exit codes distinguish
// unresolved ownership (125) from clean failures (1) or quiesced signal exits (128+sig).
private struct FollowUpTestFailure: Error {
    let message: String
    let exitCode: Int32
    let unresolvedOwnership: Bool

    init(message: String, exitCode: Int32 = 1, unresolvedOwnership: Bool = false) {
        self.message = message
        self.exitCode = exitCode
        self.unresolvedOwnership = unresolvedOwnership
    }
}

private var gFollowUpInterruptedSignal: sig_atomic_t = 0

private func followUpSignalHandler(_ sig: Int32) {
    gFollowUpInterruptedSignal = sig
}

private func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
    if !(try value()) {
        throw FollowUpTestFailure(message: message)
    }
}

private func requireURL(_ raw: String, _ label: String) throws -> URL {
    guard let url = URL(string: raw) else {
        throw FollowUpTestFailure(message: "invalid URL for \(label): \(raw)")
    }
    return url
}

// B23-37, B26-37 & R48 F-03: Verify ZIP via monotonic posix_spawn process-group supervisor with
// bounded TERM/KILL/reap, observing latched termination signals so interruption always drives the
// group reap routine and surfaces unresolved ownership (125, unresolved=true) when draining fails!
private func waitForBoundedProcess(
    deadlineNanos mainDl: UInt64,
    nowNanos: () -> UInt64,
    sleepStep: (TimeInterval) -> Void,
    pollReap: () -> (reaped: Bool, statusValid: Bool, rawStatus: Int32),
    groupAlive: () -> Bool,
    sendTerm: () -> Void,
    sendKill: () -> Void,
    isInterrupted: () -> Int32 = { 0 }
) -> (status: Int32, timedOut: Bool, unresolved: Bool) {
    func offsetDeadline(_ sec: TimeInterval) -> UInt64 {
        let (dl, ovf) = nowNanos().addingReportingOverflow(UInt64(max(0.05, sec) * 1_000_000_000.0))
        return ovf ? UInt64.max : dl
    }
    var reaped = false
    var reapedStatusValid = false
    var rawStatus: Int32 = 0
    var timedOut = false
    var interruptedSig: Int32 = 0
    var forcedCleanup = false

    func pollOnce() -> Bool {
        if reaped { return true }
        let res = pollReap()
        if res.reaped {
            reaped = true
            reapedStatusValid = res.statusValid
            rawStatus = res.rawStatus
            return true
        }
        return false
    }

    while true {
        let sig = isInterrupted()
        if sig != 0 {
            interruptedSig = sig
            break
        }
        if pollOnce() {
            if nowNanos() > mainDl {
                timedOut = true
            }
            break
        }
        if nowNanos() >= mainDl {
            timedOut = true
            break
        }
        sleepStep(0.01)
    }

    // R59 B-F19: If the leader exited cleanly before deadline while descendants still occupy the
    // process group, allow a tiny bounded natural teardown grace (capped at mainDl) and then mark
    // `forcedCleanup = true` before sending TERM/KILL so a zero-exit leader with leaked children
    // can NEVER report status 0!
    if reaped && !timedOut && interruptedSig == 0 && groupAlive() {
        let naturalGrace = min(offsetDeadline(0.02), mainDl)
        while groupAlive() && nowNanos() < naturalGrace {
            sleepStep(0.005)
        }
        let afterGrace = nowNanos()
        if afterGrace > mainDl || (groupAlive() && afterGrace >= mainDl) {
            timedOut = true
        } else if groupAlive() {
            forcedCleanup = true
        }
    }

    if !reaped || groupAlive() {
        sendTerm()
        let termDl = offsetDeadline(1.0)
        while (!pollOnce() || groupAlive()) && nowNanos() < termDl {
            sleepStep(0.01)
        }
        if !reaped || groupAlive() {
            sendKill()
            let killDl = offsetDeadline(1.5)
            while (!pollOnce() || groupAlive()) && nowNanos() < killDl {
                sleepStep(0.01)
            }
        }
    }
    if !reaped || groupAlive() {
        return (125, timedOut, true)
    }
    if interruptedSig != 0 {
        return (128 + interruptedSig, false, false)
    }
    if timedOut || nowNanos() > mainDl {
        return (124, true, false)
    }
    if !reapedStatusValid {
        return (125, false, false)
    }
    if forcedCleanup {
        return (126, false, false)
    }
    let low7 = rawStatus & 0x7f
    let exitCode: Int32 = (low7 == 0) ? ((rawStatus >> 8) & 0xff) : (128 + low7)
    return (exitCode, false, false)
}

private let maxSupportedUnzipTimeoutSeconds: TimeInterval = 86_400.0

private func saturatingDeadlineNanos(
    after seconds: TimeInterval,
    from startNanos: UInt64 = DispatchTime.now().uptimeNanoseconds
) -> UInt64 {
    let clamped = max(0.05, seconds.isFinite ? seconds : 0.05)
    // R45 F-17: Check upper bound BEFORE multiplying by 1e9 and converting to UInt64 so
    // huge finite timeouts (such as 20_000_000_000 seconds) can never trap in Swift!
    let maxConvertibleSeconds = Double(UInt64.max / 1_000_000_000) - 1.0
    if clamped >= maxConvertibleSeconds {
        return UInt64.max
    }
    let deltaDouble = clamped * 1_000_000_000.0
    guard deltaDouble.isFinite, deltaDouble < Double(UInt64.max) else {
        return UInt64.max
    }
    let (mainDl, ovf) = startNanos.addingReportingOverflow(UInt64(deltaDouble))
    return ovf ? UInt64.max : mainDl
}

private func parseValidatedUnzipTimeout(_ raw: String?) throws -> TimeInterval {
    guard let raw, !raw.isEmpty else { return 15.0 }
    guard let value = Double(raw), value.isFinite, value > 0, value <= maxSupportedUnzipTimeoutSeconds else {
        throw FollowUpTestFailure(
            message: "invalid FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_TIMEOUT '\(raw)' (must be finite in (0, \(Int(maxSupportedUnzipTimeoutSeconds))])"
        )
    }
    return value
}

private func runBoundedUnzipVerify(
    zipPath: String,
    unzipPath: String = "/usr/bin/unzip",
    timeout: TimeInterval = 15.0
) throws -> (status: Int32, timedOut: Bool, unresolved: Bool) {
    let nowNanos: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    let resolvedDl = saturatingDeadlineNanos(after: timeout, from: nowNanos())

    var fa: posix_spawn_file_actions_t?
    try check(posix_spawn_file_actions_init(&fa) == 0, "posix_spawn_file_actions_init failed")
    defer { posix_spawn_file_actions_destroy(&fa) }
    try check(posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0, "stdin redirect failed")
    try check(posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0, "stdout redirect failed")
    try check(posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0, "stderr redirect failed")
    var attr: posix_spawnattr_t?
    try check(posix_spawnattr_init(&attr) == 0, "posix_spawnattr_init failed")
    defer { posix_spawnattr_destroy(&attr) }
    _ = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    _ = posix_spawnattr_setpgroup(&attr, 0)

    var argv: [UnsafeMutablePointer<CChar>?] = [strdup(unzipPath), strdup("-t"), strdup(zipPath), nil]
    defer { for p in argv { if let p { free(p) } } }
    var envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
    envp.append(nil)
    defer { for p in envp { if let p { free(p) } } }

    var pid: pid_t = 0
    gFollowUpInterruptedSignal = 0
    let handledSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP]
    var previousActions: [(Int32, sigaction)] = []
    for sig in handledSignals {
        var newAct = sigaction()
        newAct.__sigaction_u.__sa_handler = followUpSignalHandler
        sigemptyset(&newAct.sa_mask)
        newAct.sa_flags = 0 // No SA_RESTART so blocking syscalls return EINTR promptly.
        var oldAct = sigaction()
        if sigaction(sig, &newAct, &oldAct) == 0 {
            previousActions.append((sig, oldAct))
        }
    }
    defer {
        for (sig, var oldAct) in previousActions {
            _ = sigaction(sig, &oldAct, nil)
        }
    }

    try check(posix_spawn(&pid, unzipPath, &fa, &attr, &argv, &envp) == 0 && pid > 0, "posix_spawn unzip failed")
    return waitForBoundedProcess(
        deadlineNanos: resolvedDl,
        nowNanos: nowNanos,
        sleepStep: { Thread.sleep(forTimeInterval: $0) },
        pollReap: {
            var rawStatus: Int32 = 0
            while true {
                errno = 0
                let wp = waitpid(pid, &rawStatus, WNOHANG)
                if wp == pid { return (true, true, rawStatus) }
                if wp == 0 { return (false, false, 0) }
                if wp == -1 && errno == EINTR { continue }
                // B25-45: ECHILD or waitpid error marks wait status unavailable; NEVER decode as exit 0!
                return (true, false, 0)
            }
        },
        groupAlive: { kill(-pid, 0) == 0 || errno == EPERM },
        sendTerm: { _ = kill(-pid, SIGTERM) },
        sendKill: { _ = kill(-pid, SIGKILL) },
        isInterrupted: { Int32(gFollowUpInterruptedSignal) }
    )
}

private func createExclusiveOwnedDirectory(at url: URL) throws -> (dev: dev_t, ino: ino_t, uid: uid_t) {
    let rc: Int32 = url.withUnsafeFileSystemRepresentation { path in
        guard let path else { errno = EINVAL; return -1 }
        return Darwin.mkdir(path, 0o700)
    }
    guard rc == 0 else {
        let code = errno
        throw FollowUpTestFailure(message: "refusing non-exclusive fixture root \(url.path) (mkdir errno=\(code))")
    }
    var st = stat()
    let lrc: Int32 = url.withUnsafeFileSystemRepresentation { path in
        guard let path else { errno = EINVAL; return -1 }
        return Darwin.lstat(path, &st)
    }
    guard lrc == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == Darwin.getuid() else {
        throw FollowUpTestFailure(message: "could not verify created fixture root ownership at \(url.path)")
    }
    return (st.st_dev, st.st_ino, st.st_uid)
}

private func verifyOwnedDirectoryIdentity(at url: URL, expected: (dev: dev_t, ino: ino_t, uid: uid_t)) -> Bool {
    var st = stat()
    let lrc: Int32 = url.withUnsafeFileSystemRepresentation { path in
        guard let path else { return -1 }
        return Darwin.lstat(path, &st)
    }
    guard lrc == 0 else { return false }
    guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
    return st.st_dev == expected.dev && st.st_ino == expected.ino && st.st_uid == expected.uid
}

private func runFeedbackFollowUpChecks() throws {
    let env = ProcessInfo.processInfo.environment
    // R45 F-17 self-test: verify huge finite timeouts saturate without trapping before spawning unzip.
    try check(saturatingDeadlineNanos(after: 20_000_000_000.0, from: 1_000) == UInt64.max, "oversized finite timeout must saturate safely")
    try check(saturatingDeadlineNanos(after: .infinity, from: 1_000) > 1_000, "infinite timeout must stay safe")
    let unzipTimeout = try parseValidatedUnzipTimeout(env["FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_TIMEOUT"])

    let root: URL
    if let customRoot = env["FLUX_TEST_FEEDBACK_FOLLOWUP_ROOT"], !customRoot.isEmpty {
        root = URL(fileURLWithPath: customRoot, isDirectory: true)
    } else {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("flux-followup-\(UUID().uuidString)", isDirectory: true)
    }
    // R45 F-01: Require exclusive creation of the requested leaf so pointing FLUX_TEST_FEEDBACK_FOLLOWUP_ROOT
    // at an existing caller-owned directory can never overwrite or recursively delete caller data.
    let createdIdentity = try createExclusiveOwnedDirectory(at: root)
    var preserveRoot = false
    defer {
        if !preserveRoot && verifyOwnedDirectoryIdentity(at: root, expected: createdIdentity) {
            try? FileManager.default.removeItem(at: root)
        }
    }

    if env["FLUX_TEST_FEEDBACK_FOLLOWUP_INJECT_FAIL"] == "assert" {
        try check(false, "injected feedback follow-up assertion failure")
    }

    let url = root.appendingPathComponent("state.json")
    let incident = UUID()
    let time = Date(timeIntervalSince1970: 100)
    var state = FeedbackFollowUpState()
    state.register(incident: incident, date: time)
    let issue = FeedbackIssue(number: 73, title: "Math", body: "Incident: \(incident.uuidString)", author: "reporter", createdAt: time)
    try state.associate(incident: incident, candidates: [issue])
    let first = FeedbackReply(id: 11, author: "maintainer", body: "Please share a sample", createdAt: time.addingTimeInterval(10))
    let second = FeedbackReply(id: 12, author: "other", body: "Same here", createdAt: time.addingTimeInterval(20))
    state.merge(number: 73, replies: [second, first, first, FeedbackReply(id: 13, author: "reporter", body: "My own reply", createdAt: time.addingTimeInterval(30))])
    try check(state.unread.count == 2, "stable IDs deduplicate; own replies excluded; delayed association retains replies")
    try state.save(to: url)
    state = try FeedbackFollowUpState.load(from: url)
    try check(state.unread.map(\.reply.id) == [11, 12], "unread survives restart in chronological order")
    let clicked = state.unread[0]
    try check(!state.activate(clicked, open: { _ in false }), "failed navigation")
    try check(state.unread.count == 2, "failure preserves marker")
    let third = FeedbackReply(id: 14, author: "maintainer", body: "More", createdAt: time.addingTimeInterval(40))
    var targetURLMismatch: String?
    try check(state.activate(clicked, open: { target in
        if target.absoluteString != "https://github.com/xykong/flux-markdown/issues/73#issuecomment-11" {
            targetURLMismatch = "unexpected target URL: \(target.absoluteString)"
            return false
        }
        return true
    }), targetURLMismatch ?? "explicit activation")
    state.merge(number: 73, replies: [third])
    try check(state.unread.map(\.reply.id) == [12, 14], "only clicked item clears; new replies stay unread")
    try check(FeedbackIssue.number(from: try requireURL("https://github.com/evil/repo/issues/73", "foreign issue")) == nil, "reject foreign issue")
    try check(FeedbackIssue.number(from: try requireURL("https://github.com/xykong/flux-markdown/issues/73", "manual issue")) == 73, "manual issue link")

    var ambiguous = FeedbackFollowUpState()
    ambiguous.register(incident: incident, date: time)
    var acceptedAmbiguous = false
    do {
        try ambiguous.associate(incident: incident, candidates: [issue, FeedbackIssue(number: 74, title: "Other", body: issue.body, author: "reporter", createdAt: time)])
        acceptedAmbiguous = true
    } catch { }
    try check(!acceptedAmbiguous, "ambiguous association accepted")
    try check(ambiguous.reports.first?.issue == nil, "ambiguous report remains pending")
    let foreignBody = FeedbackIssue(number: 75, title: "Wrong", body: "Incident: \(incident.uuidString)00", author: "r", createdAt: time)
    var acceptedPrefix = false
    do {
        try ambiguous.associate(incident: incident, candidates: [foreignBody])
        acceptedPrefix = true
    } catch { }
    try check(!acceptedPrefix, "prefix matched")

    let document = root.appendingPathComponent("original.md")
    try "# Hello\n\n![x](image.png)".write(to: document, atomically: true, encoding: .utf8)
    let image = root.appendingPathComponent("image.png")
    try Data([1, 2, 3]).write(to: image)
    let snapshot = try FeedbackReproduction.document(document)
    try check(snapshot.source == "# Hello\n\n![x](image.png)", "source preserved")
    let bundle = try FeedbackReproduction.prepare(source: snapshot.source, mode: "document", diagnostics: "safe", incident: incident, originalURL: document, resources: [image])
    try check(bundle.entries.contains { $0.name == "document.md" }, "neutral document filename")
    try check(bundle.entries.contains { $0.name == "image.png" }, "relative resource layout retained")
    let zip = root.appendingPathComponent("report.zip")
    try bundle.writeZIP(to: zip)

    // B26-37 self-test: injected clock crossing deadline during last sleep with successful reap returns (124, timedOut=true)!
    do {
        var fakeClock: UInt64 = 1_000_000_000
        let deadline: UInt64 = fakeClock + 50_000_000 // +50ms
        var polls = 0
        let lateRes = waitForBoundedProcess(
            deadlineNanos: deadline,
            nowNanos: { fakeClock },
            sleepStep: { _ in fakeClock = deadline + 5_000_000 }, // cross deadline during sleep!
            pollReap: {
                polls += 1
                if polls == 1 { return (false, false, 0) }
                return (true, true, 0) // successful exit 0 observed AFTER deadline!
            },
            groupAlive: { false },
            sendTerm: { },
            sendKill: { }
        )
        try check(lateRes.status == 124 && lateRes.timedOut && !lateRes.unresolved, "late successful reap after deadline must report 124 and timedOut=true")
    }

    // R48 F-03 self-test: interruption latches signal and drives TERM -> KILL -> reap (and reports unresolved=true on failed drain).
    do {
        var fakeClock: UInt64 = 1_000_000_000
        let deadline: UInt64 = fakeClock + 5_000_000_000
        var termCount = 0
        var killCount = 0
        var killed = false
        let intRes = waitForBoundedProcess(
            deadlineNanos: deadline,
            nowNanos: { fakeClock },
            sleepStep: { fakeClock += UInt64($0 * 1_000_000_000.0) },
            pollReap: { killed ? (true, true, SIGKILL) : (false, false, 0) },
            groupAlive: { !killed },
            sendTerm: { termCount += 1; fakeClock += 1_100_000_000 },
            sendKill: { killCount += 1; killed = true },
            isInterrupted: { SIGINT }
        )
        try check(termCount == 1 && killCount == 1 && intRes.status == 128 + SIGINT && !intRes.unresolved, "interrupted wait must drive TERM -> KILL and return 128+sig when reaped")

        var unresolvedClock: UInt64 = 1_000_000_000
        let stuckRes = waitForBoundedProcess(
            deadlineNanos: unresolvedClock + 5_000_000_000,
            nowNanos: { unresolvedClock },
            sleepStep: { unresolvedClock += UInt64($0 * 1_000_000_000.0) },
            pollReap: { (false, false, 0) },
            groupAlive: { true },
            sendTerm: { unresolvedClock += 1_100_000_000 },
            sendKill: { unresolvedClock += 1_600_000_000 },
            isInterrupted: { SIGTERM }
        )
        try check(stuckRes.status == 125 && stuckRes.unresolved, "unreapable interrupted group must return status=125 unresolved=true")

        // R59 B-F19: A zero-exit leader whose surviving descendants required forced TERM cleanup
        // must return distinct nonzero status 126 instead of reporting exit 0!
        var forcedClock: UInt64 = 1_000_000_000
        var descendantAlive = true
        var forcedTerms = 0
        let forcedRes = waitForBoundedProcess(
            deadlineNanos: forcedClock + 5_000_000_000,
            nowNanos: { forcedClock },
            sleepStep: { forcedClock += UInt64($0 * 1_000_000_000.0) },
            pollReap: { (true, true, 0) },
            groupAlive: { descendantAlive },
            sendTerm: { forcedTerms += 1; descendantAlive = false },
            sendKill: { },
            isInterrupted: { 0 }
        )
        try check(
            forcedTerms == 1 && forcedRes.status == 126 && !forcedRes.timedOut && !forcedRes.unresolved,
            "zero-exit leader with surviving descendants requiring forced cleanup must return status=126"
        )
    }

    let unzipBin = env["FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_BIN"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin/unzip"
    let unzipRes = try runBoundedUnzipVerify(zipPath: zip.path, unzipPath: unzipBin, timeout: unzipTimeout)
    if unzipRes.unresolved {
        preserveRoot = true
        throw FollowUpTestFailure(
            message: "unzip -t left unresolved process group; preserved \(root.path)",
            exitCode: 125,
            unresolvedOwnership: true
        )
    }
    if unzipRes.status >= 128 {
        throw FollowUpTestFailure(
            message: "unzip -t interrupted by signal \(unzipRes.status - 128) (process group reaped cleanly)",
            exitCode: unzipRes.status,
            unresolvedOwnership: false
        )
    }
    try check(!unzipRes.timedOut, "unzip -t timed out")
    try check(unzipRes.status == 0, "ZIP passes system unzip CRC and directory verification")
    let zipData = try Data(contentsOf: zip)
    try check(zipData.prefix(2) == Data([0x50, 0x4b]), "valid ZIP header")

    let outsider = root.appendingPathComponent("unreferenced.png")
    try Data([0]).write(to: outsider)
    var acceptedUnref = false
    do {
        _ = try FeedbackReproduction.prepare(source: snapshot.source, mode: "document", diagnostics: "", incident: incident, originalURL: document, resources: [outsider])
        acceptedUnref = true
    } catch { }
    try check(!acceptedUnref, "unreferenced accepted")

    let link = root.appendingPathComponent("link.png")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: image)
    var acceptedSymlink = false
    do {
        _ = try FeedbackReproduction.prepare(source: "![x](link.png)", mode: "document", diagnostics: "", incident: incident, originalURL: document, resources: [link])
        acceptedSymlink = true
    } catch { }
    try check(!acceptedSymlink, "symlink accepted")

    var acceptedOversize = false
    do {
        _ = try FeedbackReproduction.prepare(source: String(repeating: "x", count: 20 * 1024 * 1024 + 1), mode: "sample", diagnostics: "", incident: incident)
        acceptedOversize = true
    } catch { }
    try check(!acceptedOversize, "oversize accepted")

    let unchanged = try String(contentsOf: document, encoding: .utf8)
    try check(unchanged == snapshot.source, "original not modified")
}

private func markFollowUpProbeQuiescedIfRequested() throws {
    guard let markerPath = ProcessInfo.processInfo.environment["FLUX_TEST_FEEDBACK_FOLLOWUP_QUIESCED_MARKER"],
          !markerPath.isEmpty else { return }
    try "quiesced\n".write(toFile: markerPath, atomically: true, encoding: .utf8)
}

do {
    try runFeedbackFollowUpChecks()
    try markFollowUpProbeQuiescedIfRequested()
    print("PASS feedback association, durable click-only unread, exact links, bounded ZIP and resource selection")
} catch let err as FollowUpTestFailure {
    if !err.unresolvedOwnership {
        do {
            try markFollowUpProbeQuiescedIfRequested()
        } catch {
            fputs("FAIL feedback follow-up: unable to persist quiesced marker: \(error)\n", stderr)
        }
    }
    fputs("FAIL feedback follow-up: \(err.message)\n", stderr)
    exit(err.exitCode)
} catch {
    do {
        try markFollowUpProbeQuiescedIfRequested()
    } catch let markerErr {
        fputs("FAIL feedback follow-up: unable to persist quiesced marker: \(markerErr)\n", stderr)
    }
    fputs("FAIL feedback follow-up: \(error)\n", stderr)
    exit(1)
}
