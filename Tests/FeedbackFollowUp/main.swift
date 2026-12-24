import Darwin
import Foundation

func check(_ value: @autoclosure () -> Bool, _ message: String) { if !value() { fatalError(message) } }
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
var preserveRoot = false
defer {
    if !preserveRoot {
        try? FileManager.default.removeItem(at: root)
    }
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
check(state.unread.count == 2, "stable IDs deduplicate; own replies excluded; delayed association retains replies")
try state.save(to: url)
state = try FeedbackFollowUpState.load(from: url)
check(state.unread.map(\.reply.id) == [11, 12], "unread survives restart in chronological order")
let clicked = state.unread[0]
check(!state.activate(clicked, open: { _ in false }), "failed navigation")
check(state.unread.count == 2, "failure preserves marker")
let third = FeedbackReply(id: 14, author: "maintainer", body: "More", createdAt: time.addingTimeInterval(40))
check(state.activate(clicked, open: { target in
    check(target.absoluteString == "https://github.com/xykong/flux-markdown/issues/73#issuecomment-11", "exact fixed repo comment")
    return true
}), "explicit activation")
state.merge(number: 73, replies: [third])
check(state.unread.map(\.reply.id) == [12, 14], "only clicked item clears; new replies stay unread")
check(FeedbackIssue.number(from: URL(string: "https://github.com/evil/repo/issues/73")!) == nil, "reject foreign issue")
check(FeedbackIssue.number(from: URL(string: "https://github.com/xykong/flux-markdown/issues/73")!) == 73, "manual issue link")
var ambiguous = FeedbackFollowUpState(); ambiguous.register(incident: incident, date: time)
do { try ambiguous.associate(incident: incident, candidates: [issue, FeedbackIssue(number: 74, title: "Other", body: issue.body, author: "reporter", createdAt: time)]); fatalError("ambiguous association accepted") } catch { }
check(ambiguous.reports.first?.issue == nil, "ambiguous report remains pending")
let foreignBody = FeedbackIssue(number: 75, title: "Wrong", body: "Incident: \(incident.uuidString)00", author: "r", createdAt: time)
do { try ambiguous.associate(incident: incident, candidates: [foreignBody]); fatalError("prefix matched") } catch { }

let document = root.appendingPathComponent("original.md")
try "# Hello\n\n![x](image.png)".write(to: document, atomically: true, encoding: .utf8)
let image = root.appendingPathComponent("image.png")
try Data([1, 2, 3]).write(to: image)
let snapshot = try FeedbackReproduction.document(document)
check(snapshot.source == "# Hello\n\n![x](image.png)", "source preserved")
let bundle = try FeedbackReproduction.prepare(source: snapshot.source, mode: "document", diagnostics: "safe", incident: incident, originalURL: document, resources: [image])
check(bundle.entries.contains { $0.name == "document.md" }, "neutral document filename")
check(bundle.entries.contains { $0.name == "image.png" }, "relative resource layout retained")
let zip = root.appendingPathComponent("report.zip")
try bundle.writeZIP(to: zip)
// B23-37 & B26-37: Verify ZIP via monotonic posix_spawn process-group supervisor with bounded
// TERM/KILL/reap, computing the absolute monotonic deadline BEFORE launch and checking elapsed
// time on the successful reap path too so a late successful exit still returns (124, timedOut=true)!
func waitForBoundedProcess(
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

func runBoundedUnzipVerify(zipPath: String, timeout: TimeInterval = 15.0) -> (status: Int32, timedOut: Bool, unresolved: Bool) {
    let nowNanos: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    let (mainDl, ovf) = nowNanos().addingReportingOverflow(UInt64(max(0.05, timeout) * 1_000_000_000.0))
    let resolvedDl = ovf ? UInt64.max : mainDl

    var fa: posix_spawn_file_actions_t?
    check(posix_spawn_file_actions_init(&fa) == 0, "posix_spawn_file_actions_init failed")
    defer { posix_spawn_file_actions_destroy(&fa) }
    check(posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0, "stdin redirect failed")
    check(posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0, "stdout redirect failed")
    check(posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0, "stderr redirect failed")
    var attr: posix_spawnattr_t?
    check(posix_spawnattr_init(&attr) == 0, "posix_spawnattr_init failed")
    defer { posix_spawnattr_destroy(&attr) }
    _ = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    _ = posix_spawnattr_setpgroup(&attr, 0)

    var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/unzip"), strdup("-t"), strdup(zipPath), nil]
    defer { for p in argv { if let p { free(p) } } }
    var envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
    envp.append(nil)
    defer { for p in envp { if let p { free(p) } } }

    var pid: pid_t = 0
    check(posix_spawn(&pid, "/usr/bin/unzip", &fa, &attr, &argv, &envp) == 0 && pid > 0, "posix_spawn unzip failed")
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
    check(lateRes.status == 124 && lateRes.timedOut && !lateRes.unresolved, "late successful reap after deadline must report 124 and timedOut=true")
}
let unzipRes = runBoundedUnzipVerify(zipPath: zip.path)
if unzipRes.unresolved {
    preserveRoot = true
    fatalError("unzip -t left unresolved process group; preserved \(root.path)")
}
check(!unzipRes.timedOut, "unzip -t timed out")
check(unzipRes.status == 0, "ZIP passes system unzip CRC and directory verification")
let zipData = try Data(contentsOf: zip)
check(zipData.prefix(2) == Data([0x50,0x4b]), "valid ZIP header")
let outsider = root.appendingPathComponent("unreferenced.png"); try Data([0]).write(to: outsider)
do { _ = try FeedbackReproduction.prepare(source: snapshot.source, mode: "document", diagnostics: "", incident: incident, originalURL: document, resources: [outsider]); fatalError("unreferenced accepted") } catch { }
let link = root.appendingPathComponent("link.png"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: image)
do { _ = try FeedbackReproduction.prepare(source: "![x](link.png)", mode: "document", diagnostics: "", incident: incident, originalURL: document, resources: [link]); fatalError("symlink accepted") } catch { }
do { _ = try FeedbackReproduction.prepare(source: String(repeating: "x", count: 20*1024*1024+1), mode: "sample", diagnostics: "", incident: incident); fatalError("oversize accepted") } catch { }
let unchanged = try String(contentsOf: document, encoding: .utf8)
check(unchanged == snapshot.source, "original not modified")
print("PASS feedback association, durable click-only unread, exact links, bounded ZIP and resource selection")
