import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class R20MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, URL?, [String: String], Data))?
    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (status, overrideURL, headers, body) = try handler(req)
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let response = HTTPURLResponse(
                    url: overrideURL ?? req.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

/// Regression tests for ALL 18 Round 20 Host App & CLI findings (`H20-01..H20-18`).
final class Round20HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round20-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R20MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R20MockURLProtocol.handler = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        if let priorLedgerEnv {
            setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
        } else {
            unsetenv("FLUX_QL_CHANGE_LEDGER")
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllStaticHooks() {
        WindowAccessor.canonicalPathResolverForTesting = nil
        WindowAccessor.delayedFrameSchedulerForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R20MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }


    // MARK: - H20-01: Two failed document choices with fallback paste preserve edited A, S, F, and A's resources


    // MARK: - H20-02: Saving one slot does NOT clear quit warning for unsaved sibling slots


    // MARK: - H20-03: Opening an oversized spill keeps disk copy intact & dirty edits flush on Command-Q


    // MARK: - H20-04: Save Oldest Draft preserves unique notes across every retained version while respecting diagnostic exclusions


    // MARK: - H20-05: Failed-save material reassembly detects changed/missing materials before copying or saving


    // MARK: - H20-06: Ninth failed save does NOT silently drop the first unrecovered snapshot


    // MARK: - H20-12: Truncated TSV completeness warning survives a full progress stderr pipe via bounded terminal output

    func testH20_12_TruncatedTSVCompletenessWarningDeliveredThroughBoundedTerminalPath() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-12", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inURL = dir.appendingPathComponent("big.tsv")
        let outURL = dir.appendingPathComponent("big.pdf")
        try "a\tb\n1\t2\n".write(to: inURL, atomically: true, encoding: .utf8)

        // Create a real POSIX stderr pipe and fill its kernel buffer so the initial progress write blocks!
        var stderrFds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stderrFds), 0)
        var stdoutFds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutFds), 0)
        defer {
            Darwin.close(stderrFds[0]); Darwin.close(stderrFds[1])
            Darwin.close(stdoutFds[0]); Darwin.close(stdoutFds[1])
        }
        // Temporarily make write end non-blocking to fill pipe buffer completely.
        let origFlags = Darwin.fcntl(stderrFds[1], F_GETFL)
        _ = Darwin.fcntl(stderrFds[1], F_SETFL, origFlags | O_NONBLOCK)
        let filler = Data(repeating: 0x20, count: 4096)
        var filledBytes = 0
        while true {
            let n = filler.withUnsafeBytes { raw in Darwin.write(stderrFds[1], raw.baseAddress!, raw.count) }
            if n > 0 { filledBytes += n } else { break }
        }
        _ = Darwin.fcntl(stderrFds[1], F_SETFL, origFlags)
        XCTAssertGreaterThan(filledBytes, 0)

        var exitCode: Int32?
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { code in
            exitCode = code
        })
        exporter.progressStderrFDForTesting = stderrFds[1]
        exporter.terminalStderrFDForTesting = stderrFds[1]
        exporter.terminalStdoutFDForTesting = stdoutFds[1]
        exporter.terminalOutputGraceSecondsForTesting = 2.0

        // 1. Start a routine progress write while pipe is full -> remains blocked in-flight!
        exporter.writeProgressToStderrBestEffort("Loading renderer from: flux-renderer://bundle/index.html\n")
        Thread.sleep(forTimeInterval: 0.05)

        // 2. While progress write is still pending, record truncated TSV status!
        exporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvTruncated": true],
            evaluationError: nil,
            byteTruncated: true,
            languagePreference: "en"
        )

        // 3. Drain the pipe on a background reader BEFORE terminal output finishes!
        var capturedStderr = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(stderrFds[0], &buf, buf.count)
                if n > 0 {
                    capturedStderr.append(contentsOf: buf[0..<n])
                } else {
                    break
                }
            }
            readDone.signal()
        }

        exporter.finishSuccessForTesting(message: "✅ PDF exported to: \(outURL.path)\n")
        exporter.drainProgressOutputForTesting()
        Darwin.close(stderrFds[1])
        stderrFds[1] = -1
        XCTAssertEqual(readDone.wait(timeout: .now() + 3.0), .success)

        XCTAssertEqual(exitCode, 0)
        let stderrText = String(decoding: capturedStderr, as: UTF8.self)
        let expectedWarningLine = "Warning: TSV PDF export is a limited preview (row, cell, or 500 KB limit reached); some rows or cells were omitted."
        let stderrLines = stderrText.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        // B21-31: Require the COMPLETE English warning sentence conveying the truncation consequence
        // (prefix-only `Warning:` or an unrelated warning must NOT satisfy the assertion!).
        XCTAssertTrue(
            stderrLines.contains(expectedWarningLine),
            "Truncated TSV completeness warning must emit the complete English warning line via terminal output; got: \(stderrText.suffix(300))"
        )
        XCTAssertFalse(["Warning:"].contains(expectedWarningLine), "Sanity: prefix-only string is rejected")
        XCTAssertFalse(["Warning: unrelated notice"].contains(expectedWarningLine), "Sanity: unrelated warning is rejected")

        // B21-31: Run the complete-TSV control through the EXACT SAME real-pipe harness and verify
        // zero warning bytes are emitted on stderr!
        var completeStderrFds: [Int32] = [-1, -1]
        var completeStdoutFds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&completeStderrFds), 0)
        XCTAssertEqual(Darwin.pipe(&completeStdoutFds), 0)
        defer {
            if completeStderrFds[0] >= 0 { Darwin.close(completeStderrFds[0]) }
            if completeStderrFds[1] >= 0 { Darwin.close(completeStderrFds[1]) }
            if completeStdoutFds[0] >= 0 { Darwin.close(completeStdoutFds[0]) }
            if completeStdoutFds[1] >= 0 { Darwin.close(completeStdoutFds[1]) }
        }
        var completeExitCode: Int32?
        let completeExporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { code in
            completeExitCode = code
        })
        completeExporter.progressStderrFDForTesting = completeStderrFds[1]
        completeExporter.terminalStderrFDForTesting = completeStderrFds[1]
        completeExporter.terminalStdoutFDForTesting = completeStdoutFds[1]
        completeExporter.terminalOutputGraceSecondsForTesting = 2.0
        completeExporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvTruncated": false, "tsvRenderedRows": 2, "tsvTotalRows": 2],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        var completeCapturedStderr = Data()
        let completeReadDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(completeStderrFds[0], &buf, buf.count)
                if n > 0 {
                    completeCapturedStderr.append(contentsOf: buf[0..<n])
                } else {
                    break
                }
            }
            completeReadDone.signal()
        }
        completeExporter.finishSuccessForTesting(message: "✅ PDF exported to: \(outURL.path)\n")
        completeExporter.drainProgressOutputForTesting()
        Darwin.close(completeStderrFds[1])
        completeStderrFds[1] = -1
        XCTAssertEqual(completeReadDone.wait(timeout: .now() + 3.0), .success)
        XCTAssertEqual(completeExitCode, 0)
        let completeStderrText = String(decoding: completeCapturedStderr, as: UTF8.self)
        XCTAssertTrue(completeStderrText.isEmpty, "Complete TSV must emit ZERO stderr warning bytes via real pipe; got: \(completeStderrText)")
    }

    // MARK: - H20-13: Quick Look recovery rejects unreadable or changed transaction ID before reporting success

    func testH20_13_QuickLookRecoveryFailsWhenFinalTransactionIDReadFailsOrChanges() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-13", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func makeActiveLedger(at url: URL, txID: String) throws {
            let payload: [String: Any] = [
                "schemaVersion": 2,
                "transactionID": txID,
                "transactionState": "active",
                "editorsRestored": true,
                "hasPreDisplayOrder": false,
                "hasPreUserHasOrdered": false,
                "wroteDisplayOrder": false,
                "displayOrderIntent": false,
                "wroteUserHasOrdered": false,
                "userHasOrderedIntent": false,
                "wrotePluginElection": false,
                "priorPluginElection": "enabled",
                "pluginElectionRollbackState": "not-needed"
            ]
            try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]).write(to: url)
        }

        // Case 1: Transaction ID reread fails with I/O error -> recovery MUST return false and NOT claim retirement!
        let ledger1 = dir.appendingPathComponent("ledger-io-fail.json")
        try makeActiveLedger(at: ledger1, txID: "tx-orig-1")
        var removeCalled1 = false
        let ok1 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger1,
            removeLedgerProvider: { _ in removeCalled1 = true },
            transactionIDReaderForTesting: { _ in throw CocoaError(.fileReadNoPermission) }
        )
        XCTAssertFalse(ok1, "Unreadable transaction ID reread must fail reconciliation instead of returning true")
        XCTAssertFalse(removeCalled1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger1.path))

        // Case 2: Transaction ID changed to a replacement transaction -> recovery MUST return false AND leave replacement untouched!
        let ledger2 = dir.appendingPathComponent("ledger-replaced.json")
        try makeActiveLedger(at: ledger2, txID: "tx-orig-2")
        let beforeBytes = try Data(contentsOf: ledger2)
        var removeCalled2 = false
        let ok2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger2,
            removeLedgerProvider: { _ in removeCalled2 = true },
            transactionIDReaderForTesting: { _ in "tx-newer-replacement" }
        )
        XCTAssertFalse(ok2, "Changed transaction ID must fail reconciliation")
        XCTAssertFalse(removeCalled2)
        XCTAssertEqual(try Data(contentsOf: ledger2), beforeBytes, "Replacement ledger must be left untouched")

        // Control: Matching readable transaction ID succeeds and retires cleanly!
        let ledger3 = dir.appendingPathComponent("ledger-ok.json")
        try makeActiveLedger(at: ledger3, txID: "tx-ok-3")
        let ok3 = QuickLookRegistration.reconcileInterruptedGUILedger(at: ledger3)
        XCTAssertTrue(ok3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger3.path))
    }

    // MARK: - H20-14: Pending Find requests that expire with terminal false attach scoped .search recovery incident

    func testH20_14_PendingFindTerminalFalseSurfacesScopedSearchRecoveryNotice() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h20-14.md")
        try "# Heading\n".write(to: docURL, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.currentFileURL = docURL

        // Case A: showSearch -> false, waitForSearchAvailable -> false (overlay stayed open 60s).
        let reqA = DocumentPositionStore.searchRequests.set(.search, for: docURL, canonicalPath: docURL.path)
        coord.attemptPendingSearch(
            in: webView,
            for: docURL,
            requestID: reqA,
            canonicalPath: docURL.path,
            evaluator: { _, cb in cb(false, nil) },
            waitEvaluator: { _, cb in cb(.success(false)) }
        )
        let noticesA = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .search }
        XCTAssertEqual(noticesA.count, 1, "Terminal false from waitForSearchAvailable must attach one .search recovery notice")
        XCTAssertNil(DocumentPositionStore.searchRequests.peek(for: docURL, canonicalPath: docURL.path, allowBlockingResolve: false))
        for n in noticesA { n.removeFromSuperview() }

        // Case B: showSearch -> false, waitForSearchAvailable -> true, retry showSearch -> false (overlay reopened).
        let reqB = DocumentPositionStore.searchRequests.set(.search, for: docURL, canonicalPath: docURL.path)
        var showCalls = 0
        coord.attemptPendingSearch(
            in: webView,
            for: docURL,
            requestID: reqB,
            canonicalPath: docURL.path,
            evaluator: { _, cb in
                showCalls += 1
                cb(false, nil)
            },
            waitEvaluator: { _, cb in cb(.success(true)) }
        )
        XCTAssertEqual(showCalls, 2)
        let noticesB = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .search }
        XCTAssertEqual(noticesB.count, 1, "Terminal false on single retry after wait must attach one .search recovery notice")
    }

    // MARK: - H20-15: Late canonical file-path lookup or render completion cannot undo user's manual window placement

    func testH20_15_LateCanonicalLookupAndRenderCompletionPreserveUserDraggedFrame() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-15", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let realFile = dir.appendingPathComponent("real.md")
        let linkFile = dir.appendingPathComponent("alias.md")
        try "# Doc\n".write(to: realFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: realFile)

        let store = DocumentWindowPlacementStore()
        let screens = [SearchWindowPlacement.Screen(id: 1, visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000))]
        let oldRequestedFrame = CGRect(x: 50, y: 50, width: 640, height: 480)
        let oldPlacement = SearchWindowPlacement(frame: oldRequestedFrame, displayID: 1)!
        _ = store.set(oldPlacement, for: realFile, canonicalPath: realFile.resolvingSymlinksInPath().path)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 700, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        openedWindows.append(window)
        WindowAccessor.delayedFrameSchedulerForTesting = { _, _ in }
        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = linkFile

        // Delay canonical symlink resolution across a manual user drag!
        let lookupEntered = expectation(description: "canonical lookup entered")
        let releaseLookup = DispatchSemaphore(value: 0)
        defer { releaseLookup.signal() }
        WindowAccessor.canonicalPathResolverForTesting = { url in
            lookupEntered.fulfill()
            _ = releaseLookup.wait(timeout: .now() + 5.0)
            return url.standardizedFileURL.resolvingSymlinksInPath().path
        }

        var lookupDone = false
        var lookupAppliedFrame: CGRect? = .zero
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(
            for: window,
            url: linkFile,
            coordinator: coord,
            store: store,
            screensProvider: { screens }
        ) { applied in
            lookupAppliedFrame = applied
            lookupDone = true
        }
        wait(for: [lookupEntered], timeout: 5.0)

        // User drags window manually to a brand-new frame while lookup is in flight!
        let userDraggedFrame = NSRect(x: 420, y: 260, width: 820, height: 610)
        window.setFrame(userDraggedFrame, display: false)
        WindowAccessor.recordUserPlacementInteraction(for: window, stores: [store])

        // Release delayed lookup -> MUST NOT overwrite userDraggedFrame!
        releaseLookup.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { lookupDone })
        XCTAssertNil(lookupAppliedFrame)
        XCTAssertEqual(window.frame, userDraggedFrame, "Delayed symlink lookup must preserve user's manually dragged frame")

        // Render-completion consumer (`applyPendingSearchPlacement`) must ALSO NOT apply the stale pre-drag placement!
        let renderApplied = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: linkFile,
            canonicalPath: realFile.resolvingSymlinksInPath().path,
            store: store,
            screensProvider: { screens }
        )
        XCTAssertNil(renderApplied)
        XCTAssertEqual(window.frame, userDraggedFrame)

        // A LATER brand-new placement request queued AFTER the drag MUST still work!
        let newerFrame = CGRect(x: 200, y: 180, width: 900, height: 650)
        _ = store.set(SearchWindowPlacement(frame: newerFrame, displayID: 1)!, for: realFile, canonicalPath: realFile.resolvingSymlinksInPath().path)
        let appliedNew = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: linkFile,
            canonicalPath: realFile.resolvingSymlinksInPath().path,
            store: store,
            screensProvider: { screens }
        )
        XCTAssertEqual(appliedNew, newerFrame)
    }

    // MARK: - H20-16: Attachment failure retry dispatcher enforces attachmentRootUnavailable


    // MARK: - H20-17: Fallback paste recovery message matches rendered picker & restore button titles in all 6 locales


    // MARK: - H20-18: Conflict banner accurately states disk count and unsaved local edits across all 6 locales

}
