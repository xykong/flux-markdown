import Foundation
import XCTest

final class Round47SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r47-shared")
    }

    override func tearDownWithError() throws {
        FeedbackAttachmentJob.AssociationLease.onOpenedBeforeFlockForTesting = nil
        FeedbackAttachmentJob.AssociationLease.onRetiredInodeRejectedForTesting = nil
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

    func testF01_AssociationLeaseUnlinkHandoffNeverOverlapsAcrossProcessesAndSurvivesHighContention() throws {
        let journalRoot = isolation.rootDirectory.appendingPathComponent("r47-f01-lease", isDirectory: true)
        try FileManager.default.createDirectory(at: journalRoot, withIntermediateDirectories: true)
        let receiptID = "rcpt_r47_multiprocess"
        let lockPath = journalRoot.appendingPathComponent(".assoc-lease-\(receiptID).lock")

        // Reproduce the EXACT 3-party A / B / C race deterministically using real barriers:
        // 1. A holds AssociationLease on original inode F.
        // 2. B opens inode F (confirmed by barrier `bOpenedOriginalInode`), then blocks inside flock(F).
        // 3. A unlinks & unlocks F; B wakes on retired F, rejects F in `fileDescriptorMatchesPath`,
        //    signals `bRejectedRetiredInode`, and pauses before its retry open.
        // 4. Process C (bounded POSIX process group with nonblocking flock + monotonic deadline) creates
        //    replacement inode G (G != F), acquires G, writes `cEnteredMarker`, and holds G until `cReleaseGate`.
        // 5. Parent verifies B rejected F AND C holds G != F, releases B's retry barrier, verifies B
        //    blocks while C holds G, then releases C and confirms non-overlapping [cEntered, cReleased]
        //    vs [bEntered, bExited] intervals!
        let leaseA = try XCTUnwrap(FeedbackAttachmentJob.AssociationLease.acquire(root: journalRoot, receiptID: receiptID))
        var stA = stat()
        XCTAssertEqual(Darwin.lstat(lockPath.path, &stA), 0)
        let originalIno = UInt64(stA.st_ino)

        let bOpenedOriginalInode = DispatchSemaphore(value: 0)
        let bRejectedRetiredInode = DispatchSemaphore(value: 0)
        let allowBRetryAfterCLocks = DispatchSemaphore(value: 0)
        let bFinished = DispatchSemaphore(value: 0)
        defer { allowBRetryAfterCLocks.signal() }

        let eventLock = NSLock()
        var bOpenedSignaled = false
        var bRejectedIno: UInt64?
        var bEnteredAt: TimeInterval = 0
        var bExitedAt: TimeInterval = 0

        FeedbackAttachmentJob.AssociationLease.onOpenedBeforeFlockForTesting = { url, ino in
            guard url.path == lockPath.path else { return }
            eventLock.lock()
            let shouldSignal = (!bOpenedSignaled && ino == originalIno)
            if shouldSignal { bOpenedSignaled = true }
            eventLock.unlock()
            if shouldSignal {
                bOpenedOriginalInode.signal()
            }
        }
        FeedbackAttachmentJob.AssociationLease.onRetiredInodeRejectedForTesting = { url, ino in
            guard url.path == lockPath.path else { return }
            eventLock.lock()
            let firstReject = (bRejectedIno == nil)
            if firstReject { bRejectedIno = ino }
            eventLock.unlock()
            if firstReject {
                bRejectedRetiredInode.signal()
                _ = allowBRetryAfterCLocks.wait(timeout: .now() + 5.0)
            }
        }

        DispatchQueue.global(qos: .userInitiated).async {
            if let leaseB = FeedbackAttachmentJob.AssociationLease.acquire(root: journalRoot, receiptID: receiptID) {
                let entered = ProcessInfo.processInfo.systemUptime
                Thread.sleep(forTimeInterval: 0.03)
                let exited = ProcessInfo.processInfo.systemUptime
                eventLock.lock()
                bEnteredAt = entered
                bExitedAt = exited
                eventLock.unlock()
                leaseB.release()
            }
            bFinished.signal()
        }

        // Barrier 1: Wait until B has opened the exact original inode F (zero blind sleep!).
        XCTAssertEqual(bOpenedOriginalInode.wait(timeout: .now() + 3.0), .success,
                       "B-F13: Waiter B must open original inode F before A releases")
        // Give B a brief moment to enter kernel flock(F) on the already-open fd.
        Thread.sleep(forTimeInterval: 0.03)

        // Release A (unlinks lockPath and unlocks F) -> B wakes on retired inode F and rejects it!
        leaseA.release()
        XCTAssertEqual(bRejectedRetiredInode.wait(timeout: .now() + 3.0), .success,
                       "B-F13: Waiter B must observe retired inode F and reject it via fileDescriptorMatchesPath")
        eventLock.lock()
        let observedRejectedIno = bRejectedIno
        eventLock.unlock()
        XCTAssertEqual(observedRejectedIno, originalIno)

        // Barrier 2: Start Process C under bounded async process-group supervision and wait until C
        // creates & locks replacement inode G!
        let cEnteredMarker = isolation.rootDirectory.appendingPathComponent("c-entered.txt")
        let cReleaseGate = isolation.rootDirectory.appendingPathComponent("c-release.gate")
        let cReleasedMarker = isolation.rootDirectory.appendingPathComponent("c-released.txt")
        let procC = try BoundedAsyncProcessGroup(
            executable: "/usr/bin/python3",
            arguments: ["-B", "-c", Self.nonblockingLeaseHelperPy, lockPath.path, cEnteredMarker.path, cReleaseGate.path, cReleasedMarker.path, "8.0"]
        )
        defer { procC.terminateAndReap() }

        let cWaitDeadline = ProcessInfo.processInfo.systemUptime + 4.0
        while !FileManager.default.fileExists(atPath: cEnteredMarker.path) && ProcessInfo.processInfo.systemUptime < cWaitDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cEnteredMarker.path),
                      "B-F13: Process C must acquire replacement inode G before B retries")

        let cEnteredParts = try String(contentsOf: cEnteredMarker, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
        XCTAssertEqual(cEnteredParts.count, 2)
        let replacementIno = try XCTUnwrap(UInt64(cEnteredParts[0]))
        let cEntered = try XCTUnwrap(Double(cEnteredParts[1]))
        XCTAssertNotEqual(replacementIno, originalIno, "B-F13: Process C must hold a distinct replacement inode G")

        // Now allow B to retry while C STILL holds replacement inode G: B must NOT enter while C holds G!
        allowBRetryAfterCLocks.signal()
        XCTAssertEqual(bFinished.wait(timeout: .now() + 0.12), .timedOut,
                       "B-F13: B must remain blocked on replacement inode G while Process C holds G")

        // Release C and verify BOTH finish cleanly with strictly non-overlapping intervals!
        try Data("go\n".utf8).write(to: cReleaseGate)
        XCTAssertEqual(bFinished.wait(timeout: .now() + 5.0), .success)
        let cWaitResult = procC.waitBounded(timeout: 5.0)
        XCTAssertFalse(cWaitResult.timedOut)
        XCTAssertEqual(cWaitResult.status, 0)

        let cReleased = try XCTUnwrap(Double(String(contentsOf: cReleasedMarker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        eventLock.lock()
        let bEntered = bEnteredAt
        let bExited = bExitedAt
        eventLock.unlock()
        XCTAssertGreaterThan(bEntered, 0)
        XCTAssertGreaterThanOrEqual(bExited, bEntered)
        XCTAssertTrue(
            bEntered >= cReleased - 0.005,
            "B-F13: B [\(bEntered), \(bExited)] must enter ONLY AFTER C released replacement inode G [\(cEntered), \(cReleased)]"
        )
        XCTAssertTrue(
            bExited <= cEntered + 0.005 || bEntered >= cReleased - 0.005,
            "B-F13: Critical sections [\(bEntered), \(bExited)] and [\(cEntered), \(cReleased)] overlapped"
        )

        // Reset test barriers before high-contention 24-contender loop.
        FeedbackAttachmentJob.AssociationLease.onOpenedBeforeFlockForTesting = nil
        FeedbackAttachmentJob.AssociationLease.onRetiredInodeRejectedForTesting = nil

        // Also prove 24 concurrent contenders exceed the old 16-retry cap without any nil acquisition
        // and without overlapping critical sections.
        let group = DispatchGroup()
        let activeLock = NSLock()
        var activeCount = 0
        var maxObservedActive = 0
        var acquiredCount = 0
        for _ in 0..<24 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                if let lease = FeedbackAttachmentJob.AssociationLease.acquire(root: journalRoot, receiptID: "rcpt_high_contention") {
                    activeLock.lock()
                    activeCount += 1
                    maxObservedActive = max(maxObservedActive, activeCount)
                    acquiredCount += 1
                    activeLock.unlock()
                    Thread.sleep(forTimeInterval: 0.002)
                    activeLock.lock()
                    activeCount -= 1
                    activeLock.unlock()
                    lease.release()
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10.0), .success)
        XCTAssertEqual(acquiredCount, 24, "F-01: All 24 contenders must acquire cleanly across unlink handoffs")
        XCTAssertEqual(maxObservedActive, 1, "F-01: Critical sections must never overlap")
    }

    // MARK: - F-02 (P2): FeedbackDiscoveryProgress validates and normalizes deferred boundary tuple all-or-none

    func testF02_DiscoveryDeferredBoundaryTupleValidatedOnSaveAndNormalizedOnLoad() throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let validISO = "2026-12-01T00:00:00Z"

        let invalidTuples: [(String, Int?, Int?, String?)] = [
            ("page-zero", 0, 42, validISO),
            ("page-negative", -2, 42, validISO),
            ("page-over-cap", FeedbackFollowUpState.maxPersistedPaginationPage + 1, 42, validISO),
            ("issue-zero", 2, 0, validISO),
            ("issue-negative", 2, -5, validISO),
            ("timestamp-empty", 2, 42, ""),
            ("timestamp-unparseable", 2, 42, "not-a-timestamp"),
            ("only-page", 2, nil, nil),
            ("only-issue", nil, 42, nil),
            ("only-timestamp", nil, nil, validISO),
            ("missing-timestamp", 2, 42, nil),
            ("missing-issue", 2, nil, validISO),
            ("missing-page", nil, 42, validISO),
        ]

        for (label, page, issueNum, updatedAt) in invalidTuples {
            let incident = UUID()
            var state = FeedbackFollowUpState()
            state.register(incident: incident, date: now)
            state.updateDiscoveryProgress(
                incident: incident,
                progress: FeedbackDiscoveryProgress(
                    sinceISO: validISO,
                    nextPage: 3,
                    matchedIssues: [],
                    ambiguous: false,
                    overLimit: false,
                    firstIssueNumber: 100,
                    firstIssueUpdatedAt: validISO,
                    lastPageLastIssueNumber: 80,
                    lastPageLastIssueUpdatedAt: validISO,
                    scanGeneration: 2,
                    perPage: 50,
                    pendingBoundaryPage: page,
                    pendingBoundaryLastIssueNumber: issueNum,
                    pendingBoundaryLastIssueUpdatedAt: updatedAt
                )
            )

            // 1) validateForStorage / save MUST reject malformed deferred boundary tuples.
            XCTAssertThrowsError(try state.validateForStorage(), "F-02 (\(label)): validateForStorage must reject invalid tuple")
            let url = isolation.rootDirectory.appendingPathComponent("f02-\(label).json")
            XCTAssertThrowsError(try state.save(to: url), "F-02 (\(label)): save must reject invalid tuple")

            // 2) Loading an already-on-disk malformed tuple MUST normalize safely to page 1 without losing the report!
            let raw = try JSONEncoder().encode(state)
            try raw.write(to: url)
            let loaded = try FeedbackFollowUpState.load(from: url)
            let report = try XCTUnwrap(loaded.reports.first(where: { $0.incident == incident }), "F-02 (\(label)): report must survive load normalization")
            let normalized = try XCTUnwrap(report.discoveryProgress, "F-02 (\(label)): normalized discovery progress must remain resumable")
            XCTAssertEqual(normalized.sinceISO, validISO)
            XCTAssertEqual(normalized.nextPage, 1, "F-02 (\(label)): invalid tuple must restart discovery from page 1")
            XCTAssertNil(normalized.pendingBoundaryPage)
            XCTAssertNil(normalized.pendingBoundaryLastIssueNumber)
            XCTAssertNil(normalized.pendingBoundaryLastIssueUpdatedAt)
            XCTAssertNil(normalized.firstIssueNumber)
            XCTAssertNil(normalized.lastPageLastIssueNumber)
            XCTAssertEqual(normalized.scanGeneration, 3, "F-02 (\(label)): scanGeneration must increment on reset")
            XCTAssertNoThrow(try loaded.validateForStorage(), "F-02 (\(label)): normalized state must satisfy storage invariants")
        }

        // Positive control: a complete valid tuple (including fractional ISO-8601 seconds) persists and round-trips untouched!
        for validTS in [validISO, "2026-12-01T00:00:00.123Z"] {
            let incident = UUID()
            var validState = FeedbackFollowUpState()
            validState.register(incident: incident, date: now)
            let validProgress = FeedbackDiscoveryProgress(
                sinceISO: validISO,
                nextPage: 3,
                matchedIssues: [],
                ambiguous: false,
                overLimit: false,
                firstIssueNumber: 100,
                firstIssueUpdatedAt: validISO,
                lastPageLastIssueNumber: 80,
                lastPageLastIssueUpdatedAt: validISO,
                scanGeneration: 2,
                perPage: 50,
                pendingBoundaryPage: 2,
                pendingBoundaryLastIssueNumber: 80,
                pendingBoundaryLastIssueUpdatedAt: validTS
            )
            validState.updateDiscoveryProgress(incident: incident, progress: validProgress)
            let okURL = isolation.rootDirectory.appendingPathComponent("f02-ok-\(incident.uuidString).json")
            XCTAssertNoThrow(try validState.save(to: okURL))
            let reloaded = try FeedbackFollowUpState.load(from: okURL)
            XCTAssertEqual(reloaded.reports.first?.discoveryProgress, validProgress)
        }
    }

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
