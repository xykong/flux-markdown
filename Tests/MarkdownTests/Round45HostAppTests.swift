import AppKit
import Foundation
import UserNotifications
import WebKit
import XCTest

private final class Host45MockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> Result<(Int, Data), Error>)?

    static func setHandler(_ handler: ((URLRequest) -> Result<(Int, Data), Error>)?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> Result<(Int, Data), Error>)? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let result = handler?(request) ?? .success((404, Data("[]".utf8)))
        switch result {
        case .success(let (code, data)):
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: code,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}
}

final class Round45HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r45-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        resetAllHostHooks()
    }

    override func tearDown() {
        for win in openedMaterialWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedMaterialWindows.removeAll()
        resetAllHostHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllHostHooks() {
        Host45MockURLProtocol.setHandler(nil)
        MainActor.assumeIsolated {
            MarkdownWebView.Coordinator.resetDetachedPreservedConflictsForTesting()
            MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = nil
            MarkdownWebView.Coordinator.preservedConflictRevealHandlerForTesting = nil
        }
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.savePreservedConflictHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.secondaryRecoveryObserverForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.015))
        }
        return predicate()
    }



    // MARK: - F-01 (P0): Keep Both syncs parent report from parentOwnerSnapshot(), preserving retained alternate B's notes across quit


    // MARK: - F-02 (P1): Unverified material spill publication protects destination, preserves predecessor, and blocks clean quit


    // MARK: - F-03 (P1): Failed report whose snapshot disappears before index publish is not indexed as durable or evicted from RAM


    // MARK: - F-04 (P1): One malformed sibling does not block selecting among two readable drafts or strand parent loading


    // MARK: - F-05 (P1): Different parent owners remain distinct in picker, cleanup, and termination reread


    // MARK: - F-06 (P1): Manual material saves and HTML exports fail when post-publication verification finds replaced bytes


    // MARK: - F-07 (P1): Closing a document promotes attached preserved HTML/PDF conflict via production presentation path

    @MainActor
    func testF07_ClosingDocumentPromotesAttachedPreservedConflictViaProductionPresenter() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-teardown", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docURL = dir.appendingPathComponent("doc.md")
        let hiddenHTML = dir.appendingPathComponent(".flux-hidden.html")
        let savedVisible = dir.appendingPathComponent("saved-visible.html")
        try "# Doc".write(to: docURL, atomically: true, encoding: .utf8)
        try Data("<html>HIDDEN-SAVED</html>".utf8).write(to: hiddenHTML)

        var presentedTitle: String?
        var presentedAction: (() -> Void)?
        // Leave `detachedPreservedConflictPresenterForTesting == nil` so the PRODUCTION presenter path runs!
        ErrorFeedback.alertPresenterForTesting = { _, _, title, action in
            presentedTitle = title
            presentedAction = action
        }
        MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = { savedVisible }

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        coord.htmlFileWriterForTesting = { _, _, done in
            done(.failure(DestinationPublicationError.destinationChangedPreservingFile(hiddenHTML, isHiddenStaging: true)))
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>new</html>",
            to: dir.appendingPathComponent("target.html"),
            defaultFilename: "target.html",
            frozenScope: coord.errorRegistry.scope,
            frozenFileURL: docURL,
            frozenSettings: [:],
            frozenUILanguage: "en",
            attemptSequence: 1,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil { coord.pendingPreservedConflictsForTesting.count == 1 })
        XCTAssertNil(presentedTitle, "Must stay attached while document is open")

        // Close document (teardown) -> MUST promote ONCE via production ErrorFeedback.present!
        coord.teardown(webView: webView)
        XCTAssertTrue(waitUntil { presentedTitle != nil })
        XCTAssertEqual(presentedTitle, "Save Preserved Copy…")
        XCTAssertEqual(MarkdownWebView.Coordinator.detachedPreservedConflicts.count, 1)

        // Running the presented recovery action saves the hidden copy and retires the detached record!
        presentedAction?()
        XCTAssertTrue(waitUntil {
            FileManager.default.fileExists(atPath: savedVisible.path)
                && MarkdownWebView.Coordinator.detachedPreservedConflicts.isEmpty
        }, "F-07: Production recovery action must save hidden copy and retire detached entry")
    }

    // MARK: - F-08 (P1): Quit waits for an in-flight Save Preserved Copy operation


    // MARK: - F-09 (P2): Dismissing a preserved-conflict recovery row during an in-flight copy is blocked and failure reveals source


    // MARK: - F-10 (P2): Dismissing a repeated archive cleanup failure clears the current attempt token and leaves no stale quit warning


    // MARK: - F-11 (P2): Repairing a quarantined failed-report snapshot clears snapshotCorrupted and aggregate warning immediately


    // MARK: - F-12 (P2): Corrected self-reply retires stale delivered Notification Center alert


    // MARK: - F-13 (P2): Delayed Quick Look self-test pass from run A does not present after newer run B fails

    @MainActor
    func testF13_DelayedSelfTestPassFromRunASuppressedAfterNewerRunBFails() throws {
        let selfTest = QuickLookSelfTest()
        selfTest.defaultsStoreForTesting = isolation.defaults
        selfTest.pollDelayForTesting = 0.01
        selfTest.cleanupTimeoutForTesting = 5.0
        selfTest.extensionInfoProviderForTesting = {
            (URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"), "1.0", "1")
        }

        let lock = NSLock()
        var runACleanupEntered = false
        let releaseRunACleanup = DispatchSemaphore(value: 0)
        defer { releaseRunACleanup.signal() }

        selfTest.logQueryRunnerForTesting = { _ in
            RegistrationCommandResult(status: 0, output: "Rendered quicklook probe token")
        }
        selfTest.removeDirectoryForTesting = { url in
            lock.withLock { runACleanupEntered = true }
            _ = releaseRunACleanup.wait(timeout: .now() + 5.0)
            try? FileManager.default.removeItem(at: url)
        }

        var presentedEvents: [String] = []
        // Run A succeeds but its fixture cleanup is delayed.
        selfTest.show(
            presentFailure: { _ in presentedEvents.append("A-fail") },
            presentSuccess: { presentedEvents.append("A-pass") }
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runACleanupEntered } && !selfTest.isRunning })

        // Start Run B immediately and make fixture directory creation fail synchronously -> B presents immediately!
        selfTest.createDirectoryForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        selfTest.show(
            presentFailure: { _ in presentedEvents.append("B-fail") },
            presentSuccess: { presentedEvents.append("B-pass") }
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { presentedEvents == ["B-fail"] })

        // Release Run A's delayed cleanup -> A's obsolete pass MUST NOT present after B's failure!
        releaseRunACleanup.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertEqual(presentedEvents, ["B-fail"], "F-13: Obsolete Run A pass must be suppressed after newer Run B already presented failure")
    }

    // MARK: - F-14 (P2): CLI Quick Look self-test preserves captured query error chain and incident ID

    @MainActor
    func testF14_CLIQuickLookSelfTestPreservesDistinctCapturedQueryErrorsAndIncidentID() throws {
        func runCLIProbe(status: Int32) throws -> (QuickLookSelfTest.RunResult, (stdout: String, stderr: String, exitCode: Int32)) {
            let st = QuickLookSelfTest()
            st.defaultsStoreForTesting = isolation.defaults
            st.pollDelayForTesting = 0.005
            st.extensionInfoProviderForTesting = {
                (URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"), "1.0", "1")
            }
            st.logQueryRunnerForTesting = { _ in RegistrationCommandResult(status: status, output: "") }
            var captured: QuickLookSelfTest.RunResult?
            st.startWithResult { captured = $0 }
            XCTAssertTrue(waitUntil(timeout: 5.0) { captured != nil })
            let res = try XCTUnwrap(captured)
            let formatted = CLIErrorGuidance.formatQuickLookSelfTestResult(result: res, languagePreference: "en")
            return (res, formatted)
        }

        let (timeoutRes, timeoutOut) = try runCLIProbe(status: -15)
        let (missingRes, missingOut) = try runCLIProbe(status: -1)

        XCTAssertEqual(timeoutOut.stdout, "quicklook_preview=evidence_unavailable\n")
        XCTAssertEqual(missingOut.stdout, "quicklook_preview=evidence_unavailable\n")
        XCTAssertEqual(timeoutOut.exitCode, 1)
        XCTAssertEqual(missingOut.exitCode, 1)

        // Distinct sanitized POSIX codes (`ETIMEDOUT` = 60 vs `ENOENT` = 2) AND original incident identity preserved!
        XCTAssertTrue(timeoutOut.stderr.contains("NSPOSIXErrorDomain/\(ETIMEDOUT)") || timeoutOut.stderr.contains("code\":\(ETIMEDOUT)") || timeoutOut.stderr.contains("\(ETIMEDOUT)"),
                      "F-14: Timeout CLI stderr must carry sanitized ETIMEDOUT code: \(timeoutOut.stderr)")
        XCTAssertTrue(missingOut.stderr.contains("NSPOSIXErrorDomain/\(ENOENT)") || missingOut.stderr.contains("code\":\(ENOENT)") || missingOut.stderr.contains("\(ENOENT)"),
                      "F-14: Missing-executable CLI stderr must carry sanitized ENOENT code: \(missingOut.stderr)")
        XCTAssertNotEqual(timeoutOut.stderr, missingOut.stderr, "F-14: Timeout and missing-executable CLI errors must be distinguishable")

        // Verify original incident identity is preserved in the CLI-tagged incident via `withCLIContext`.
        let origTimeoutInc = try XCTUnwrap(timeoutRes.capturedIncident)
        let cliTimeoutInc = origTimeoutInc.withCLIContext(environment: [:], stage: "self-test-log-unavailable", reason: .operationFailed)
        XCTAssertEqual(cliTimeoutInc.id, origTimeoutInc.id, "F-14: CLI incident must preserve original incident ID")
        XCTAssertEqual(cliTimeoutInc.source, .cli, "F-14: CLI incident must retain CLI source")
        XCTAssertTrue(cliTimeoutInc.codes.contains { $0.code == Int(ETIMEDOUT) })
        let origMissingInc = try XCTUnwrap(missingRes.capturedIncident)
        let cliMissingInc = origMissingInc.withCLIContext(environment: [:], stage: "self-test-log-unavailable", reason: .operationFailed)
        XCTAssertEqual(cliMissingInc.id, origMissingInc.id)
        XCTAssertTrue(cliMissingInc.codes.contains { $0.code == Int(ENOENT) })
    }
}
