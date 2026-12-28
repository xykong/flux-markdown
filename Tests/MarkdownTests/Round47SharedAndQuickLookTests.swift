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

    // MARK: - F-01 (P1): Multiprocess lease-unlink handoff never overlaps critical sections and survives >16 handoffs

    func testF01_AssociationLeaseUnlinkHandoffNeverOverlapsAcrossProcessesAndSurvivesHighContention() throws {
        let journalRoot = isolation.rootDirectory.appendingPathComponent("r47-f01-lease", isDirectory: true)
        try FileManager.default.createDirectory(at: journalRoot, withIntermediateDirectories: true)
        let receiptID = "rcpt_r47_multiprocess"
        let lockPath = journalRoot.appendingPathComponent(".assoc-lease-\(receiptID).lock")

        // Reproduce the exact 3-process A / B / C race:
        // 1. Process A (Swift) holds AssociationLease on inode F.
        // 2. Waiter B (background thread calling real AssociationLease.acquire) opens inode F and blocks in flock(F).
        // 3. Process A releases (unlinks pathname -> unlocks F).
        // 4. Process C (independent OS process via /usr/bin/python3) creates inode G, locks G, writes C-entered marker,
        //    sleeps briefly while holding G, writes C-exiting marker, then unlinks & unlocks G.
        // 5. Waiter B wakes on retired inode F, rejects F via `fileDescriptorMatchesPath` (`st_nlink == 0` / inode != G),
        //    reopens G, and enters ONLY AFTER Process C exits!
        let leaseA = try XCTUnwrap(FeedbackAttachmentJob.AssociationLease.acquire(root: journalRoot, receiptID: receiptID))
        var stA = stat()
        XCTAssertEqual(Darwin.lstat(lockPath.path, &stA), 0)

        let bStarted = DispatchSemaphore(value: 0)
        let bAcquired = DispatchSemaphore(value: 0)
        let eventLock = NSLock()
        var bEnteredAt: TimeInterval = 0

        DispatchQueue.global(qos: .userInitiated).async {
            bStarted.signal()
            if let leaseB = FeedbackAttachmentJob.AssociationLease.acquire(root: journalRoot, receiptID: receiptID) {
                eventLock.lock()
                bEnteredAt = ProcessInfo.processInfo.systemUptime
                eventLock.unlock()
                bAcquired.signal()
                leaseB.release()
            }
        }
        XCTAssertEqual(bStarted.wait(timeout: .now() + 2.0), .success)
        // Give Waiter B enough time to open inode F and block inside flock(F).
        Thread.sleep(forTimeInterval: 0.08)

        // Start Process C polling non-blocking right as A releases so C grabs the recreated inode G
        // (or serializes cleanly if B wins) — record exact non-overlapping monotonic timestamps.
        let cEnteredMarker = isolation.rootDirectory.appendingPathComponent("c-entered.txt")
        let cReleasedMarker = isolation.rootDirectory.appendingPathComponent("c-released.txt")
        let pyScript = """
        import fcntl, os, sys, time
        lock_path, entered_p, released_p = sys.argv[1:4]
        flags = os.O_CREAT | os.O_RDWR
        fd = None
        while True:
            fd = os.open(lock_path, flags, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            st_fd = os.fstat(fd)
            try:
                st_path = os.lstat(lock_path)
            except FileNotFoundError:
                st_path = None
            if st_path is not None and st_fd.st_nlink > 0 and st_fd.st_dev == st_path.st_dev and st_fd.st_ino == st_path.st_ino:
                break
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
        with open(entered_p, 'w') as f:
            f.write(f'{time.monotonic():.6f}\\n')
        time.sleep(0.15)
        with open(released_p, 'w') as f:
            f.write(f'{time.monotonic():.6f}\\n')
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
        let procC = Process()
        procC.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        procC.arguments = ["-B", "-c", pyScript, lockPath.path, cEnteredMarker.path, cReleasedMarker.path]
        try procC.run()

        // Release A so both B (already waiting on F) and C contend across unlink/recreate.
        leaseA.release()

        XCTAssertEqual(bAcquired.wait(timeout: .now() + 5.0), .success)
        procC.waitUntilExit()
        XCTAssertEqual(procC.terminationStatus, 0)

        let cEntered = try XCTUnwrap(Double(String(contentsOf: cEnteredMarker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let cReleased = try XCTUnwrap(Double(String(contentsOf: cReleasedMarker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        eventLock.lock()
        let bEntered = bEnteredAt
        eventLock.unlock()
        // B must NEVER enter strictly inside C's critical section (cEntered ..< cReleased)!
        XCTAssertTrue(
            bEntered <= cEntered + 0.005 || bEntered >= cReleased - 0.005,
            "F-01: B entered at \(bEntered) overlapping C critical section [\(cEntered), \(cReleased)]"
        )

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
}
