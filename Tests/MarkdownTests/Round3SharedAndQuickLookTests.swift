import XCTest
import AppKit
import WebKit

/// Comprehensive regression tests for Codex Astra Max 6.3 Round 3 Shared Core & Quick Look findings
/// (R3-01..R3-19, H01, H02, H05, H09, H14, H18, H22).
final class Round3SharedAndQuickLookTests: XCTestCase {

    private var iso: TestEnvironmentIsolationGuard!
    private var tempDirs: [URL] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Isolate global preference/error/attachment providers so ErrorFeedback.capture never triggers
        // real shared-preferences first-run migration in user home directory (B9-05).
        iso = try TestEnvironmentIsolationGuard(label: "r3-s2")
    }

    override func tearDown() {
        iso?.tearDown()
        iso = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String = "r3") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r3-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    /// B26-31: Monotonic bounded TERM -> KILL -> reap helper with injectable clock/waiter so
    /// child teardown NEVER uses wall-clock `Date()` and NEVER blocks indefinitely on `waitUntilExit()`.
    static func terminateAndReapBounded(
        isRunning: () -> Bool,
        sendTerm: () -> Void,
        sendKill: () -> Void,
        nowNanos: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        sleepStep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        termGrace: TimeInterval = 1.0,
        killGrace: TimeInterval = 1.5
    ) -> Bool {
        func deadlineNanos(_ sec: TimeInterval) -> UInt64 {
            let (dl, ovf) = nowNanos().addingReportingOverflow(UInt64(max(0.01, sec) * 1_000_000_000.0))
            return ovf ? UInt64.max : dl
        }
        if !isRunning() { return true }
        sendTerm()
        let termDl = deadlineNanos(termGrace)
        while isRunning() && nowNanos() < termDl {
            sleepStep(0.02)
        }
        if !isRunning() { return true }
        sendKill()
        let killDl = deadlineNanos(killGrace)
        while isRunning() && nowNanos() < killDl {
            sleepStep(0.02)
        }
        return !isRunning()
    }

    // MARK: - R3-01 / H01: Cross-process flock spans read + merge + atomic write in SharedPreferenceStore

    func testSharedPreferenceStoreCrossProcessFlockPreventsLostUpdates() throws {
        let dir = try makeTempDir("pref-flock")
        let plistURL = dir.appendingPathComponent("shared-preferences.plist")
        let initial = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        initial.set("en", forKey: "uiLanguage")
        XCTAssertTrue(initial.synchronize())

        let storeA = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        storeA.set("de", forKey: "uiLanguage")

        let aEnteredLock = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        let aFinishedSem = DispatchSemaphore(value: 0)
        let lockPath = dir.appendingPathComponent(".\(plistURL.lastPathComponent).lock").path

        // Pause process A AFTER acquiring flock and reading disk, BEFORE atomic replacement.
        // Launch a real separate Python child process that attempts `fcntl.flock(LOCK_EX | LOCK_NB)`
        // on the exact lock file to prove the OS file lock is genuinely held across the transaction,
        // then blocks on `LOCK_EX` until A finishes, and writes `baseFontSize=19`!
        let nonBlockingFailed = LockedBox<Bool>(false)
        let childExitedOK = LockedBox<Bool>(false)

        storeA.afterDiskReadBeforeWriteInSynchronize = {
            aEnteredLock.signal()
            _ = releaseA.wait(timeout: .now() + 10)
        }

        let aDone = expectation(description: "Store A synchronize completes")
        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertTrue(storeA.synchronize())
            aFinishedSem.signal()
            aDone.fulfill()
        }
        // B26-31: Register writer-A release-and-join guard IMMEDIATELY after scheduling A (BEFORE
        // any throwing operation such as `try proc.run()`) so spawn failure NEVER leaves A running
        // against a deleted temp directory; preserve fixture if A remains unresolved!
        var preserveFixtureOnUnresolved = false
        defer {
            releaseA.signal()
            if aFinishedSem.wait(timeout: .now() + 5) != .success {
                preserveFixtureOnUnresolved = true
            }
            if preserveFixtureOnUnresolved {
                tempDirs.removeAll { $0 == dir }
            }
        }

        XCTAssertEqual(aEnteredLock.wait(timeout: .now() + 5), .success)

        // Probe lock file from a real separate OS process while A is paused inside the transaction.
        // Use a Pipe for deterministic ordering (never a fixed timer sleep, S2-32): child signals
        // "CONTENDED\n" only after observing real BlockingIOError on LOCK_NB!
        let pythonScript = """
        import fcntl, os, plistlib, sys
        lock_path, plist_path = sys.argv[1], sys.argv[2]
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                sys.stdout.write('UNCONTENDED\\n')
                sys.stdout.flush()
                sys.exit(99)
            except BlockingIOError:
                sys.stdout.write('CONTENDED\\n')
                sys.stdout.flush()
            # Now block until process A releases the lock.
            fcntl.flock(fd, fcntl.LOCK_EX)
            with open(plist_path, 'rb') as f:
                data = plistlib.load(f)
            data['baseFontSize'] = 19.0
            tmp = plist_path + '.tmp-child'
            with open(tmp, 'wb') as f:
                plistlib.dump(data, f, fmt=plistlib.FMT_XML)
            os.replace(tmp, plist_path)
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)
        """
        let signalPipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", pythonScript, lockPath, plistURL.path]
        proc.standardOutput = signalPipe
        proc.standardError = FileHandle.nullDevice
        let bExitedSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            bExitedSem.signal()
        }
        try proc.run()
        signalPipe.fileHandleForWriting.closeFile()
        // B22-71 & B26-31: Single owner for B's wait/pipe lifecycle with monotonic bounded
        // TERM -> KILL -> reap phases; preserve fixture instead of deleting if B cannot be reaped!
        var childReaped = false
        defer {
            releaseA.signal()
            if !childReaped {
                let reaped = Self.terminateAndReapBounded(
                    isRunning: { proc.isRunning },
                    sendTerm: { proc.terminate() },
                    sendKill: {
                        let pid = proc.processIdentifier
                        if pid > 0 { _ = kill(pid, SIGKILL) }
                    }
                )
                if reaped {
                    _ = bExitedSem.wait(timeout: .now() + 0.5)
                    childReaped = !proc.isRunning
                } else {
                    preserveFixtureOnUnresolved = true
                }
            }
            try? signalPipe.fileHandleForReading.close()
        }

        // Wait deterministically on the pipe until the child reports real EWOULDBLOCK contention (bounded 5s timeout).
        let contendedSem = DispatchSemaphore(value: 0)
        let childMessage = LockedBox<String>("")
        DispatchQueue.global(qos: .userInitiated).async {
            var collected = Data()
            while true {
                let chunk = signalPipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                collected.append(chunk)
                if collected.contains(0x0A) { break }
            }
            childMessage.set(String(data: collected, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            contendedSem.signal()
        }
        let waited = contendedSem.wait(timeout: .now() + 5)
        if waited == .success && childMessage.get() == "CONTENDED" {
            nonBlockingFailed.set(true)
        }

        // Release A so it finishes writing uiLanguage=de and unlocks; B then runs and adds baseFontSize=19.
        releaseA.signal()
        let bWaitRes = bExitedSem.wait(timeout: .now() + 10)
        if bWaitRes == .success && !proc.isRunning {
            childReaped = true
            childExitedOK.set(proc.terminationStatus == 0)
        }
        try? signalPipe.fileHandleForReading.close()

        wait(for: [aDone], timeout: 10)
        XCTAssertEqual(waited, .success, "Child process must signal flock contention within timeout")
        XCTAssertEqual(childMessage.get(), "CONTENDED")
        XCTAssertTrue(nonBlockingFailed.get())
        XCTAssertEqual(bWaitRes, .success, "Child process B must finish within bounded timeout")
        XCTAssertTrue(childExitedOK.get(), "Child process B should see EWOULDBLOCK first, then succeed after A unlocks")

        // A third fresh reader observes BOTH keys intact.
        let freshReader = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        XCTAssertEqual(freshReader.string(forKey: "uiLanguage"), "de")
        XCTAssertEqual(freshReader.double(forKey: "baseFontSize"), 19.0)
    }

    func testB26_31_BoundedChildTeardownReturnsExplicitFailureAndSpawnFailureJoinsWriterA() throws {
        // 1. Unreaped child returns false within monotonic grace budget without blocking forever.
        var fakeNow: UInt64 = 1_000_000_000
        var termCount = 0
        var killCount = 0
        let reaped = Self.terminateAndReapBounded(
            isRunning: { true },
            sendTerm: { termCount += 1 },
            sendKill: { killCount += 1 },
            nowNanos: { fakeNow },
            sleepStep: { dt in fakeNow &+= UInt64(dt * 1_000_000_000.0) },
            termGrace: 0.1,
            killGrace: 0.1
        )
        XCTAssertFalse(reaped, "Unreaped child must return explicit failure within monotonic grace budget")
        XCTAssertEqual(termCount, 1)
        XCTAssertEqual(killCount, 1)
        XCTAssertLessThan(fakeNow - 1_000_000_000, 500_000_000, "Teardown must stay bounded by monotonic grace")

        // 2. Spawn failure after lock barrier still releases and joins writer A BEFORE temp directory removal!
        let dir = try makeTempDir("pref-flock-spawn-fail")
        let plistURL = dir.appendingPathComponent("shared-preferences.plist")
        let storeA = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        storeA.set("fr", forKey: "uiLanguage")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let aCompletedFlag = LockedBox<Bool>(false)
        storeA.afterDiskReadBeforeWriteInSynchronize = {
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        var caughtSpawnError = false
        do {
            DispatchQueue.global(qos: .userInitiated).async {
                _ = storeA.synchronize()
                aCompletedFlag.set(true)
                finished.signal()
            }
            defer {
                release.signal()
                XCTAssertEqual(finished.wait(timeout: .now() + 5), .success, "Writer A must join before scope unwinds")
            }
            XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
            let badProc = Process()
            badProc.executableURL = URL(fileURLWithPath: "/nonexistent/flux-b26-31-missing-bin")
            try badProc.run()
        } catch {
            caughtSpawnError = true
        }
        XCTAssertTrue(caughtSpawnError)
        XCTAssertTrue(aCompletedFlag.get(), "Writer A must finish BEFORE directory teardown runs")
    }

    // MARK: - R3-13: Reader never caches stale version 1 values under version 2 fingerprint

    func testSharedPreferenceStoreDoesNotCacheStaleValuesUnderNewerFingerprint() throws {
        let dir = try makeTempDir("pref-fingerprint")
        let plistURL = dir.appendingPathComponent("shared-preferences.plist")

        let writer = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        writer.set("v1", forKey: "codeHighlightTheme")
        XCTAssertTrue(writer.synchronize())

        let reader = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        XCTAssertEqual(reader.string(forKey: "codeHighlightTheme"), "v1")

        // Advance file to v2, then during reader's reload race, atomically publish v3 between
        // NSDictionary(contentsOf:) read and fingerprint capture!
        writer.set("v2", forKey: "codeHighlightTheme")
        XCTAssertTrue(writer.synchronize())

        var injectedRace = false
        reader.afterDiskReadBeforeFingerprintCapture = {
            guard !injectedRace else { return }
            injectedRace = true
            writer.set("v3", forKey: "codeHighlightTheme")
            XCTAssertTrue(writer.synchronize())
        }

        // First read after v2 sees the race, retries/invalidates fingerprint, and observes v3!
        XCTAssertEqual(reader.string(forKey: "codeHighlightTheme"), "v3")
        XCTAssertTrue(injectedRace)
    }

    // MARK: - H24: SharedPreferenceStore rechecks writability after directory becomes writable

    func testSharedPreferenceStoreRecoversWhenDirectoryBecomesWritable() throws {
        let dir = try makeTempDir("pref-readonly")
        let plistURL = dir.appendingPathComponent("shared-preferences.plist")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        store.set("fr", forKey: "uiLanguage")
        XCTAssertFalse(store.synchronize(), "Synchronize must fail cleanly while parent dir is read-only")

        // Restore write permission; retry synchronize must recheck writability and persist the dirty key!
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        XCTAssertTrue(store.synchronize(), "Synchronize must succeed after directory permissions are restored")

        let fresh = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        XCTAssertEqual(fresh.string(forKey: "uiLanguage"), "fr")
    }

    // MARK: - H02: FeedbackAttachmentJournalLock holds OS flock across CAS transaction

    func testFeedbackAttachmentJournalLockHoldsCrossProcessFlockDuringCAS() throws {
        let dir = try makeTempDir("journal-flock")
        FeedbackAttachmentJob.directoryOverride = dir

        let incident = ErrorIncident(kind: .general, source: .app)
        let draft = IncidentDraft(incident)
        draft.restoreNotes("Initial notes")
        draft.materialContext = FeedbackMaterialContext(document: "# Hello", sample: nil, originalURL: nil, provenance: "test", displayName: "doc.md")
        let zipURL = try draft.prepareDocumentAttachment(in: dir.appendingPathComponent("zips"))
        let job = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: draft.attachmentZipSHA256)

        let lockPath = dir.appendingPathComponent(".journal.lock").path
        var childSawBusyLock = false

        let updated = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: job.incident.id,
            expectedKey: job.key,
            expectedRevision: job.effectiveRevision
        ) { current in
            // While inside CAS mutate closure, a separate OS process trying LOCK_EX | LOCK_NB MUST see EWOULDBLOCK!
            let probeRes = try runBoundedSubprocess(
                executable: "/usr/bin/python3",
                arguments: ["-c", """
                import fcntl, os, sys
                fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    sys.exit(0)
                except BlockingIOError:
                    sys.exit(42)
                finally:
                    os.close(fd)
                """, lockPath],
                timeout: 10.0
            )
            childSawBusyLock = (!probeRes.timedOut && probeRes.terminationStatus == 42)
            current.opened = true
            return true
        }

        XCTAssertNotNil(updated)
        XCTAssertEqual(updated?.effectiveRevision, 2)
        XCTAssertTrue(childSawBusyLock, "FeedbackAttachmentJournalLock must hold flock across the entire CAS mutate + write")

        // Stale revision 1 CAS must be rejected cleanly.
        let staleAttempt = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: job.incident.id,
            expectedKey: job.key,
            expectedRevision: 1
        ) { current in
            current.linked = true
            return true
        }
        XCTAssertNil(staleAttempt)
    }

    // MARK: - H05: FeedbackAttachmentJob persists and restores edited customDiagnostics (nonempty, empty, excluded, legacy)

    func testFeedbackAttachmentJobPersistsCustomDiagnosticsAndFlagsLegacyJobs() throws {
        let dir = try makeTempDir("custom-diag")
        FeedbackAttachmentJob.directoryOverride = dir

        // 1. Edited non-empty customDiagnostics survives restart.
        let inc1 = ErrorIncident(kind: .general, source: .app)
        let d1 = IncidentDraft(inc1)
        d1.restoreNotes("Edited notes")
        d1.includeDiagnostics = true
        d1.customDiagnostics = "Redacted custom diagnostics only"
        d1.materialContext = FeedbackMaterialContext(document: "# Sample 1", sample: nil, originalURL: nil, provenance: "test", displayName: "s1.md")
        let zip1 = try d1.prepareDocumentAttachment(in: dir.appendingPathComponent("z1"))
        let job1 = try FeedbackAttachmentJob.prepare(d1, zip: zip1, expectedZipSHA256: d1.attachmentZipSHA256)
        let restored1 = try FeedbackAttachmentJob.load(job1.incident.id).draft()
        XCTAssertTrue(restored1.includeDiagnostics)
        XCTAssertEqual(restored1.customDiagnostics, "Redacted custom diagnostics only")
        XCTAssertEqual(restored1.diagnosticsText, "Redacted custom diagnostics only")
        XCTAssertFalse(restored1.requiresDiagnosticsReview)

        // 2. Intentionally empty customDiagnostics (`""`) survives restart without falling back to incident.report.
        let inc2 = ErrorIncident(kind: .general, source: .app)
        let d2 = IncidentDraft(inc2)
        d2.restoreNotes("Cleared diag")
        d2.includeDiagnostics = true
        d2.customDiagnostics = ""
        d2.materialContext = FeedbackMaterialContext(document: "# Sample 2", sample: nil, originalURL: nil, provenance: "test", displayName: "s2.md")
        let zip2 = try d2.prepareDocumentAttachment(in: dir.appendingPathComponent("z2"))
        let job2 = try FeedbackAttachmentJob.prepare(d2, zip: zip2, expectedZipSHA256: d2.attachmentZipSHA256)
        let restored2 = try FeedbackAttachmentJob.load(job2.incident.id).draft()
        XCTAssertEqual(restored2.customDiagnostics, "")
        XCTAssertEqual(restored2.diagnosticsText, "")
        XCTAssertFalse(restored2.requiresDiagnosticsReview)

        // 3. Excluded diagnostics stays excluded.
        let inc3 = ErrorIncident(kind: .general, source: .app)
        let d3 = IncidentDraft(inc3)
        d3.includeDiagnostics = false
        d3.materialContext = FeedbackMaterialContext(document: "# Sample 3", sample: nil, originalURL: nil, provenance: "test", displayName: "s3.md")
        let zip3 = try d3.prepareDocumentAttachment(in: dir.appendingPathComponent("z3"))
        let job3 = try FeedbackAttachmentJob.prepare(d3, zip: zip3, expectedZipSHA256: d3.attachmentZipSHA256)
        let restored3 = try FeedbackAttachmentJob.load(job3.incident.id).draft()
        XCTAssertFalse(restored3.includeDiagnostics)
        XCTAssertFalse(restored3.requiresDiagnosticsReview)

        // 4. Legacy job (hasCustomDiagnosticsSidecar == nil, includeDiagnostics == true) flags requiresDiagnosticsReview.
        var legacy = job1
        legacy.hasCustomDiagnosticsSidecar = nil
        let legacyRestored = legacy.draft()
        XCTAssertTrue(legacyRestored.requiresDiagnosticsReview)
    }

    // MARK: - R3-02 / H09 / R04: Diagram copy native retry does NOT consume next JS request ID

    func testDiagramCopyRetryDoesNotConsumeNextRendererRequestID() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("flux-r3-diagram-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        let service = DiagramExportService()
        var callCount = 0
        service.rasterizeOverride = { _, done in
            callCount += 1
            if callCount == 1 {
                done(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))))
            } else {
                done(.success(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])))
            }
            return nil
        }

        let bridge = DiagramExportBridge(service: service, pasteboard: pasteboard)
        var replies: [(id: String, generation: String, status: String)] = []
        bridge.replyObserver = { id, gen, status in
            replies.append((id, gen, status))
        }
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let gen = UUID().uuidString
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\"><rect width=\"20\" height=\"20\"/></svg>"

        let req1 = DiagramExportRequest(id: "1", generation: gen, action: "copy", svg: svg)
        bridge.handleRequest(req1, webView: webView, generation: gen, fileURL: nil, quickLook: false, isCurrent: { true }, reload: {})

        let retryReady = expectation(description: "First failure shows notice")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { retryReady.fulfill() }
        wait(for: [retryReady], timeout: 3)

        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(replies.last?.id, "1")
        XCTAssertEqual(replies.last?.status, "failed")

        // Invoke Try Again recovery button on the attached IncidentNotice.
        let notice = webView.subviews.compactMap { $0 as? IncidentNotice }.last
        XCTAssertNotNil(notice)
        let buttons = allButtons(in: notice!)
        let retryButton = buttons.first { $0.title == NSLocalizedString("Try Again", comment: "") || $0.title == "Try Again" }
        XCTAssertNotNil(retryButton)
        retryButton?.performClick(nil)

        let retryDone = expectation(description: "Retry succeeds")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { retryDone.fulfill() }
        wait(for: [retryDone], timeout: 3)

        XCTAssertEqual(callCount, 2)
        XCTAssertEqual(replies.last?.id, "1")
        XCTAssertEqual(replies.last?.status, "copied")

        // Now send the VERY NEXT sequential JS request ID ("2"): must be accepted and copied!
        let req2 = DiagramExportRequest(id: "2", generation: gen, action: "copy", svg: svg)
        bridge.handleRequest(req2, webView: webView, generation: gen, fileURL: nil, quickLook: false, isCurrent: { true }, reload: {})

        let req2Done = expectation(description: "Request 2 succeeds")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { req2Done.fulfill() }
        wait(for: [req2Done], timeout: 3)

        XCTAssertEqual(callCount, 3)
        XCTAssertEqual(replies.last?.id, "2")
        XCTAssertEqual(replies.last?.status, "copied")
    }

    private func allButtons(in view: NSView) -> [NSButton] {
        var result: [NSButton] = []
        if let btn = view as? NSButton { result.append(btn) }
        for sub in view.subviews { result.append(contentsOf: allButtons(in: sub)) }
        return result
    }

    // MARK: - R3-03: Native image collector matches markdown-it for all 8 reference-image fixtures + controls

    func testMarkdownImageCollectorHandlesBlockquoteListUnicodeMultilineEscapedReferences() throws {
        let dir = try makeTempDir("ref-images")
        let mdURL = dir.appendingPathComponent("doc.md")
        let pngURL = dir.appendingPathComponent("cat.png")
        // Minimal valid 1x1 PNG bytes.
        let pngBytes = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82
        ])
        try pngBytes.write(to: pngURL)

        let positiveCases: [(name: String, markdown: String)] = [
            ("basic ref", "![cat][picture]\n\n[picture]: cat.png"),
            ("blockquote ref", "> ![cat][picture]\n>\n> [picture]: cat.png"),
            ("unicode casefold", "![cat][STRASSE]\n\n[Straße]: cat.png"),
            ("multiline label", "![cat][A\nB]\n\n[A B]: cat.png"),
            ("angle bracket inline", "![cat](<cat.png>)"),
            ("newline after colon", "![cat][picture]\n\n[picture]:\n  cat.png"),
            ("list item definition", "![cat][picture]\n\n- [picture]: cat.png"),
            ("escaped bracket label", "![cat][a\\]b]\n\n[a\\]b]: cat.png"),
        ]

        for testCase in positiveCases {
            let analysis = MarkdownImageDataCollector.analyze(
                from: mdURL,
                content: testCase.markdown,
                limits: .default,
                includeInlinePayload: true,
                readableRoots: [dir]
            )
            XCTAssertEqual(analysis.authorizedResources.count, 1, "Failed resource collection for: \(testCase.name)")
            XCTAssertEqual(analysis.inlinePayload.assets.count, 1, "Failed inline payload for: \(testCase.name)")
        }

        // Negative controls: fenced code block & unused definition must NOT authorize cat.png.
        let fenced = "```md\n![cat][picture]\n\n[picture]: cat.png\n```"
        XCTAssertEqual(
            MarkdownImageDataCollector.analyze(from: mdURL, content: fenced, limits: .default, includeInlinePayload: true, readableRoots: [dir]).authorizedResources.count,
            0
        )
        let unused = "No image here.\n\n[unused]: cat.png"
        XCTAssertEqual(
            MarkdownImageDataCollector.analyze(from: mdURL, content: unused, limits: .default, includeInlinePayload: true, readableRoots: [dir]).authorizedResources.count,
            0
        )
    }

    // MARK: - R3-11: FeedbackReproduction handles spaces in `<...>` and balanced parens `cat(1).png`

    func testFeedbackReproductionPackagesSpacesAndBalancedParens() throws {
        let dir = try makeTempDir("repro-paths")
        let docURL = dir.appendingPathComponent("note.md")
        let spacedURL = dir.appendingPathComponent("cat photo.png")
        let parenURL = dir.appendingPathComponent("cat(1).png")
        let defSpacedURL = dir.appendingPathComponent("ref image.png")
        try Data([1, 2, 3]).write(to: spacedURL)
        try Data([4, 5, 6]).write(to: parenURL)
        try Data([7, 8, 9]).write(to: defSpacedURL)

        let source = """
        ![a](<cat photo.png>)
        ![b](cat(1).png "Title")
        ![c][ref]

        [ref]: <ref image.png>
        """
        let refs = FeedbackReproduction.references(source)
        XCTAssertEqual(Set(refs), Set(["cat photo.png", "cat(1).png", "ref image.png"]))

        let pkg = try FeedbackReproduction.prepare(
            source: source,
            mode: "document",
            diagnostics: "diag",
            incident: UUID(),
            originalURL: docURL,
            resources: [spacedURL, parenURL, defSpacedURL]
        )
        XCTAssertTrue(pkg.missing.isEmpty)
        let names = Set(pkg.entries.map(\.name))
        XCTAssertTrue(names.contains("cat photo.png"))
        XCTAssertTrue(names.contains("cat(1).png"))
        XCTAssertTrue(names.contains("ref image.png"))
    }

    // MARK: - R3-05: LocalSchemeHandler group identity & generation retirement

    private final class MockSchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        var responses: [URLResponse] = []
        var receivedData = Data()
        var finished = false
        var failedError: Error?

        init(url: URL) {
            self.request = URLRequest(url: url)
        }
        func didReceive(_ response: URLResponse) { responses.append(response) }
        func didReceive(_ data: Data) { receivedData.append(data) }
        func didFinish() { finished = true }
        func didFailWithError(_ error: any Error) { failedError = error }
    }

    func testLocalSchemeHandlerGroupIdentityPreventsOldCancelFromFailingReplacement() throws {
        let dir = try makeTempDir("scheme-group")
        let imgURL = dir.appendingPathComponent("dot.png")
        let bytes = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
        try bytes.write(to: imgURL)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = dir
        handler.allowedFileURLs = [imgURL]
        let webView = WKWebView(frame: .zero)
        let localURL = URL(string: "local-md://\(imgURL.path)")!

        let firstReadEntered = DispatchSemaphore(value: 0)
        let allowFirstReadExit = DispatchSemaphore(value: 0)
        var readCall = 0
        handler.readResourceOverride = { _, _, _ in
            readCall += 1
            if readCall == 1 {
                firstReadEntered.signal()
                _ = allowFirstReadExit.wait(timeout: .now() + 5)
                throw CocoaError(.userCancelled)
            }
            return bytes
        }

        let task1 = MockSchemeTask(url: localURL)
        handler.webView(webView, start: task1)
        XCTAssertEqual(firstReadEntered.wait(timeout: .now() + 5), .success)

        // Stop task1, let its background read enqueue cancellation on main, then IMMEDIATELY start task2
        // on the exact same image path BEFORE main drains!
        handler.webView(webView, stop: task1)
        allowFirstReadExit.signal()

        let task2 = MockSchemeTask(url: localURL)
        handler.webView(webView, start: task2)

        handler.waitForResourceQueueForTesting()
        let drainExp = expectation(description: "Main queue drains")
        DispatchQueue.main.async { drainExp.fulfill() }
        wait(for: [drainExp], timeout: 5)

        // Task 1 was stopped by WebKit -> zero callbacks; Task 2 (new group) MUST succeed with bytes!
        XCTAssertNil(task1.failedError)
        XCTAssertFalse(task1.finished)
        XCTAssertNil(task2.failedError)
        XCTAssertTrue(task2.finished)
        XCTAssertEqual(task2.receivedData, bytes)
        XCTAssertEqual(handler.activeTaskCountForTesting, 0)
    }

    func testLocalSchemeHandlerInvalidateResourcesSettlesInFlightTaskAndCleansActiveTasks() throws {
        let dir = try makeTempDir("scheme-invalidate")
        let imgURL = dir.appendingPathComponent("pic.png")
        try Data([1, 2, 3, 4]).write(to: imgURL)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = dir
        handler.allowedFileURLs = [imgURL]
        let webView = WKWebView(frame: .zero)
        let localURL = URL(string: "local-md://\(imgURL.path)")!

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        handler.readResourceOverride = { _, _, _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
            return Data([1, 2, 3, 4])
        }

        let task = MockSchemeTask(url: localURL)
        handler.webView(webView, start: task)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

        // Invalidate resources without calling WebKit stop: task MUST settle cleanly as cancelled and clear activeTasks!
        handler.invalidateResources()
        release.signal()
        handler.waitForResourceQueueForTesting()

        let drainExp = expectation(description: "Main queue drains")
        DispatchQueue.main.async { drainExp.fulfill() }
        wait(for: [drainExp], timeout: 5)

        XCTAssertEqual((task.failedError as NSError?)?.code, CocoaError.userCancelled.rawValue)
        XCTAssertEqual(handler.activeTaskCountForTesting, 0)
    }

    // MARK: - R3-06: BlockCopyBridge reset allows fresh page sequence 1

    func testBlockCopyBridgeResetAcceptsSequenceOneOnSameScope() {
        let bridge = BlockCopyBridge()
        let gen = "same-scope"
        XCTAssertTrue(bridge.acceptSequence(.init(id: "1", generation: gen, text: "a")))
        XCTAssertTrue(bridge.acceptSequence(.init(id: "2", generation: gen, text: "b")))
        XCTAssertFalse(bridge.acceptSequence(.init(id: "1", generation: gen, text: "c")))
        bridge.reset()
        XCTAssertTrue(bridge.acceptSequence(.init(id: "1", generation: gen, text: "d")))
    }

    // MARK: - R3-15: UsageTelemetrySession pauses across renderer loss and resumes seconds without double-counting views

    private final class StubTelemetryURLProtocol: URLProtocol {
        static let lock = NSLock()
        static var recordedRequests: [URLRequest] = []
        static var onRequest: (() -> Void)?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lock.lock()
            Self.recordedRequests.append(request)
            let callback = Self.onRequest
            Self.lock.unlock()
            callback?()
            let response = HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    func testUsageTelemetrySessionPauseForRendererLossResumesWithoutDoubleViewCount() throws {
        let requestReceived = expectation(description: "Stub transport intercepts synthetic telemetry request")
        requestReceived.assertForOverFulfill = false
        StubTelemetryURLProtocol.lock.lock()
        StubTelemetryURLProtocol.recordedRequests.removeAll()
        StubTelemetryURLProtocol.onRequest = { requestReceived.fulfill() }
        StubTelemetryURLProtocol.lock.unlock()
        defer {
            StubTelemetryURLProtocol.lock.lock()
            StubTelemetryURLProtocol.onRequest = nil
            StubTelemetryURLProtocol.recordedRequests.removeAll()
            StubTelemetryURLProtocol.lock.unlock()
        }

        let dir = try makeTempDir("telemetry-pause")
        // Inject an isolated URLProtocol configuration so this test NEVER transmits synthetic statistics to production (S2-17).
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTelemetryURLProtocol.self]
        let telemetry = UsageTelemetry(directory: dir, configuration: config)
        XCTAssertTrue(telemetry.setEnabled(true))
        // Fixed mid-day UTC timestamp away from UTC midnight so 2 seconds stay in one UTC day bucket (S2-17).
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let session = UsageTelemetrySession(source: "quicklook", telemetry: telemetry, clock: { t0.addingTimeInterval(4) })

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        let doc = dir.appendingPathComponent("doc.md")
        session.attach(view, document: doc)
        session.setHostVisible(true)
        session.rendered(now: t0)
        session.simulateTickForTesting(seconds: 1, now: t0.addingTimeInterval(1))

        // Simulate WebContent termination -> pause (NOT stop).
        session.pauseForRendererLoss()
        // Ticks while crashed/rebuilding must record zero seconds.
        session.simulateTickForTesting(seconds: 1, now: t0.addingTimeInterval(2))

        // Simulate successful same-window recovery render -> resumes counting seconds with SAME view count!
        session.rendered(now: t0.addingTimeInterval(2))
        session.simulateTickForTesting(seconds: 1, now: t0.addingTimeInterval(3))
        session.stop()

        // Wait deterministically for the isolated stub transport and drain the telemetry serial queue before cleanup (S2-17).
        wait(for: [requestReceived], timeout: 5)
        telemetry.drainQueueForTesting()

        StubTelemetryURLProtocol.lock.lock()
        let captured = StubTelemetryURLProtocol.recordedRequests
        StubTelemetryURLProtocol.lock.unlock()
        XCTAssertGreaterThanOrEqual(captured.count, 1, "Isolated URLProtocol must intercept the synthetic telemetry snapshot request")
        XCTAssertEqual(captured.first?.httpMethod, "POST")

        let day = UsageTelemetryState.day(t0)
        let persisted = telemetry.transaction { $0 }
        let dayBucket = persisted?.buckets.first { $0.day == day && $0.source == "quicklook" }
        XCTAssertEqual(dayBucket?.documents_viewed, 1, "Same-window recovery must keep exactly 1 view count")
        XCTAssertEqual(dayBucket?.active_seconds, 2, "Reading seconds must pause during termination and resume on recovery")
    }

    // MARK: - H18: AppearancePreference local A->B then external B->A invokes applyObservedLanguage

    func testAppearancePreferenceDetectsExternalLanguageRevertAfterLocalChange() throws {
        let dir = try makeTempDir("lang-revert")
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let suiteName = "flux.r3.lang.\(UUID().uuidString)"
        let localDefaults = UserDefaults(suiteName: suiteName)!
        defer { localDefaults.removePersistentDomain(forName: suiteName) }

        let beforeAppleLanguages = UserDefaults.standard.array(forKey: "AppleLanguages") as? [String]

        let storeA = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        storeA.set("en", forKey: "uiLanguage")
        XCTAssertTrue(storeA.synchronize())

        let pref = AppearancePreference(sharedStore: storeA, localStore: localDefaults, migrateFromAppGroup: false, history: nil)
        var localAppliedLanguages: [String] = []
        var observedAppliedLanguages: [String] = []
        // Inject BOTH local and external language callbacks so this test NEVER mutates UserDefaults.standard (S2-31).
        pref.applyLocalLanguage = { localAppliedLanguages.append($0) }
        pref.applyObservedLanguage = { observedAppliedLanguages.append($0) }

        // Local change en -> fr.
        pref.uiLanguage = "fr"
        XCTAssertTrue(pref.flushSharedPreferences())
        XCTAssertEqual(localAppliedLanguages, ["fr"])

        // External process reverts fr -> en.
        let storeB = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        storeB.set("en", forKey: "uiLanguage")
        XCTAssertTrue(storeB.synchronize())

        // First process observes external changes and MUST apply "en"!
        pref.observePreferenceChanges()
        XCTAssertEqual(observedAppliedLanguages, ["en"])

        let afterAppleLanguages = UserDefaults.standard.array(forKey: "AppleLanguages") as? [String]
        XCTAssertEqual(afterAppleLanguages, beforeAppleLanguages, "Test must not leak AppleLanguages override into UserDefaults.standard")
    }

    // MARK: - R3-19 & H14: RendererExportPreparation typed blockers and linear O(N) assembly

    func testRendererExportPreparationDecodesTypedBlockersAndAssemblesLinearly() throws {
        XCTAssertEqual(RendererExportPreparation.decode(["status": "diagram"]), .diagram(engine: nil))
        XCTAssertEqual(RendererExportPreparation.decode(["status": "diagram", "engine": "vega"]), .diagram(engine: .vega))
        XCTAssertEqual(RendererExportPreparation.decode(["status": "image"]), .image(nil))
        XCTAssertEqual(RendererExportPreparation.decode(["status": "timeout"]), .timeout)
        XCTAssertNil(RendererExportPreparation.decode(["status": "diagram", "extra": 1]))
        XCTAssertNil(RendererExportPreparation.decode(["status": "diagram", "engine": "unknown"]))

        let dir = try makeTempDir("export-linear")
        let pngURL = dir.appendingPathComponent("dot.png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
        try pngBytes.write(to: pngURL)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = dir
        handler.allowedFileURLs = [pngURL]
        let snapshot = handler.currentAuthorizedResourcesSnapshot()

        let slotCount = 120
        let nonce = "a1b2c3d4e5f60718293a4b5c"
        var htmlParts: [String] = ["<html><body>"]
        var slots: [ExportImageSlot] = []
        let filler = String(repeating: "<p>Lorem ipsum dolor sit amet.</p>", count: 20)
        for i in 0..<slotCount {
            let token = "__FLUX_EXPORT_IMG_\(nonce)_\(i)__"
            htmlParts.append(filler)
            htmlParts.append("<img src=\"\(token)\">")
            slots.append(ExportImageSlot(
                token: token,
                attribute: "src",
                required: true,
                candidates: [ExportImageCandidate(url: "local-md://\(imgPath(pngURL))", descriptor: nil, isLocal: true, fragment: nil)]
            ))
        }
        htmlParts.append("</body></html>")
        let html = htmlParts.joined()

        let start = CFAbsoluteTimeGetCurrent()
        let result = HTMLExportAssembler.assemble(package: HTMLExportPackage(html: html, slots: slots), snapshot: snapshot)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        guard case .success(let output) = result else {
            return XCTFail("Expected linear assembly success, got \(result)")
        }
        XCTAssertFalse(output.contains("__FLUX_EXPORT_IMG_"))
        XCTAssertEqual(output.components(separatedBy: "data:image/png;base64,").count - 1, slotCount)
        XCTAssertLessThan(elapsed, 1.5, "120-slot single-pass assembly should finish well under 1.5s, took \(elapsed)s")

        // Duplicate token in prose MUST still be rejected.
        let dupHTML = html + "<p>__FLUX_EXPORT_IMG_\(nonce)_0__</p>"
        let dupResult = HTMLExportAssembler.assemble(package: HTMLExportPackage(html: dupHTML, slots: slots), snapshot: snapshot)
        if case .failure(.renderFailed) = dupResult { /* expected */ }
        else { XCTFail("Expected duplicate token rejection, got \(dupResult)") }
    }

    private func imgPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: - R3-16 & H22: All 12 Localizable.strings include save-result & Round 3 keys with non-English translations

    func testAllTwelveLocalizableCatalogsContainRound3SaveAndRecoveryKeys() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let requiredKeys = [
            "Report saved.",
            "Could not save the report.",
            "Turn On Usage Statistics",
            "Preference could not be saved",
            "Restore Previous Document",
        ]
        for target in ["Sources/Markdown", "Sources/MarkdownPreview"] {
            for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
                let stringsURL = repoRoot.appendingPathComponent("\(target)/\(lang).lproj/Localizable.strings")
                let dict = NSDictionary(contentsOf: stringsURL) as? [String: String]
                XCTAssertNotNil(dict, "Failed to parse \(stringsURL.path)")
                for key in requiredKeys {
                    let value = dict?[key]
                    XCTAssertNotNil(value, "Missing key '\(key)' in \(target)/\(lang)")
                    XCTAssertFalse(value?.isEmpty ?? true, "Empty translation for '\(key)' in \(target)/\(lang)")
                    if lang != "en" {
                        XCTAssertNotEqual(value, key, "Untranslated key '\(key)' in \(target)/\(lang)")
                    }
                }
            }
        }
    }

    // MARK: - R11: ReadingSnapshot optional sourceLine round-trip

    func testReadingSnapshotPreservesOptionalSourceLine() {
        let validBody: [String: Any] = [
            "id": "", "hash": "abc123", "index": 42, "top": 84.5, "scrollY": 1200.0, "zoom": 1.0, "sourceLine": 180
        ]
        let snap = ReadingSnapshot(body: validBody)
        XCTAssertNotNil(snap)
        XCTAssertEqual(snap?.sourceLine, 180)
        XCTAssertEqual(snap?.object["sourceLine"] as? Int, 180)

        // Backwards compatible without sourceLine.
        let legacyBody: [String: Any] = [
            "id": "h1", "hash": "abc123", "index": 0, "top": 0.0, "scrollY": 0.0, "zoom": 1.0
        ]
        let legacySnap = ReadingSnapshot(body: legacyBody)
        XCTAssertNotNil(legacySnap)
        XCTAssertNil(legacySnap?.sourceLine)
        XCTAssertNil(legacySnap?.object["sourceLine"])
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ initial: T) { self.value = initial }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
}
