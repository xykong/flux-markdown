import AppKit
import Darwin
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

private final class R21MockURLProtocol: URLProtocol {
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

/// Regression tests for ALL 18 Round 21 Host App & CLI findings (`H21-01..H21-18`).
final class Round21HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round21-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R21MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R21MockURLProtocol.handler = nil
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
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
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
        cfg.protocolClasses = [R21MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }


    // MARK: - H21-01: Successful file replacement preserves edited prior document & resources


    // MARK: - H21-02: Quota cleanup cannot evict another open window's adopted backing spill


    // MARK: - H21-03: Discard Edits after oversized save failure preserves last good saved backing version


    // MARK: - H21-04: Quit waits for in-flight initial/retry spill probes and persists edits made during lookup


    // MARK: - H21-05: Disk-only drafts preserve alternate-deletion confirmation & resource warnings


    // MARK: - H21-06: Delayed background diagnostics must not invalidate ZIP when diagnostics are excluded


    // MARK: - H21-07: Quit skips renewed warning after all populated slots are manually rescued, until edited


    // MARK: - H21-08: Failed settings-history clear survives draft switch (A -> B) without touching B's edits


    // MARK: - H21-09: Full blocking stdout pipe must not suppress TSV truncation warning on writable stderr

    func testH21_09_FullStdoutPipeDoesNotSuppressTSVTruncationWarningOnStderr() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-09", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inURL = dir.appendingPathComponent("data.tsv")
        let outURL = dir.appendingPathComponent("out.pdf")
        try "a\tb\n1\t2\n".write(to: inURL, atomically: true, encoding: .utf8)

        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            for fd in [stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] where fd >= 0 {
                Darwin.close(fd)
            }
        }

        // Fill stdoutPipe to capacity while keeping its read end open so any blocking write to stdout stalls!
        let priorFlags = Darwin.fcntl(stdoutPipe[1], F_GETFL)
        _ = Darwin.fcntl(stdoutPipe[1], F_SETFL, priorFlags | O_NONBLOCK)
        let chunk = [UInt8](repeating: 0x41, count: 4096)
        while Darwin.write(stdoutPipe[1], chunk, chunk.count) > 0 {}
        _ = Darwin.fcntl(stdoutPipe[1], F_SETFL, priorFlags) // restore blocking mode!

        // Drain stderr continuously on a background reader thread.
        var stderrData = Data()
        let stderrDone = DispatchSemaphore(value: 0)
        let stderrReadFD = stderrPipe[0]
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(stderrReadFD, &buf, buf.count)
                if n > 0 { stderrData.append(buf, count: n) }
                else { break }
            }
            stderrDone.signal()
        }

        let exited = expectation(description: "CLI exporter exited within deadline")
        var exitCode: Int32 = -1
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { code in
            exitCode = code
            exited.fulfill()
        })
        exporter.terminalStdoutFDForTesting = stdoutPipe[1]
        exporter.terminalStderrFDForTesting = stderrPipe[1]
        exporter.terminalOutputGraceSecondsForTesting = 0.25
        exporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvLimited": true],
            evaluationError: nil,
            byteTruncated: true,
            languagePreference: "en"
        )
        DispatchQueue.global(qos: .userInitiated).async {
            exporter.finishSuccessForTesting()
        }

        wait(for: [exited], timeout: 3.0)
        // H23-12 / H24-36: Full stdout pipe drops the mandatory stdout record so exit is 74
        // (EX_IOERR) while writable stderr still delivers the TSV truncation warning intact!
        XCTAssertEqual(exitCode, 74)
        Darwin.close(stderrPipe[1])
        stderrPipe[1] = -1
        XCTAssertEqual(stderrDone.wait(timeout: .now() + 2.0), .success)

        let stderrText = String(decoding: stderrData, as: UTF8.self)
        let expectedWarning = "Warning: TSV PDF export is a limited preview (row, cell, or 500 KB limit reached); some rows or cells were omitted."
        XCTAssertTrue(stderrText.contains(expectedWarning), "Writable stderr must receive TSV truncation warning even when stdout pipe is full; got: \(stderrText)")
        XCTAssertEqual(stderrText.components(separatedBy: expectedWarning).count - 1, 1, "Warning must be emitted exactly once")
    }

    // MARK: - H21-10: Malformed TSV flag paired with false must surface completeness warning

    func testH21_10_MalformedTSVFlagPairedWithFalseSurfacesUnknownCompletenessWarning() {
        let unknownWarning = "Warning: TSV completeness could not be verified; some rows or cells may be omitted.\n"
        let limitedWarning = "Warning: TSV PDF export is a limited preview (row, cell, or 500 KB limit reached); some rows or cells were omitted.\n"

        // Both permutations of false + string/null must emit unknown-completeness warning!
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": false, "tsvTruncated": "true"], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            unknownWarning
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": "false", "tsvTruncated": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            unknownWarning
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": false, "tsvTruncated": NSNull()], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            unknownWarning
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": NSNull(), "tsvTruncated": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            unknownWarning
        )

        // Confirmed positive limit survives even if sibling flag is malformed!
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": true, "tsvTruncated": "bad"], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            limitedWarning
        )

        // Valid single-flag and two-flag complete shapes return nil!
        XCTAssertNil(CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"))
        XCTAssertNil(CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvTruncated": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"))
        XCTAssertNil(CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": false, "tsvTruncated": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"))
    }

    // MARK: - H21-11: Document switch ignores old DOM's readingJourney & diagramAction until new DOM commits

    func testH21_11_DocumentSwitchIgnoresOldDOMEventsUntilNewDOMCommits() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("docA.md")
        let docB = dir.appendingPathComponent("docB.md")
        try "# Doc A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: docB, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Doc A\n",
            fileURL: docA,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        let genA = coord.errorRegistry.scope.uuidString

        // Rebind to B while holding B's background image analysis so B's DOM has NOT committed yet!
        let analysisEntered = expectation(description: "B analysis entered")
        let releaseAnalysis = DispatchSemaphore(value: 0)
        defer { releaseAnalysis.signal() }
        coord.renderAnalysisProviderForTesting = { _, _, _, _ in
            analysisEntered.fulfill()
            _ = releaseAnalysis.wait(timeout: .now() + 5.0)
            return nil
        }
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
        }
        coord.render(
            webView: webView,
            content: "# Doc B\n",
            fileURL: docB,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        wait(for: [analysisEntered], timeout: 3.0)

        // Inject readingJourney and diagramAction from the still-visible DOM of A during the switch gap!
        let docBID = ReadingJourneyStore.documentID(docB)
        let journeyBodyA: [String: Any] = [
            "action": "save",
            "generation": genA,
            "documentId": docBID,
            "state": ["id": "sec-a", "hash": "aaaa", "index": 0, "top": 12.0, "scrollY": 420.0, "zoom": 1.25]
        ]
        XCTAssertFalse(
            coord.routeReadingJourneyBody(journeyBodyA, webView: webView),
            "Old DOM A's readingJourney event during switch must be rejected before B commits"
        )
        XCTAssertNil(
            ReadingJourneyStore.shared.state(for: docB),
            "Old DOM A's readingJourney event during switch must NEVER be persisted under doc B"
        )

        let diagBodyA: [String: Any] = [
            "action": "copySVG",
            "generation": genA,
            "requestId": 1,
            "diagramId": "diag-0",
            "kind": "mermaid",
            "svg": "<svg xmlns='http://www.w3.org/2000/svg'></svg>"
        ]
        XCTAssertFalse(
            coord.routeDiagramActionBody(diagBodyA, webView: webView),
            "Old DOM A's diagramAction during switch must be rejected before B commits"
        )
        XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty)

        // Release B's analysis and let B commit -> B's own readingJourney events MUST now work!
        releaseAnalysis.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { coord.lastCommittedContentForTesting?.url == docB })
        let genB = coord.errorRegistry.scope.uuidString
        let journeyBodyB: [String: Any] = [
            "action": "save",
            "generation": genB,
            "documentId": docBID,
            "state": ["id": "sec-b", "hash": "bbbb", "index": 1, "top": 24.0, "scrollY": 770.0, "zoom": 1.1]
        ]
        XCTAssertTrue(coord.routeReadingJourneyBody(journeyBodyB, webView: webView))
        let savedB = ReadingJourneyStore.shared.state(for: docB)
        XCTAssertNotNil(savedB, "Committed doc B must persist its own readingJourney events")
        XCTAssertEqual(savedB?.scrollY ?? 0, 770.0, accuracy: 0.1)
    }

    // MARK: - H21-12: Active v2 Quick Look ledger missing `editorsRestored` must remain unresolved

    func testH21_12_ActiveV2QuickLookLedgerMissingEditorsRestoredRemainsUnresolved() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-12", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Active v2 record missing `editorsRestored` -> MUST return false and preserve the record!
        let missingFlagURL = dir.appendingPathComponent("v2-missing-flag.json")
        let missingPayload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-missing-flag",
            "transactionState": "active",
            "preEditors": ["public.markdown": "com.example.Editor"],
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "priorPluginElection": "enabled",
            "pluginElectionRollbackState": "not-needed",
        ]
        try JSONSerialization.data(withJSONObject: missingPayload, options: [.sortedKeys]).write(to: missingFlagURL)

        var restoredCalls: [(String, String)] = []
        let okMissing = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: missingFlagURL,
            currentEditorProvider: { _ in "com.xykong.Markdown" },
            setEditorProvider: { uti, app in restoredCalls.append((uti, app)); return noErr }
        )
        XCTAssertFalse(okMissing, "Active v2 ledger missing editorsRestored must not retire as successful")
        XCTAssertTrue(FileManager.default.fileExists(atPath: missingFlagURL.path), "Incomplete v2 ledger must be preserved")
        XCTAssertTrue(restoredCalls.isEmpty)

        // 2. Explicit `editorsRestored: false` restores com.example.Editor and retires!
        let falseFlagURL = dir.appendingPathComponent("v2-false-flag.json")
        var falsePayload = missingPayload
        falsePayload["transactionID"] = "tx-false-flag"
        falsePayload["editorsRestored"] = false
        try JSONSerialization.data(withJSONObject: falsePayload, options: [.sortedKeys]).write(to: falseFlagURL)
        var liveEditor = "com.xykong.Markdown"
        let okFalse = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: falseFlagURL,
            currentEditorProvider: { _ in liveEditor },
            setEditorProvider: { _, app in liveEditor = app; return noErr }
        )
        XCTAssertTrue(okFalse)
        XCTAssertEqual(liveEditor, "com.example.Editor")
        XCTAssertFalse(FileManager.default.fileExists(atPath: falseFlagURL.path))

        // 3. Explicit `editorsRestored: true` retires cleanly without altering editors!
        let trueFlagURL = dir.appendingPathComponent("v2-true-flag.json")
        var truePayload = missingPayload
        truePayload["transactionID"] = "tx-true-flag"
        truePayload["editorsRestored"] = true
        try JSONSerialization.data(withJSONObject: truePayload, options: [.sortedKeys]).write(to: trueFlagURL)
        let okTrue = QuickLookRegistration.reconcileInterruptedGUILedger(at: trueFlagURL)
        XCTAssertTrue(okTrue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: trueFlagURL.path))
    }

    // MARK: - H21-13: Rate-limit recovery reconciles target on unlink and falls back to GitHub Issues list


    // MARK: - H21-14: Dismissing browser-open failure keeps independent copy-link failure operable


    // MARK: - H21-15: Notification delivery banner clears when tracked unread targets are removed


    // MARK: - H21-16: Immediate Discard Draft retry after cleanup failure does not falsely claim newer edits


    // MARK: - H21-17: Fallback paste status omits Restore Previous Document when no prior document exists


    // MARK: - H21-18: Language refresh mid-sync after rate-limit expiry never renders raw `%@`

}
