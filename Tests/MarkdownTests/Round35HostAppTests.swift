import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 35 Wave R35-3 (Host App & CLI: H-01..H-14).
final class Round35HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedMaterialWindows: [FeedbackMaterialWindow] = []
    private var openedReportWindows: [IncidentReportWindow] = []
    private var createdNSWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r35-host")
        ReadingJourneyStore.onSynchronousPathResolveForTesting = nil
        FeedbackMaterialWindow.spillDirectoryForTesting = isolation.rootDirectory.appendingPathComponent("spills-\(UUID().uuidString)", isDirectory: true)
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = nil
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedMaterialWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedMaterialWindows.removeAll()
        for win in openedReportWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedReportWindows.removeAll()
        for win in createdNSWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        createdNSWindows.removeAll()
        ReadingJourneyStore.onSynchronousPathResolveForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = nil
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedPreferences() -> AppearancePreference {
        let suite = "com.xykong.Markdown.test.r35.host.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let sharedStore = SharedPreferenceStore(
            fileURL: isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist"),
            alwaysReload: false
        )
        return AppearancePreference(sharedStore: sharedStore, localStore: defaults, migrateFromAppGroup: false)
    }

    private func makeTestWebView() -> NativeMagnifyingWebView {
        let config = WKWebViewConfiguration()
        return NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
    }

    private func makeTestWindow(containing view: NSView? = nil) -> NSWindow {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        win.isReleasedWhenClosed = false
        if let view { win.contentView = view }
        createdNSWindows.append(win)
        return win
    }

    private func makeSpillState(
        sample: String = "Sample content",
        notes: String = "",
        notesRev: UInt64 = 1,
        includeDiagnostics: Bool = true,
        diagEditRev: UInt64 = 1,
        userEditedDiagnostics: Bool = false,
        customDiagnostics: String? = nil,
        diagContentRev: UInt64 = 1
    ) -> FeedbackMaterialWindow.PreservedMaterialState {
        FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: UUID(),
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(
                text: sample,
                originalURL: nil,
                provenance: "user-edited-fallback-sample",
                displayName: nil,
                resources: []
            ),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: includeDiagnostics,
            diagnosticsEditRevision: diagEditRev,
            diagnosticsContentRevision: diagContentRev,
            explicitDiagnosticsChoice: diagEditRev > 0,
            userEditedDiagnostics: userEditedDiagnostics,
            customDiagnostics: customDiagnostics,
            notes: notes,
            textEditRevision: notesRev
        )
    }

    private func writeSpillJSON(_ state: FeedbackMaterialWindow.PreservedMaterialState, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - H-01

    func testH35_01_SlowTSVCanonicalLookupNeverCallsSynchronousPathOnMainThreadDuringRenderCommit() throws {
        let tsvURL = isolation.rootDirectory.appendingPathComponent("h35-01-slow.tsv")
        try "a\tb\n1\t2\n".write(to: tsvURL, atomically: true, encoding: .utf8)

        let prefs = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = makeTestWebView()
        coord.currentWebView = webView
        coord.isWebViewLoaded = true
        defer { coord.teardown(webView: webView) }

        let unblockCanonical = DispatchSemaphore(value: 0)
        defer { unblockCanonical.signal() }

        let mainThreadSyncPathLock = NSLock()
        var mainThreadSyncPathCalls = 0
        ReadingJourneyStore.onSynchronousPathResolveForTesting = { url in
            if Thread.isMainThread, url.standardizedFileURL == tsvURL.standardizedFileURL {
                mainThreadSyncPathLock.lock()
                mainThreadSyncPathCalls += 1
                mainThreadSyncPathLock.unlock()
            }
        }

        var renderCommitted = false
        coord.canonicalPathResolverForTesting = { url in
            _ = unblockCanonical.wait(timeout: .now() + 3.0)
            return url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        coord.renderJavaScriptEvaluatorForTesting = { _, done in
            DispatchQueue.main.async {
                renderCommitted = true
                done(.success(["status": "completed", "tsvLimited": false, "tsvTruncated": false]))
            }
        }

        coord.render(
            webView: webView,
            content: "a\tb\n1\t2\n",
            fileURL: tsvURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false
        )

        XCTAssertTrue(waitUntil(timeout: 3.0) { renderCommitted }, "TSV Preview render must complete after grace period")
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))

        mainThreadSyncPathLock.lock()
        let observedMainSyncCalls = mainThreadSyncPathCalls
        mainThreadSyncPathLock.unlock()
        XCTAssertEqual(observedMainSyncCalls, 0, "TSV Preview render commit must never invoke synchronous ReadingJourneyStore.path on MainActor")
    }

    /// B16 & R43 F-16: Bounded ZIP entry extraction delegated to the shared `runBoundedSubprocess`
    /// helper (file-backed stdout/stderr, monotonic deadline, descendant-group cleanup, byte cap).
    private func extractZIPEntryBytes(
        from zipURL: URL,
        entry: String,
        executable: String = "/usr/bin/unzip",
        timeout: TimeInterval = 15.0,
        maxBytes: Int = 2 * 1024 * 1024
    ) throws -> Data {
        try extractZIPEntryBytesBounded(
            from: zipURL,
            entry: entry,
            executable: executable,
            timeout: timeout,
            maxBytes: maxBytes
        )
    }

    func testB16_ZIPExtractionHelperRejectsMissingEntryCorruptArchiveAndNonEmptyBinaryData() throws {
        // 1. Corrupt archive must throw (never silently produce empty bytes).
        let corruptZIP = isolation.rootDirectory.appendingPathComponent("b16-corrupt.zip")
        try Data("not-a-valid-zip-archive".utf8).write(to: corruptZIP)
        XCTAssertThrowsError(try extractZIPEntryBytes(from: corruptZIP, entry: "diagnostics.txt"),
                             "B16: Corrupt archive must fail extraction instead of returning empty string")

        // 2. Valid archive with a nonempty invalid-UTF-8 binary entry & missing entry.
        let stageDir = isolation.rootDirectory.appendingPathComponent("b16-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let invalidUTF8 = Data([0xFF, 0xFE, 0xFD, 0x80])
        try invalidUTF8.write(to: stageDir.appendingPathComponent("diagnostics.txt"))
        let validZIP = isolation.rootDirectory.appendingPathComponent("b16-valid.zip")
        try createZIPArchiveBounded(at: validZIP, fromDirectory: stageDir, files: ["diagnostics.txt"])

        let extracted = try extractZIPEntryBytes(from: validZIP, entry: "diagnostics.txt")
        XCTAssertEqual(extracted.count, invalidUTF8.count, "B16: Nonempty binary/invalid-UTF-8 entry must preserve exact nonzero byte count")
        XCTAssertEqual(extracted, invalidUTF8)
        XCTAssertThrowsError(try extractZIPEntryBytes(from: validZIP, entry: "missing-entry.txt"),
                             "B16: Absent entry must fail extraction instead of passing empty check")

        // 3. R43 F-16: Extractor that floods stderr (>128 KiB) before writing stdout must NOT deadlock!
        let floodStub = isolation.rootDirectory.appendingPathComponent("stub-flood-stderr.sh")
        try """
        #!/bin/sh
        /usr/bin/perl -e 'print STDERR "E" x 140000; print STDOUT "OK-AFTER-STDERR";'
        """.write(to: floodStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: floodStub.path)
        let floodOut = try extractZIPEntryBytes(from: validZIP, entry: "diagnostics.txt", executable: floodStub.path, timeout: 5.0)
        XCTAssertEqual(floodOut, Data("OK-AFTER-STDERR".utf8))

        // 4. R43 F-16 & T-F17: Silent stalled extractor must prove it started, fail with exact
        // ZIPExtract code 124 at deadline, and clean up!
        let stallStartedFile = isolation.rootDirectory.appendingPathComponent("stall.started")
        let stallStub = isolation.rootDirectory.appendingPathComponent("stub-stall.sh")
        try """
        #!/bin/sh
        printf "started\\n" > "\(stallStartedFile.path).tmp"
        mv "\(stallStartedFile.path).tmp" "\(stallStartedFile.path)"
        exec /bin/sleep 30
        """.write(to: stallStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stallStub.path)
        let t0 = Date()
        var stallError: NSError?
        XCTAssertThrowsError(try extractZIPEntryBytes(from: validZIP, entry: "diagnostics.txt", executable: stallStub.path, timeout: 0.25)) { err in
            stallError = err as NSError
        }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 4.0, "R43 F-16: Silent stalled extractor must time out promptly")
        let unwrappedStallErr = try XCTUnwrap(stallError)
        XCTAssertEqual(unwrappedStallErr.domain, "ZIPExtract")
        XCTAssertEqual(unwrappedStallErr.code, 124, "T-F17: Stalled extractor must throw ZIPExtract timeout code 124")
        let stallMarker = try String(contentsOf: stallStartedFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(stallMarker, "started", "T-F17: Stall stub must prove it started before timeout")

        // 5. R43 F-16 & T-F17: Leader exiting 0 while a descendant holds stdout open must prove
        // forced descendant cleanup, reaped leader, available status, no unresolved group, exact
        // ZIPExtract code 126, AND verified ESRCH death of the recorded descendant PID!
        let childPidFile = isolation.rootDirectory.appendingPathComponent("descendant.pid")
        let leakStub = isolation.rootDirectory.appendingPathComponent("stub-leak-descendant.sh")
        try """
        #!/bin/sh
        /bin/sleep 30 &
        echo "$!" > "\(childPidFile.path).tmp"
        mv "\(childPidFile.path).tmp" "\(childPidFile.path)"
        printf "partial-ok"
        exit 0
        """.write(to: leakStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: leakStub.path)
        let rawLeakResult = try runBoundedSubprocess(
            executable: leakStub.path,
            arguments: ["-p", validZIP.path, "diagnostics.txt"],
            timeout: 1.0
        )
        XCTAssertTrue(rawLeakResult.killedSurvivingDescendants, "T-F17: Surviving descendant must trigger forced cleanup")
        XCTAssertTrue(rawLeakResult.leaderReaped, "T-F17: Exiting leader must be reaped")
        XCTAssertFalse(rawLeakResult.statusUnavailable, "T-F17: Leader exit status must remain available")
        XCTAssertFalse(rawLeakResult.unresolvedOwnership, "T-F17: Cleanup must leave zero unresolved group ownership")
        let rawPidStr = try String(contentsOf: childPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDpid = try XCTUnwrap(pid_t(rawPidStr), "T-F17: Descendant PID file must parse: \(rawPidStr)")
        XCTAssertGreaterThan(rawDpid, 0)
        errno = 0
        XCTAssertNotEqual(kill(rawDpid, 0), 0, "T-F17: Surviving descendant must be dead after raw bounded cleanup")
        XCTAssertEqual(errno, ESRCH, "T-F17: Dead descendant probe must confirm ESRCH")

        try FileManager.default.removeItem(at: childPidFile)
        var leakError: NSError?
        XCTAssertThrowsError(try extractZIPEntryBytes(from: validZIP, entry: "diagnostics.txt", executable: leakStub.path, timeout: 1.0),
                             "R43 F-16: Lingering descendant holding streams open must fail extraction and be killed") { err in
            leakError = err as NSError
        }
        let unwrappedLeakErr = try XCTUnwrap(leakError)
        XCTAssertEqual(unwrappedLeakErr.domain, "ZIPExtract")
        XCTAssertEqual(unwrappedLeakErr.code, 126, "T-F17: Surviving descendant cleanup must map to ZIPExtract code 126")
        let pidStr = try String(contentsOf: childPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let dpid = try XCTUnwrap(pid_t(pidStr), "T-F17: Descendant PID file must exist and parse: \(pidStr)")
        XCTAssertGreaterThan(dpid, 0)
        errno = 0
        XCTAssertNotEqual(kill(dpid, 0), 0, "R43 F-16: Surviving descendant must be confirmed dead after cleanup")
        XCTAssertEqual(errno, ESRCH, "T-F17: Descendant probe must confirm ESRCH")

        // 6. T-F17 negative control: An early nonzero-exit extractor that never writes a PID file
        // MUST surface its exact exit code (7) and NOT satisfy timeout (124) or descendant (126) checks!
        let earlyExitStub = isolation.rootDirectory.appendingPathComponent("stub-early-exit.sh")
        try "#!/bin/sh\necho 'early-boom' >&2\nexit 7\n".write(to: earlyExitStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: earlyExitStub.path)
        var earlyError: NSError?
        XCTAssertThrowsError(try extractZIPEntryBytes(from: validZIP, entry: "diagnostics.txt", executable: earlyExitStub.path, timeout: 1.0)) { err in
            earlyError = err as NSError
        }
        let unwrappedEarlyErr = try XCTUnwrap(earlyError)
        XCTAssertEqual(unwrappedEarlyErr.domain, "ZIPExtract")
        XCTAssertEqual(unwrappedEarlyErr.code, 7, "T-F17: Early nonzero exit must report its real exit code 7, never 124/126")
        XCTAssertNotEqual(unwrappedEarlyErr.code, 124)
        XCTAssertNotEqual(unwrappedEarlyErr.code, 126)
    }

    // MARK: - H-02

    func testH35_02_ExcludedEditedDiagnosticsStillSpillsPrivatelyAfterVerifiedSampleZIPSave() throws {
        let incident = ErrorIncident(kind: .general, source: .app)
        let draft = IncidentDraft(incident)
        draft.notes = ""
        draft.includeDiagnostics = false
        draft.explicitDiagnosticsChoice = true
        draft.userEditedDiagnostics = true
        draft.customDiagnostics = "USER_EDITED_PRIVATE_DIAG_TEXT"
        draft.diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: incident.id)
        draft.diagnosticsContentRevision = ErrorFeedback.nextEditRevision(for: incident.id)

        let mat = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(mat)
        openedMaterialWindows.append(mat)
        XCTAssertTrue(waitUntil(timeout: 3.0) { mat.hasCompletedInitialSpillProbeForTesting })

        mat.setSourceTextForTesting("# Minimal sample\n")
        mat.setIncludeDiagnosticsForTesting(false)

        let zipURL = isolation.rootDirectory.appendingPathComponent("h35-02-repro.zip")
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = { _ in .alertFirstButtonReturn }
        mat.saveZIPDestinationProviderForTesting = { zipURL }

        mat.triggerSaveZIPForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: zipURL.path) })

        // B16: Verify diagnostics.txt exists in the archive, extracts with exit 0, and has exact byte count 0.
        let diagBytes = try extractZIPEntryBytes(from: zipURL, entry: "diagnostics.txt")
        XCTAssertEqual(diagBytes.count, 0, "Excluded custom diagnostics must remain empty (0 bytes) in exported ZIP")

        // Now trigger app quit while materials window is still open -> MUST spill privately so edited diagnostics survive!
        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchID, "Edited diagnostics (even when excluded from ZIP) must still schedule private spill on quit")
        var flushedOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 4.0) { ok in
            flushedOK = ok
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { flushedOK != nil })
        XCTAssertEqual(flushedOK, true)

        var recovered: FeedbackMaterialWindow.PreservedMaterialState?
        var recoveredDone = false
        FeedbackMaterialWindow.readRecoveredDraftStateAsync(for: incident.id) { state in
            recovered = state
            recoveredDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { recoveredDone })
        XCTAssertEqual(recovered?.customDiagnostics, "USER_EDITED_PRIVATE_DIAG_TEXT")
        XCTAssertEqual(recovered?.userEditedDiagnostics, true)
        XCTAssertEqual(recovered?.includeDiagnostics, false)
    }

    // MARK: - H-03

    func testH35_03_SecondQuitQueuesAndWaitsForNewerNotesBAfterSlowOrCancelledWriteA() throws {
        // Part 1: Direct chaining while slow write A is still active — editing to B must queue B
        // and block termination approval until B completes (never accepting A's completion as B).
        let incidentA = UUID()
        let stateA = makeSpillState(sample: "", notes: "Notes A", notesRev: 1)
        let stateB = makeSpillState(sample: "", notes: "Notes B", notesRev: 2)

        let writeAStarted = DispatchSemaphore(value: 0)
        let allowWriteAFinish = DispatchSemaphore(value: 0)
        let writeCountLock = NSLock()
        var writtenNotes: [String] = []

        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            if let decoded = try? JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: data) {
                if decoded.notes == "Notes A" {
                    writeAStarted.signal()
                    _ = allowWriteAFinish.wait(timeout: .now() + 4.0)
                }
                writeCountLock.lock()
                writtenNotes.append(decoded.notes)
                writeCountLock.unlock()
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }

        XCTAssertTrue(FeedbackMaterialWindow.persistUnsavedStateOnTermination(for: incidentA, state: stateA))
        XCTAssertEqual(writeAStarted.wait(timeout: .now() + 3.0), .success)

        // Submit newer state B while A is still in flight -> must NOT coalesce onto A!
        XCTAssertTrue(FeedbackMaterialWindow.persistUnsavedStateOnTermination(for: incidentA, state: stateB))
        let batchB = FeedbackMaterialWindow.capturePendingSpillSaveBatchID()
        XCTAssertNotNil(batchB)

        var waitBResult: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchB, timeout: 4.0) { ok in
            waitBResult = ok
        }
        allowWriteAFinish.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { waitBResult != nil })
        XCTAssertEqual(waitBResult, true)

        writeCountLock.lock()
        let recordedNotes = writtenNotes
        writeCountLock.unlock()
        XCTAssertTrue(recordedNotes.contains("Notes B"), "Newer Notes B must be scheduled and written, got: \(recordedNotes)")

        // Part 2: Cancel slow quit A via thawAfterCancelledTermination(), then edit to B and quit again.
        let incident2 = UUID()
        let write2AStarted = DispatchSemaphore(value: 0)
        let allowWrite2AFinish = DispatchSemaphore(value: 0)
        var written2: [String] = []
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            if let decoded = try? JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: data) {
                if decoded.notes == "Slow A" {
                    write2AStarted.signal()
                    _ = allowWrite2AFinish.wait(timeout: .now() + 4.0)
                }
                writeCountLock.lock()
                written2.append(decoded.notes)
                writeCountLock.unlock()
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }

        XCTAssertTrue(FeedbackMaterialWindow.persistUnsavedStateOnTermination(
            for: incident2,
            state: makeSpillState(sample: "", notes: "Slow A", notesRev: 1)
        ))
        XCTAssertEqual(write2AStarted.wait(timeout: .now() + 3.0), .success)
        FeedbackMaterialWindow.thawAfterCancelledTermination()

        // Quit again with Notes B while Slow A is still blocked on its rotated queue!
        XCTAssertTrue(FeedbackMaterialWindow.persistUnsavedStateOnTermination(
            for: incident2,
            state: makeSpillState(sample: "", notes: "Fresh B", notesRev: 2)
        ))
        let secondBatch = FeedbackMaterialWindow.capturePendingSpillSaveBatchID()
        var secondWait: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: secondBatch, timeout: 4.0) { ok in
            secondWait = ok
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { secondWait != nil })
        XCTAssertEqual(secondWait, true)
        allowWrite2AFinish.signal()

        writeCountLock.lock()
        let recorded2 = written2
        writeCountLock.unlock()
        XCTAssertTrue(recorded2.contains("Fresh B"), "Second quit after cancel must schedule and write Fresh B, got: \(recorded2)")
    }

    // MARK: - H-04

    @MainActor
    func testH35_04_ChoosingOlderSavedVersionUpdatesParentAndDoesNotReenableDiagnosticsAtZIPCreation() throws {
        let incidentID = UUID()
        let spillDir = try XCTUnwrap(FeedbackMaterialWindow.spillDirectoryForTesting)
        let rev4State = makeSpillState(
            sample: "Sample from rev 4",
            notes: "Notes rev 4",
            notesRev: 4,
            includeDiagnostics: false,
            diagEditRev: 4,
            userEditedDiagnostics: true,
            customDiagnostics: "Custom diag rev 4",
            diagContentRev: 4
        )
        let rev9State = makeSpillState(
            sample: "Sample from rev 9",
            notes: "Notes rev 9",
            notesRev: 9,
            includeDiagnostics: true,
            diagEditRev: 9,
            userEditedDiagnostics: true,
            customDiagnostics: "Custom diag rev 9",
            diagContentRev: 9
        )
        let file4 = spillDir.appendingPathComponent("\(incidentID.uuidString).draft-01-rev4.json")
        let file9 = spillDir.appendingPathComponent("\(incidentID.uuidString).draft-02-rev9.json")
        try writeSpillJSON(rev4State, to: file4)
        try writeSpillJSON(rev9State, to: file9)
        // Ensure file9 has newer mtime so the initial probe loads it provisionally last.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: file4.path)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file9.path)

        let store = GeneralFeedbackDraftStore.shared
        store.startNewReport(preserveCurrent: false, allowEvictingOldest: false)
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch(reconcileDiscardTransactions: false) { scanDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { scanDone })

        ErrorFeedback.liveGeneralDraftSnapshotProvider = { id in
            guard store.trackingIncident.id == id else { return nil }
            return store.makeMaterialDraft()
        }

        var openedDraft: IncidentDraft?
        store.openMaterialsWindowHandlerForTesting = { draft in openedDraft = draft }
        defer { store.openMaterialsWindowHandlerForTesting = nil }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let matDraft = try XCTUnwrap(openedDraft)
        let mat = FeedbackMaterialWindow(matDraft)
        FeedbackMaterialWindow.registerRetainedForTesting(mat)
        openedMaterialWindows.append(mat)
        XCTAssertTrue(waitUntil(timeout: 3.0) { mat.hasCompletedInitialSpillProbeForTesting })

        // Provisional preview must NOT push rev 9 into the unedited parent store!
        XCTAssertEqual(store.diagnosticsEditRevision, 0, "Provisional conflict preview must not advance parent diagnosticsEditRevision")

        // Now resolve drafts by picking rev 4 (includeDiagnostics == false).
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            choices.firstIndex(where: { $0.sampleText == "Sample from rev 4" })
        }
        mat.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { mat.editorTextForTesting == "Sample from rev 4" })

        // Both materials window and live parent must reflect rev 4's unchecked diagnostics with fresh rev > 9.
        XCTAssertFalse(mat.includeDiagnosticsStateForTesting)
        XCTAssertFalse(store.includeDiagnostics)
        XCTAssertGreaterThan(store.diagnosticsEditRevision, 9)

        // Calling syncFromLiveParent() + Save Reproduction ZIP must keep diagnostics unchecked!
        _ = mat.syncFromLiveParent()
        XCTAssertFalse(mat.includeDiagnosticsStateForTesting, "syncFromLiveParent must not re-enable diagnostics from rev 9")

        let zipURL = isolation.rootDirectory.appendingPathComponent("h35-04-rev4.zip")
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = { _ in .alertFirstButtonReturn }
        mat.saveZIPDestinationProviderForTesting = { zipURL }
        mat.triggerSaveZIPForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: zipURL.path) })

        // B16: Verify diagnostics.txt exists in the archive, extracts with exit 0, and has exact byte count 0.
        let diagBytes = try extractZIPEntryBytes(from: zipURL, entry: "diagnostics.txt")
        XCTAssertEqual(diagBytes.count, 0, "ZIP saved after choosing rev 4 must contain 0-byte diagnostics.txt")
    }

    // MARK: - H-05

    @MainActor
    func testH35_05_ClosingRecoveredMaterialsSkipsDuplicateOnUneditedQuitAndMergesInPlaceOnEditedQuit() throws {
        let incidentID = UUID()
        let spillDir = try XCTUnwrap(FeedbackMaterialWindow.spillDirectoryForTesting)
        let original = makeSpillState(
            sample: "PRESERVED_SAMPLE_PAYLOAD",
            notes: "Initial notes",
            notesRev: 2,
            includeDiagnostics: true,
            diagEditRev: 2
        )
        let origFile = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        try writeSpillJSON(original, to: origFile)

        let store = GeneralFeedbackDraftStore.shared
        store.startNewReport(preserveCurrent: false, allowEvictingOldest: false)
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch(reconcileDiscardTransactions: false) { scanDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { scanDone })

        var openedDraft: IncidentDraft?
        store.openMaterialsWindowHandlerForTesting = { draft in openedDraft = draft }
        defer { store.openMaterialsWindowHandlerForTesting = nil }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let mat = FeedbackMaterialWindow(try XCTUnwrap(openedDraft))
        FeedbackMaterialWindow.registerRetainedForTesting(mat)
        openedMaterialWindows.append(mat)
        XCTAssertTrue(waitUntil(timeout: 3.0) { mat.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(mat.editorTextForTesting, "PRESERVED_SAMPLE_PAYLOAD")

        // Close ONLY the materials window cleanly without editing (verifies disk backing -> .alreadyPreserved).
        mat.window?.isReleasedWhenClosed = false
        _ = mat.windowShouldClose(try XCTUnwrap(mat.window))
        XCTAssertTrue(waitUntil(timeout: 3.0) { mat.isClosedForTesting })
        XCTAssertTrue(FeedbackMaterialWindow.hasClosedVerifiedBacking(for: incidentID))

        // 1. Quit without editing parent -> R40 F-03 revalidates backing on disk under `.spill.lock`
        //    without rewriting or spawning a duplicate spill file!
        let origInode = (try FileManager.default.attributesOfItem(atPath: origFile.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        let writeCountLock = NSLock()
        var uneditedWriteCount = 0
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            writeCountLock.withLock { uneditedWriteCount += 1 }
            try data.write(to: url, options: .atomic)
        }
        let uneditedBatch = store.persistUnsavedDraftsOnTermination()
        if let uneditedBatch {
            var uneditedOK: Bool?
            FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: uneditedBatch, timeout: 4.0) { uneditedOK = $0 }
            XCTAssertTrue(waitUntil(timeout: 4.0) { uneditedOK != nil })
            XCTAssertEqual(uneditedOK, true)
        }
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        XCTAssertEqual(writeCountLock.withLock { uneditedWriteCount }, 0,
                       "Unedited close of verified recovered draft must revalidate intact backing without rewriting")
        let filesAfterUneditedQuit = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(incidentID.uuidString) && $0.pathExtension == "json" }
        XCTAssertEqual(filesAfterUneditedQuit.count, 1)
        XCTAssertEqual(filesAfterUneditedQuit.first?.lastPathComponent, origFile.lastPathComponent)
        let afterInode = (try FileManager.default.attributesOfItem(atPath: origFile.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertEqual(afterInode, origInode, "Intact backing file must be reused in place without rewrite")

        // 2. Edit parent notes after closing materials, then quit -> must merge into verified backing
        //    and replace ONLY that backing file in place (still 1 file, preserving PRESERVED_SAMPLE_PAYLOAD)!
        store.notes = "Parent edited notes after close"
        let editedBatch = store.persistUnsavedDraftsOnTermination()
        XCTAssertNotNil(editedBatch)
        var flushedOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: editedBatch, timeout: 4.0) { ok in
            flushedOK = ok
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { flushedOK != nil })
        XCTAssertEqual(flushedOK, true)

        let filesAfterEditedQuit = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(incidentID.uuidString) && $0.pathExtension == "json" }
        XCTAssertEqual(filesAfterEditedQuit.count, 1, "Merging parent edits into verified closed backing must not leave conflicting duplicates")
        let mergedData = try Data(contentsOf: try XCTUnwrap(filesAfterEditedQuit.first))
        let merged = try JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: mergedData)
        XCTAssertEqual(merged.notes, "Parent edited notes after close")
        XCTAssertEqual(merged.sampleSlot.text, "PRESERVED_SAMPLE_PAYLOAD")
    }

    // MARK: - H-06

    func testH35_06_ClosingSecondWindowDoesNotDiscardFirstWindowsClaimedFindOrPositionRequest() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("h35-06.md")
        try "# Section\nBody\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: fileURL)

        let searchID = try XCTUnwrap(DocumentPositionStore.searchRequests.setIfNewer(.search, for: fileURL, canonicalPath: canon, arrivalSequence: nil))
        let posID = try XCTUnwrap(DocumentPositionStore.shared.setIfNewer(.line(2), for: fileURL, canonicalPath: canon, arrivalSequence: nil))
        defer {
            DocumentPositionStore.searchRequests.discard(for: fileURL, id: searchID, canonicalPath: canon)
            DocumentPositionStore.shared.discard(for: fileURL, id: posID, canonicalPath: canon)
        }

        let ownerClaimant = UUID()
        let intruderClaimant = UUID()
        XCTAssertTrue(DocumentPositionStore.searchRequests.claim(for: fileURL, id: searchID, claimantID: ownerClaimant, canonicalPath: canon))
        XCTAssertTrue(DocumentPositionStore.shared.claim(for: fileURL, id: posID, claimantID: ownerClaimant, canonicalPath: canon))

        // Direct store-level ownership check: intruder discard must be refused atomically.
        DocumentPositionStore.searchRequests.discard(for: fileURL, id: searchID, claimantID: intruderClaimant, canonicalPath: canon)
        DocumentPositionStore.shared.discard(for: fileURL, id: posID, claimantID: intruderClaimant, canonicalPath: canon)
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: canon)?.id, searchID)
        XCTAssertEqual(DocumentPositionStore.shared.peek(for: fileURL, canonicalPath: canon)?.id, posID)

        // End-to-end Coordinator check: second window mounts same file and tears down while first owns claim.
        let prefs = makeIsolatedPreferences()
        let coordB = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webViewB = makeTestWebView()
        coordB.currentWebView = webViewB
        coordB.render(
            webView: webViewB,
            content: "# Section\nBody\n",
            fileURL: fileURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false
        )
        coordB.teardown(webView: webViewB)

        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: canon)?.id, searchID,
                       "Closing second window must never discard first window's claimed Find request")
        XCTAssertEqual(DocumentPositionStore.shared.peek(for: fileURL, canonicalPath: canon)?.id, posID,
                       "Closing second window must never discard first window's claimed position request")
    }

    // MARK: - H-07

    func testH35_07_TruncatedTSVFreezesFormatAndHeadScopeForReviewAndZIPManifest() throws {
        let tsvURL = isolation.rootDirectory.appendingPathComponent("h35-07-large.tsv")
        var text = "col1\tcol2\n"
        while text.utf8.count < 550 * 1024 {
            text += "row\tpayload_1234567890_abcdefghij\n"
        }
        text += "last_row\tBEYOND_500KB_SENTINEL\n"
        try text.write(to: tsvURL, atomically: true, encoding: .utf8)

        let truncatedPrefix = String(text.prefix(500 * 1024))
        XCTAssertFalse(truncatedPrefix.contains("BEYOND_500KB_SENTINEL"))

        let prefs = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = makeTestWebView()
        coord.currentWebView = webView
        coord.isWebViewLoaded = true
        coord.modelIsTruncated = true
        defer { coord.teardown(webView: webView) }

        var committed = false
        coord.renderJavaScriptEvaluatorForTesting = { _, done in
            DispatchQueue.main.async {
                committed = true
                done(.success(["status": "completed", "tsvLimited": true, "tsvTruncated": true]))
            }
        }
        coord.render(
            webView: webView,
            content: truncatedPrefix,
            fileURL: tsvURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { committed })

        // Simulate renderer reporting an invalid regex Find error on the committed truncated TSV.
        let gen = coord.errorRegistry.scope.uuidString
        let errID = "1"
        let captured = coord.errorRegistry.receive([
            "id": errID,
            "action": "record",
            "generation": gen,
            "kind": "search",
            "reason": "invalidInput",
        ])
        let event = try XCTUnwrap(captured)
        let draft = IncidentDraft(event.incident)
        draft.materialContext = coord.errorRegistry.materialContextForTesting(id: errID)
        XCTAssertEqual(draft.materialContext?.sourceFormat, .tsv)
        XCTAssertEqual(draft.materialContext?.windowScope, .head)

        // Review window checkbox must reflect partial preview, NOT "Include current document".
        let reportWin = IncidentReportWindow(draft: draft)
        openedReportWindows.append(reportWin)
        XCTAssertNotEqual(reportWin.includeDocumentTitleForTesting, ErrorFeedback.text("Include current document"))

        // Reproduction package manifest must record sourceFormat=tsv and windowScope=head.
        let pkg = try FeedbackReproduction.prepare(
            source: try XCTUnwrap(draft.materialContext?.document),
            mode: "document",
            diagnostics: "",
            incident: draft.incident.id,
            originalURL: tsvURL,
            sourceFormat: draft.materialContext?.sourceFormat,
            windowScope: draft.materialContext?.windowScope ?? .full
        )
        let manifestEntry = try XCTUnwrap(pkg.entries.first(where: { $0.name == "manifest.json" }))
        let manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: manifestEntry.data) as? [String: Any])
        XCTAssertEqual(manifest["sourceFormat"] as? String, "tsv")
        XCTAssertEqual(manifest["windowScope"] as? String, "head")
    }

    // MARK: - H-08

    func testH35_08_TSVSourceViewAbove1000RowsDoesNotWarnWhileTruncatedSourceAndPreviewDo() throws {
        let tsvURL = isolation.rootDirectory.appendingPathComponent("h35-08-1001.tsv")
        var text = ""
        for i in 1...1001 { text += "r\(i)\tv\(i)\n" }
        try text.write(to: tsvURL, atomically: true, encoding: .utf8)

        let prefs = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = makeTestWebView()
        coord.currentWebView = webView
        coord.isWebViewLoaded = true
        defer { coord.teardown(webView: webView) }

        var promptCount = 0
        coord.tsvPartialExportConfirmationForTesting = { _, _ in
            promptCount += 1
            return true
        }

        // 1. Source mode, <500 KiB (not byte-truncated): must report complete and NEVER prompt!
        var done1 = false
        coord.renderJavaScriptEvaluatorForTesting = { _, done in
            DispatchQueue.main.async {
                done1 = true
                done(.success(["status": "completed", "tsvLimited": false, "tsvTruncated": false]))
            }
        }
        coord.render(
            webView: webView,
            content: text,
            fileURL: tsvURL,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { done1 })
        let htmlSrc = coord.confirmTSVPartialExportForTesting(kind: .exportHTML)
        let pdfSrc = coord.confirmTSVPartialExportForTesting(kind: .exportPDF)
        XCTAssertTrue(htmlSrc.proceed)
        XCTAssertNil(htmlSrc.panelMessage)
        XCTAssertTrue(pdfSrc.proceed)
        XCTAssertNil(pdfSrc.panelMessage)
        XCTAssertEqual(promptCount, 0)

        // 2. Preview mode, 1,001 rows (tsvLimited: true): MUST warn!
        var done2 = false
        coord.renderJavaScriptEvaluatorForTesting = { _, done in
            DispatchQueue.main.async {
                done2 = true
                done(.success(["status": "completed", "tsvLimited": true, "tsvTruncated": false]))
            }
        }
        coord.render(
            webView: webView,
            content: text,
            fileURL: tsvURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { done2 })
        let prevRes = coord.confirmTSVPartialExportForTesting(kind: .exportHTML)
        XCTAssertNotNil(prevRes.panelMessage)
        XCTAssertEqual(promptCount, 1)

        // 3. Source mode, byte-truncated (>500 KiB TSV): MUST warn!
        let largeTSVURL = isolation.rootDirectory.appendingPathComponent("h35-08-large.tsv")
        var largeText = text
        while largeText.utf8.count < 550 * 1024 { largeText += "pad\t1234567890_abcdefghij\n" }
        try largeText.write(to: largeTSVURL, atomically: true, encoding: .utf8)
        coord.modelIsTruncated = true
        var done3 = false
        coord.renderJavaScriptEvaluatorForTesting = { _, done in
            DispatchQueue.main.async {
                done(.success(["status": "completed", "tsvLimited": false, "tsvTruncated": true]))
                done3 = true
            }
        }
        coord.render(
            webView: webView,
            content: String(largeText.prefix(500 * 1024)),
            fileURL: largeTSVURL,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { done3 })
        let truncRes = coord.confirmTSVPartialExportForTesting(kind: .exportPDF)
        XCTAssertNotNil(truncRes.panelMessage)
        XCTAssertEqual(promptCount, 2)
    }

    // MARK: - H-09

    func testH35_09_FindQueuedWhileLoadingFlushesAfterReadyAndMissingBridgeSurfacesRecovery() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("h35-09.md")
        try "# Hello\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let prefs = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = makeTestWebView()
        coord.currentWebView = webView
        coord.isWebViewLoaded = false
        defer { coord.teardown(webView: webView) }

        coord.render(
            webView: webView,
            content: "# Hello\n",
            fileURL: fileURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false
        )

        // Press Cmd-F while renderer bundle is still loading -> must queue, not drop.
        coord.handleToggleSearch()
        XCTAssertTrue(coord.hasPendingToggleSearchWhileLoadingForTesting)

        var toggleCalls = 0
        coord.toggleSearchEvaluatorForTesting = { _, cb in
            toggleCalls += 1
            cb("opened", nil)
        }
        coord.renderJavaScriptEvaluatorForTesting = { _, done in
            DispatchQueue.main.async {
                done(.success(["status": "completed"]))
            }
        }

        // Complete handshake + render commit -> queued Find flushes automatically.
        coord.simulateRendererReadyForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { toggleCalls == 1 })
        XCTAssertFalse(coord.hasPendingToggleSearchWhileLoadingForTesting)

        // Deliberate close ('closed') must NOT surface a search error notice.
        coord.runToggleSearch(in: webView) { _, cb in cb("closed", nil) }
        XCTAssertFalse(webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .search }))

        // Missing bridge ('missing') after load MUST surface a .search recovery notice.
        coord.runToggleSearch(in: webView) { _, cb in cb("missing", nil) }
        XCTAssertTrue(webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .search }))

        // Successful open ('opened') retires the Find failure notice.
        coord.runToggleSearch(in: webView) { _, cb in cb("opened", nil) }
        XCTAssertFalse(webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .search }))
    }

    // MARK: - H-10

    func testH35_10_BackAndForwardAvailabilityAndDispatchTargetEligibleSavedDocumentWindow() throws {
        let sel = DocumentPathSelection(observeWindows: false)
        let feedbackWin = makeTestWindow()
        let untitledWin = makeTestWindow()
        let docAURL = isolation.rootDirectory.appendingPathComponent("h35-10-a.md")
        let docBURL = isolation.rootDirectory.appendingPathComponent("h35-10-b.md")
        try "# A\n".write(to: docAURL, atomically: true, encoding: .utf8)
        try "# B\n".write(to: docBURL, atomically: true, encoding: .utf8)

        let webViewA = makeTestWebView()
        let webViewB = makeTestWebView()
        let docAWin = makeTestWindow(containing: webViewA)
        let docBWin = makeTestWindow(containing: webViewB)

        // 1. Feedback window alone -> no eligible file-backed target!
        sel.refreshActiveDocumentWindowState(keyWindow: feedbackWin, mainWindow: feedbackWin, currentDocument: nil)
        XCTAssertFalse(sel.hasActiveFileBackedDocumentWindow)
        XCTAssertNil(sel.resolveUniqueFileBackedDocumentTargetWindow(keyWindow: feedbackWin, mainWindow: feedbackWin, currentDocument: nil))

        // 2. Untitled document registered and key -> hasActiveDocumentWindow true, but file-backed false!
        sel.register(nil, for: untitledWin)
        sel.refreshActiveDocumentWindowState(keyWindow: untitledWin, mainWindow: untitledWin, currentDocument: nil)
        XCTAssertTrue(sel.hasActiveDocumentWindow)
        XCTAssertFalse(sel.hasActiveFileBackedDocumentWindow)
        XCTAssertNil(sel.resolveUniqueFileBackedDocumentTargetWindow(keyWindow: untitledWin, mainWindow: untitledWin, currentDocument: nil))

        // 3. Feedback window key while saved doc A is main -> resolves doc A and dispatches Back to A!
        sel.register(docAURL, for: docAWin)
        sel.register(docBURL, for: docBWin)
        sel.refreshActiveDocumentWindowState(keyWindow: feedbackWin, mainWindow: docAWin, currentDocument: nil)
        XCTAssertTrue(sel.hasActiveFileBackedDocumentWindow)
        let targetBehindFeedback = sel.resolveUniqueFileBackedDocumentTargetWindow(keyWindow: feedbackWin, mainWindow: docAWin, currentDocument: nil)
        XCTAssertTrue(targetBehindFeedback === docAWin)

        let prefs = makeIsolatedPreferences()
        let coordA = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let coordB = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        coordA.currentWebView = webViewA
        coordB.currentWebView = webViewB
        coordA.currentFileURL = docAURL
        coordB.currentFileURL = docBURL
        defer {
            coordA.teardown(webView: webViewA)
            coordB.teardown(webView: webViewB)
        }
        var navA: [Int] = []
        var navB: [Int] = []
        coordA.readingHistoryNavigatorForTesting = { navA.append($0) }
        coordB.readingHistoryNavigatorForTesting = { navB.append($0) }

        NotificationCenter.default.post(name: Notification.Name("FluxMarkdown.readingBack"), object: targetBehindFeedback)
        XCTAssertEqual(navA, [-1], "Targeted Back must execute on doc A even when Feedback window is key")
        XCTAssertEqual(navB, [], "Non-target saved document B must not execute Back")

        // 4. Two saved docs: when B is key, Forward dispatches ONLY to B.
        let targetB = sel.resolveUniqueFileBackedDocumentTargetWindow(keyWindow: docBWin, mainWindow: docBWin, currentDocument: nil)
        XCTAssertTrue(targetB === docBWin)
        NotificationCenter.default.post(name: Notification.Name("FluxMarkdown.readingForward"), object: targetB)
        XCTAssertEqual(navA, [-1])
        XCTAssertEqual(navB, [1])
    }

    // MARK: - H-11

    @MainActor
    func testH35_11_MyFeedbackSuppressesEmptyStateDuringSlowInitialAttachmentScanAndIgnoresLateTimedOutResult() throws {
        let suite = "com.xykong.Markdown.test.r35.h11.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let historyFile = isolation.rootDirectory.appendingPathComponent("followup-\(UUID().uuidString).json")

        let scanStarted = DispatchSemaphore(value: 0)
        let allowSlowScanReturn = DispatchSemaphore(value: 0)
        let scanLock = NSLock()
        var scanAttempt = 0

        let dummyJob = FeedbackAttachmentJob(
            incident: ErrorIncident(kind: .general, source: .app),
            notes: "",
            includeDiagnostics: false,
            document: "# Attachment\n",
            displayName: "a.md",
            fingerprint: "fp-h35-11",
            key: "k1",
            receipt: nil,
            sharePublic: false
        )

        FeedbackFollowUpController.defaultAttachmentScanTimeoutForTesting = 0.25
        defer { FeedbackFollowUpController.defaultAttachmentScanTimeoutForTesting = nil }
        let controller = FeedbackFollowUpController(
            file: historyFile,
            openURL: { _ in true },
            defaults: defaults,
            attachmentScanProvider: {
                scanLock.lock()
                scanAttempt += 1
                let n = scanAttempt
                scanLock.unlock()
                if n == 1 {
                    scanStarted.signal()
                    _ = allowSlowScanReturn.wait(timeout: .now() + 4.0)
                    return FeedbackAttachmentMetadataScanResult(jobs: [dummyJob], unreadableIncidentIDs: [], corruptIncidentIDs: [])
                }
                return FeedbackAttachmentMetadataScanResult(jobs: [dummyJob], unreadableIncidentIDs: [], corruptIncidentIDs: [])
            },
            deferInitialLoad: true
        )

        XCTAssertEqual(scanStarted.wait(timeout: .now() + 3.0), .success)
        // Wait for history load to finish while attachment scan is still blocked.
        XCTAssertTrue(waitUntil(timeout: 3.0) { !controller.isLoadingInitialHistory })
        XCTAssertTrue(controller.isLoadingInitialAttachments, "Initial attachment scan must still report loading")
        XCTAssertFalse(controller.shouldShowEmptyState, "Empty state must NOT appear while initial attachment scan is running")

        // Let the slow scan exceed its deadline -> actionable failure, still NOT empty state.
        XCTAssertTrue(waitUntil(timeout: 3.0) { !controller.isLoadingInitialAttachments })
        XCTAssertTrue(controller.attachmentRootUnavailable)
        XCTAssertNotNil(controller.scopedFailures[.attachmentScan])
        XCTAssertFalse(controller.shouldShowEmptyState)

        // Unblock late timed-out scan -> must be ignored and must NOT overwrite the timeout failure!
        allowSlowScanReturn.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertTrue(controller.attachmentRootUnavailable, "Late superseded scan result must be ignored")
        XCTAssertTrue(controller.attachmentJobs.isEmpty)

        // Explicit retry runs on fresh rotated queue and recovers cleanly!
        var retryDone = false
        controller.reloadAttachmentJobs(explicitRefresh: true) { retryDone = true }
        XCTAssertTrue(waitUntil(timeout: 3.0) { retryDone })
        XCTAssertFalse(controller.attachmentRootUnavailable)
        XCTAssertNil(controller.scopedFailures[.attachmentScan])
        XCTAssertEqual(controller.attachmentJobs.count, 1)
    }

    // MARK: - H-12

    func testH35_12_TimedOutDocumentAndResourceReadsCancelCooperativelyAndBoundConcurrency() throws {
        // 1. Direct FeedbackReproduction.document cooperative cancellation.
        let docURL = isolation.rootDirectory.appendingPathComponent("h35-12.md")
        try "# Doc\n![img](img.png)\n".write(to: docURL, atomically: true, encoding: .utf8)
        let imgURL = isolation.rootDirectory.appendingPathComponent("img.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgURL)

        XCTAssertThrowsError(try FeedbackReproduction.document(docURL, shouldCancel: { true })) { err in
            XCTAssertTrue(err is CancellationError)
        }

        // 2. Bounded pool + cancellation across repeated timeouts on document picking and resource validation.
        FeedbackMaterialWindow.maxConcurrentMaterialReadSlotsForTesting = 2
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08
        let mat = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .general, source: .app)))
        openedMaterialWindows.append(mat)
        XCTAssertTrue(waitUntil(timeout: 3.0) { mat.hasCompletedInitialSpillProbeForTesting })

        let releaseWorkers = DispatchSemaphore(value: 0)
        let cancelSeenLock = NSLock()
        var docCancelObservedCount = 0
        mat.documentReaderWithCancelForTesting = { url, shouldCancel in
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline {
                if shouldCancel() {
                    cancelSeenLock.lock()
                    docCancelObservedCount += 1
                    cancelSeenLock.unlock()
                    throw CancellationError()
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            _ = releaseWorkers.wait(timeout: .now() + 0.05)
            return FeedbackReproduction.Snapshot(source: "# \(url.lastPathComponent)")
        }

        for _ in 0..<4 {
            mat.beginChooseDocumentForTesting(docURL)
            XCTAssertTrue(waitUntil(timeout: 2.0) { !mat.isChoosingDocumentForTesting })
        }
        XCTAssertLessThanOrEqual(FeedbackMaterialWindow.maxObservedMaterialReadSlotsSnapshotForTesting, 2,
                                 "Concurrent document read workers must never exceed bounded pool cap")
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            cancelSeenLock.lock(); defer { cancelSeenLock.unlock() }
            return docCancelObservedCount >= 1
        }, "Timed-out document readers must observe cooperative cancellation")

        // Resource validation bounded pool + cancellation across repeated timeouts.
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 5.0
        mat.documentReaderWithCancelForTesting = nil
        mat.beginChooseDocumentForTesting(docURL)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !mat.isChoosingDocumentForTesting })

        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08
        var resCancelObservedCount = 0
        mat.resourceValidatorWithCancelForTesting = { _, _, _, _, shouldCancel in
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline {
                if shouldCancel() {
                    cancelSeenLock.lock()
                    resCancelObservedCount += 1
                    cancelSeenLock.unlock()
                    return false
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            return true
        }
        for _ in 0..<4 {
            var done = false
            mat.applyResourceSelectionAsync([imgURL]) { _ in done = true }
            XCTAssertTrue(waitUntil(timeout: 2.0) { done })
        }
        XCTAssertLessThanOrEqual(FeedbackMaterialWindow.maxObservedMaterialReadSlotsSnapshotForTesting, 2,
                                 "Concurrent resource validators must never exceed bounded pool cap")
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            cancelSeenLock.lock(); defer { cancelSeenLock.unlock() }
            return resCancelObservedCount >= 1
        }, "Timed-out resource validators must observe cooperative cancellation")
    }

    // MARK: - H-13

    func testH35_13_ResolveDraftsPromptAccuratelyReflectsCleanMultiVersionConflictAcrossSixLocales() throws {
        let incidentID = UUID()
        let spillDir = try XCTUnwrap(FeedbackMaterialWindow.spillDirectoryForTesting)
        let v1 = makeSpillState(sample: "Small version 1", notes: "N1", notesRev: 1)
        let v2 = makeSpillState(sample: "Small version 2", notes: "N2", notesRev: 2)
        try writeSpillJSON(v1, to: spillDir.appendingPathComponent("\(incidentID.uuidString).draft-01.json"))
        try writeSpillJSON(v2, to: spillDir.appendingPathComponent("\(incidentID.uuidString).draft-02.json"))

        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        var distinctCleanMulti = Set<String>()
        var distinctMultiWithEdits = Set<String>()
        var distinctSingleWithEdits = Set<String>()

        for locale in locales {
            LocalizationManager.apply(languageCode: locale)
            let unreadableKey = "You edited the current draft while the earlier oversized copy was unreadable. Keep both versions, replace with the restored copy, or keep your current edits."
            let unreadableLocalized = ErrorFeedback.text(unreadableKey)

            let mat = FeedbackMaterialWindow(IncidentDraft(ErrorIncident.restoredGeneralDraft(id: incidentID, environment: DiagnosticEnvironment.current(languagePreference: locale))))
            openedMaterialWindows.append(mat)
            XCTAssertTrue(waitUntil(timeout: 3.0) { mat.hasCompletedInitialSpillProbeForTesting })

            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepCurrent }
            mat.clickRetrySpillRestoreForTesting()
            XCTAssertTrue(waitUntil(timeout: 3.0) { mat.lastConflictPromptInformativeTextForTesting != nil })

            let observed = try XCTUnwrap(mat.lastConflictPromptInformativeTextForTesting)
            XCTAssertNotEqual(observed, unreadableLocalized,
                              "Clean 2-version Resolve Drafts in \(locale) must NOT claim user edits during an unreadable oversized copy")
            let expectedClean = ErrorFeedback.text(
                FeedbackMaterialWindow.spillRestoreConflictInformativeKey(
                    diskCount: 2,
                    hasActualLocalEdits: false,
                    hadPriorUnreadableFailure: false
                )
            )
            XCTAssertEqual(observed, expectedClean, "Locale \(locale) must present the clean multi-version conflict prompt")
            distinctCleanMulti.insert(observed)
            distinctMultiWithEdits.insert(ErrorFeedback.text(
                FeedbackMaterialWindow.spillRestoreConflictInformativeKey(
                    diskCount: 2,
                    hasActualLocalEdits: true,
                    hadPriorUnreadableFailure: false
                )
            ))
            distinctSingleWithEdits.insert(ErrorFeedback.text(
                FeedbackMaterialWindow.spillRestoreConflictInformativeKey(
                    diskCount: 1,
                    hasActualLocalEdits: true,
                    hadPriorUnreadableFailure: false
                )
            ))
            mat.window?.isReleasedWhenClosed = false
            mat.close()
        }
        XCTAssertEqual(distinctCleanMulti.count, 6)
        XCTAssertEqual(distinctMultiWithEdits.count, 6)
        XCTAssertEqual(distinctSingleWithEdits.count, 6)
    }

    // MARK: - H-14

    func testH35_14_QuickLookDiagnosticsClassifiesLegacy300KiBSchema2LedgersWithoutMutating() throws {
        let padding = String(repeating: "x", count: 300 * 1024)

        // 1. Valid 300 KiB legacy schema-2 committed ledger -> "committed"
        let committedURL = isolation.rootDirectory.appendingPathComponent("h35-14-committed.json")
        let committedObj: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-committed-300k",
            "transactionState": "committed",
            "legacyExtra": padding,
        ]
        try JSONSerialization.data(withJSONObject: committedObj).write(to: committedURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: committedURL), "committed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: committedURL.path), "Read-only diagnostics must never delete committed ledger")

        // 2. Valid 300 KiB legacy schema-2 complete active ledger -> "active"
        let activeURL = isolation.rootDirectory.appendingPathComponent("h35-14-active.json")
        let activeObj: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-active-300k",
            "transactionState": "active",
            "editorsRestored": false,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed",
            "preEditors": [:],
            "legacyExtra": padding,
        ]
        try JSONSerialization.data(withJSONObject: activeObj).write(to: activeURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: activeURL), "active")
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeURL.path))

        // 3. 300 KiB malformed JSON -> "unreadable"
        let malformedURL = isolation.rootDirectory.appendingPathComponent("h35-14-malformed.json")
        try ("{\"schemaVersion\": 2, \"broken\":" + padding).data(using: .utf8)!.write(to: malformedURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: malformedURL), "unreadable")

        // 4. 300 KiB incomplete active schema-2 ledger (missing required fields) -> "unreadable"
        let incompleteURL = isolation.rootDirectory.appendingPathComponent("h35-14-incomplete.json")
        let incompleteObj: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-incomplete",
            "transactionState": "active",
            "legacyExtra": padding,
        ]
        try JSONSerialization.data(withJSONObject: incompleteObj).write(to: incompleteURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: incompleteURL), "unreadable")

        // 5. > 2 MiB over-cap schema-2 ledger -> "unreadable"
        let overCapURL = isolation.rootDirectory.appendingPathComponent("h35-14-overcap.json")
        let overCapObj: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-overcap",
            "transactionState": "committed",
            "legacyExtra": String(repeating: "y", count: 2 * 1024 * 1024 + 4096),
        ]
        try JSONSerialization.data(withJSONObject: overCapObj).write(to: overCapURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: overCapURL), "unreadable")
    }
}
