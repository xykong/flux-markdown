import Darwin
import Foundation

// R44 F-28: Report ordinary assertion, unzip timeout, and fixture failures as structured errors
// so defer cleanup always executes and the process exits cleanly with non-zero status (no trap).
private struct FollowUpTestFailure: Error {
    let message: String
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

// B23-37 & B26-37: Verify ZIP via monotonic posix_spawn process-group supervisor with bounded
// TERM/KILL/reap, computing the absolute monotonic deadline BEFORE launch and checking elapsed
// time on the successful reap path too so a late successful exit still returns (124, timedOut=true)!
private func waitForBoundedProcess(
    deadlineNanos mainDl: UInt64,
    nowNanos: () -> UInt64,
    sleepStep: (TimeInterval) -> Void,
    pollReap: () -> (reaped: Bool, statusValid: Bool, rawStatus: Int32),
    groupAlive: () -> Bool,
    sendTerm: () -> Void,
    sendKill: () -> Void
) -> (status: Int32, timedOut: Bool, unresolved: Bool) {
    func offsetDeadline(_ sec: TimeInterval) -> UInt64 {
        let (dl, ovf) = nowNanos().addingReportingOverflow(UInt64(max(0.05, sec) * 1_000_000_000.0))
        return ovf ? UInt64.max : dl
    }
    var reaped = false
    var reapedStatusValid = false
    var rawStatus: Int32 = 0
    var timedOut = false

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
    if timedOut || nowNanos() > mainDl {
        return (124, true, false)
    }
    if !reapedStatusValid {
        return (125, false, false)
    }
    let low7 = rawStatus & 0x7f
    let exitCode: Int32 = (low7 == 0) ? ((rawStatus >> 8) & 0xff) : (128 + low7)
    return (exitCode, false, false)
}

private func runBoundedUnzipVerify(
    zipPath: String,
    unzipPath: String = "/usr/bin/unzip",
    timeout: TimeInterval = 15.0
) throws -> (status: Int32, timedOut: Bool, unresolved: Bool) {
    let nowNanos: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    let (mainDl, ovf) = nowNanos().addingReportingOverflow(UInt64(max(0.05, timeout) * 1_000_000_000.0))
    let resolvedDl = ovf ? UInt64.max : mainDl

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
        sendKill: { _ = kill(-pid, SIGKILL) }
    )
}

private func runFeedbackFollowUpChecks() throws {
    let env = ProcessInfo.processInfo.environment
    let root: URL
    if let customRoot = env["FLUX_TEST_FEEDBACK_FOLLOWUP_ROOT"], !customRoot.isEmpty {
        root = URL(fileURLWithPath: customRoot, isDirectory: true)
    } else {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var preserveRoot = false
    defer {
        if !preserveRoot {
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

    let unzipBin = env["FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_BIN"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin/unzip"
    let unzipTimeout: TimeInterval = env["FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_TIMEOUT"].flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 15.0
    let unzipRes = try runBoundedUnzipVerify(zipPath: zip.path, unzipPath: unzipBin, timeout: unzipTimeout)
    if unzipRes.unresolved {
        preserveRoot = true
        throw FollowUpTestFailure(message: "unzip -t left unresolved process group; preserved \(root.path)")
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

do {
    try runFeedbackFollowUpChecks()
    print("PASS feedback association, durable click-only unread, exact links, bounded ZIP and resource selection")
} catch let err as FollowUpTestFailure {
    fputs("FAIL feedback follow-up: \(err.message)\n", stderr)
    exit(1)
} catch {
    fputs("FAIL feedback follow-up: \(error)\n", stderr)
    exit(1)
}
