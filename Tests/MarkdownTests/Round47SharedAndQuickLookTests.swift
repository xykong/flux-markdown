import Foundation
import XCTest

final class Round47SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r47-shared")
    }

    override func tearDownWithError() throws {
        isolation?.tearDown()
        isolation = nil
        try super.tearDownWithError()
    }

    /// R59 B-F14: Spawns an asynchronous helper in its own POSIX process group (`POSIX_SPAWN_SETPGROUP`)
    /// so the parent stays free to release locks/barriers while guaranteeing bounded TERM -> KILL reap
    /// on timeout or early test failure (never hanging XCTest in `waitUntilExit()`).
    private final class BoundedAsyncProcessGroup {
        let pid: pid_t
        private var reaped = false
        private var exitCode: Int32 = -1

        init(executable: String, arguments: [String]) throws {
            var fa: posix_spawn_file_actions_t?
            guard posix_spawn_file_actions_init(&fa) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            defer { posix_spawn_file_actions_destroy(&fa) }
            _ = posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0)

            var attr: posix_spawnattr_t?
            guard posix_spawnattr_init(&attr) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            defer { posix_spawnattr_destroy(&attr) }
            _ = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
            _ = posix_spawnattr_setpgroup(&attr, 0)

            var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
            argv.append(nil)
            defer { for p in argv { if let p { free(p) } } }

            var envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
            envp.append(nil)
            defer { for p in envp { if let p { free(p) } } }

            var child: pid_t = 0
            let rc = posix_spawn(&child, executable, &fa, &attr, &argv, &envp)
            guard rc == 0, child > 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc))
            }
            self.pid = child
        }

        private func pollOnce() -> Bool {
            if reaped { return true }
            var raw: Int32 = 0
            while true {
                errno = 0
                let wp = waitpid(pid, &raw, WNOHANG)
                if wp == pid {
                    reaped = true
                    let low7 = raw & 0x7f
                    exitCode = (low7 == 0) ? ((raw >> 8) & 0xff) : (128 + low7)
                    return true
                }
                if wp == 0 { return false }
                if wp == -1 && errno == EINTR { continue }
                reaped = true
                exitCode = 125
                return true
            }
        }

        private func groupAlive() -> Bool {
            if kill(-pid, 0) == 0 { return true }
            return errno == EPERM
        }

        func waitBounded(timeout: TimeInterval) -> (status: Int32, timedOut: Bool) {
            let dl = ProcessInfo.processInfo.systemUptime + max(0.05, timeout)
            while ProcessInfo.processInfo.systemUptime < dl {
                if pollOnce() && !groupAlive() {
                    return (exitCode, false)
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            terminateAndReap()
            return (124, true)
        }

        func terminateAndReap() {
            if pollOnce() && !groupAlive() { return }
            _ = kill(-pid, SIGTERM)
            let termDl = ProcessInfo.processInfo.systemUptime + 1.0
            while (!pollOnce() || groupAlive()) && ProcessInfo.processInfo.systemUptime < termDl {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if !pollOnce() || groupAlive() {
                _ = kill(-pid, SIGKILL)
                let killDl = ProcessInfo.processInfo.systemUptime + 1.5
                while (!pollOnce() || groupAlive()) && ProcessInfo.processInfo.systemUptime < killDl {
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        }

        deinit {
            terminateAndReap()
        }
    }

    private static let nonblockingLeaseHelperPy = """
    import errno, fcntl, os, sys, time
    lock_path, entered_p, release_gate_p, released_p, budget_s = sys.argv[1:6]
    deadline = time.monotonic() + float(budget_s)
    flags = os.O_CREAT | os.O_RDWR
    fd = None
    while time.monotonic() < deadline:
        fd = os.open(lock_path, flags, 0o600)
        locked = False
        while time.monotonic() < deadline:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                locked = True
                break
            except OSError as exc:
                if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK, errno.EINTR):
                    time.sleep(0.005)
                    continue
                raise
        if not locked:
            os.close(fd)
            sys.exit(124)
        st_fd = os.fstat(fd)
        try:
            st_path = os.lstat(lock_path)
        except FileNotFoundError:
            st_path = None
        if st_path is not None and st_fd.st_nlink > 0 and st_fd.st_dev == st_path.st_dev and st_fd.st_ino == st_path.st_ino:
            break
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)
        fd = None
    if fd is None:
        sys.exit(124)
    st_held = os.fstat(fd)
    tmp_ent = entered_p + '.tmp'
    with open(tmp_ent, 'w') as f:
        f.write(f'{st_held.st_ino} {time.monotonic():.6f}\\n')
    os.replace(tmp_ent, entered_p)
    while time.monotonic() < deadline and not os.path.exists(release_gate_p):
        time.sleep(0.005)
    tmp_rel = released_p + '.tmp'
    with open(tmp_rel, 'w') as f:
        f.write(f'{time.monotonic():.6f}\\n')
    os.replace(tmp_rel, released_p)
    try:
        st_fd = os.fstat(fd)
        st_path = os.lstat(lock_path)
        if st_fd.st_dev == st_path.st_dev and st_fd.st_ino == st_path.st_ino:
            os.unlink(lock_path)
    except OSError:
        pass
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)
    """

    // MARK: - F-01 (P1) & R59 B-F13/B-F14: Deterministic barrier-driven 3-party lease-unlink handoff + bounded child supervision


    // MARK: - F-02 (P2): FeedbackDiscoveryProgress validates and normalizes deferred boundary tuple all-or-none


    // MARK: - R59 B-F14 (P2): Bounded lease child supervisor reaps blocked child without hanging XCTest

    func testR59_B14_BoundedLeaseHelperSupervisorReapsBlockedChildWithoutHangingXCTest() throws {
        let journalRoot = isolation.rootDirectory.appendingPathComponent("r59-b14-lease", isDirectory: true)
        try FileManager.default.createDirectory(at: journalRoot, withIntermediateDirectories: true)
        let lockPath = journalRoot.appendingPathComponent(".assoc-lease-blocked.lock")

        // Hold lock exclusively in parent so Process C can never get past its first flock attempt!
        let heldFD = Darwin.open(lockPath.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(heldFD, 0)
        defer { if heldFD >= 0 { _ = flock(heldFD, LOCK_UN); Darwin.close(heldFD) } }
        XCTAssertEqual(flock(heldFD, LOCK_EX | LOCK_NB), 0)

        let cEntered = isolation.rootDirectory.appendingPathComponent("b14-entered.txt")
        let cGate = isolation.rootDirectory.appendingPathComponent("b14-gate.txt")
        let cReleased = isolation.rootDirectory.appendingPathComponent("b14-released.txt")
        let procC = try BoundedAsyncProcessGroup(
            executable: "/usr/bin/python3",
            arguments: ["-B", "-c", Self.nonblockingLeaseHelperPy, lockPath.path, cEntered.path, cGate.path, cReleased.path, "30.0"]
        )
        let t0 = ProcessInfo.processInfo.systemUptime
        let waitRes = procC.waitBounded(timeout: 0.35)
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        XCTAssertTrue(waitRes.timedOut, "Parent deadline must stop blocked lease helper instead of hanging XCTest")
        XCTAssertEqual(waitRes.status, 124)
        XCTAssertLessThan(elapsed, 4.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cEntered.path))
        // Confirm child process group is completely dead after reap!
        XCTAssertNotEqual(kill(-procC.pid, 0), 0)
        XCTAssertEqual(errno, ESRCH)
    }

    // MARK: - R59 B-F15 (P2): Streaming output budget terminates oversized writer during execution

    func testR59_B15_RunBoundedSubprocessAndZIPExtractEnforceOutputLimitDuringExecution() throws {
        // 1. Direct streaming cap test: child tries to write 8 MiB to stdout while cap is 32 KiB.
        let writer = isolation.rootDirectory.appendingPathComponent("oversize-writer.py")
        try """
        import sys
        chunk = b'A' * 65536
        for _ in range(128):
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
        """.write(to: writer, atomically: true, encoding: .utf8)

        let res = try runBoundedSubprocess(
            executable: "/usr/bin/python3",
            arguments: ["-B", writer.path],
            timeout: 10.0,
            maxStdoutBytes: 32 * 1024
        )
        XCTAssertTrue(res.stdoutExceededLimit, "B-F15: Oversized stdout must trip streaming cap immediately")
        XCTAssertLessThanOrEqual(res.stdout.count, 32 * 1024, "B-F15: Buffered stdout must never exceed cap")
        XCTAssertFalse(res.unresolvedOwnership)
        XCTAssertTrue(res.leaderReaped)

        // 2. extractZIPEntryBytesBounded passes maxBytes into streaming runner and rejects oversized extractor!
        let fakeUnzip = isolation.rootDirectory.appendingPathComponent("fake-unzip.sh")
        try """
        #!/bin/sh
        exec /usr/bin/python3 -B "\(writer.path)"
        """.write(to: fakeUnzip, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeUnzip.path)

        let dummyZip = isolation.rootDirectory.appendingPathComponent("dummy.zip")
        try Data("PK".utf8).write(to: dummyZip)

        do {
            _ = try extractZIPEntryBytesBounded(
                from: dummyZip,
                entry: "big.txt",
                executable: fakeUnzip.path,
                timeout: 10.0,
                maxBytes: 16 * 1024
            )
            XCTFail("B-F15: Oversized ZIP entry extraction must throw size limit error")
        } catch let err as NSError {
            XCTAssertEqual(err.domain, "ZIPExtract")
            XCTAssertEqual(err.code, 2)
        }
    }
}
