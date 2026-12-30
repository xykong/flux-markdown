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
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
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
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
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


    // MARK: - H-03


    // MARK: - H-04


    // MARK: - H-05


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


    // MARK: - H-12


    // MARK: - H-13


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
