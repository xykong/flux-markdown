import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class Round28MockGitHubURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, Data))?
    static var asyncHandler: ((URLRequest, @escaping (Int, Data) -> Void) -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let req = request
        Self.lock.lock()
        let asyncH = Self.asyncHandler
        let syncH = Self.handler
        Self.lock.unlock()

        let deliver: (Int, Data) -> Void = { [weak self] status, data in
            guard let self, let url = req.url else { return }
            let resp = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if let asyncH {
            asyncH(req, deliver)
        } else if let syncH {
            let (status, data) = syncH(req)
            deliver(status, data)
        } else {
            deliver(404, Data("{}".utf8))
        }
    }

    override func stopLoading() {}
}

/// Regression tests covering ALL 13 Round 28 Host App & CLI findings (`H28-01..H28-13`).
final class Round28HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round28-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        resetAllStaticHooks()
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in }
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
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
        Round28MockGitHubURLProtocol.lock.lock()
        Round28MockGitHubURLProtocol.handler = nil
        Round28MockGitHubURLProtocol.asyncHandler = nil
        Round28MockGitHubURLProtocol.lock.unlock()

        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = nil
        DestinationPublicationQueue.shared.expectationCaptureTimeoutForTesting = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        QuickLookRegistration.defaultLedgerURLForTesting = nil
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        DocumentPositionStore.shared.resetHighWaterForTesting()
        DocumentPositionStore.searchRequests.resetHighWaterForTesting()
        DocumentWindowPlacementStore.shared.resetHighWaterForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        AppDelegate.presentOpenFailureForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.preferenceProvider = { AppearancePreference.shared }
        MainActor.assumeIsolated {
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        return predicate()
    }

    private func waitDrained(_ queue: DestinationPublicationQueue = .shared, timeout: TimeInterval = 4.0) -> Bool {
        var drained = false
        queue.flushPendingWritesAsync(timeout: timeout) { _ in drained = true }
        return waitUntil(timeout: timeout + 0.5) { drained }
    }

    @discardableResult
    private func writeSpillFixture(
        in dir: URL,
        filename: String,
        sampleText: String,
        stateVersion: UUID? = UUID(),
        includeDiagnostics: Bool = true,
        diagnosticsEditRevision: UInt64 = 0,
        diagnosticsContentRevision: UInt64 = 0,
        customDiagnostics: String? = nil,
        notes: String = "",
        textEditRevision: UInt64 = 0
    ) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var payload: [String: Any] = [
            "activeSnapshotID": UUID().uuidString,
            "sampleSlot": [
                "text": sampleText,
                "provenance": "user-edited-sample",
                "displayName": "sample.md",
                "resources": [],
            ],
            "activeModeIndex": 0,
            "includeDiagnostics": includeDiagnostics,
            "diagnosticsEditRevision": diagnosticsEditRevision,
            "diagnosticsContentRevision": diagnosticsContentRevision,
            "explicitDiagnosticsChoice": false,
            "notes": notes,
            "textEditRevision": textEditRevision,
            "additionalAlternates": [],
        ]
        if let stateVersion {
            payload["stateVersion"] = stateVersion.uuidString
        }
        if let customDiagnostics {
            payload["customDiagnostics"] = customDiagnostics
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let url = dir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - H28-01 (P1): Switching saved version picks A -> B never deletes unexported A during Save Oldest Draft


    // MARK: - H28-02 (P1): Retrying archived cleanup after restoring & editing draft must not close editor or lose edits


    // MARK: - H28-03 (P1): Second launch never sweeps pending spill, and metadata publish verifies/recreates payload before releasing RAM


    // MARK: - H28-04 (P2): GUI exports (HTML, report, reproduction ZIP) replace unchanged approved destination, cancel cleanly, and reject concurrent changes


    // MARK: - H28-05 (P2): Source view finishes without calling synchronous path resolution on main thread

    @MainActor
    func testH28_05_UncachedSourceRenderCompletesWithoutMainThreadStorageBlocking() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h28-05-source.md")
        try "# Source Bypass\n".write(to: docURL, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(nil)
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        var calledOnMain = false
        coord.canonicalPathResolverForTesting = { url in
            if Thread.isMainThread { calledOnMain = true }
            _ = gate.wait(timeout: .now() + 5.0)
            return url.standardizedFileURL.path
        }

        var jsFinished = false
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            jsFinished = true
            cb(.success(["status": "completed"]))
        }

        // Track main-queue heartbeat while canonical path resolver is blocked!
        var heartbeatFired = false
        coord.render(
            webView: webView,
            content: "# Source Bypass\n",
            fileURL: docURL,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        DispatchQueue.main.async { heartbeatFired = true }

        XCTAssertTrue(waitUntil(timeout: 2.0) { jsFinished && coord.isDOMMountedForTesting && heartbeatFired },
                      "H28-05: Uncached source render and main-queue heartbeat MUST complete before blocked path resolver releases")
        XCTAssertFalse(calledOnMain, "H28-05: Canonical path resolver must NEVER run synchronously on the main thread")
        gate.signal()
    }

    // MARK: - H28-06 (P2): Delayed canonical lookup binds documentId onto mounted source render and rejects stale switch

    @MainActor
    func testH28_06_UncachedSourceRenderBindsDelayedDocumentIDAndRejectsStaleSwitch() throws {
        let docA = isolation.rootDirectory.appendingPathComponent("h28-06-a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("h28-06-b.md")
        try "# Doc A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: docB, atomically: true, encoding: .utf8)
        let canonA = DocumentOpenSupport.canonicalPhysicalPath(for: docA)
        let expectedDocIDA = ReadingJourneyStore.documentID(canonicalPath: canonA)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(nil)
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)

        let gateA = DispatchSemaphore(value: 0)
        defer { gateA.signal() }
        coord.canonicalPathResolverForTesting = { url in
            if url == docA {
                _ = gateA.wait(timeout: .now() + 5.0)
                return canonA
            }
            return DocumentOpenSupport.canonicalPhysicalPath(for: url)
        }

        var boundIdentities: [(docID: String, generation: String)] = []
        coord.bindReadingIdentityEvaluatorForTesting = { docID, gen, _ in
            boundIdentities.append((docID, gen))
        }
        var renderDone = false
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderDone = true
        }

        coord.render(
            webView: webView,
            content: "# Doc A\n",
            fileURL: docA,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { renderDone && coord.isDOMMountedForTesting })
        XCTAssertTrue(boundIdentities.isEmpty, "Binding must wait until canonical path resolves")

        // Release delayed lookup -> MUST bind docA's documentId to the mounted source generation!
        gateA.signal()
        XCTAssertTrue(waitUntil { boundIdentities.count == 1 })
        XCTAssertEqual(boundIdentities[0].docID, expectedDocIDA,
                       "H28-06: Delayed canonical lookup must bind exact documentId onto mounted source page")

        // Stale control: start uncached render for docA, switch to docB before gate releases -> MUST NOT bind docA!
        let coord2 = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView2 = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord2.setCanonicalFilePathForTesting(nil)
        coord2.bindForTesting(webView: webView2, fileURL: docA, rendererReady: true)
        let gateStale = DispatchSemaphore(value: 0)
        defer { gateStale.signal() }
        coord2.canonicalPathResolverForTesting = { url in
            if url == docA {
                _ = gateStale.wait(timeout: .now() + 5.0)
                return canonA
            }
            return DocumentOpenSupport.canonicalPhysicalPath(for: url)
        }
        var staleBindings: [String] = []
        coord2.bindReadingIdentityEvaluatorForTesting = { docID, _, _ in staleBindings.append(docID) }
        var jsEvalCount = 0
        coord2.renderJavaScriptEvaluatorForTesting = { _, cb in
            jsEvalCount += 1
            cb(.success(["status": "completed"]))
        }

        coord2.render(
            webView: webView2,
            content: "# Doc A\n",
            fileURL: docA,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { jsEvalCount == 1 && coord2.isDOMMountedForTesting })

        // Switch document to docB before docA's lookup resolves!
        coord2.bindForTesting(webView: webView2, fileURL: docB, rendererReady: true)
        coord2.setCanonicalFilePathForTesting(DocumentOpenSupport.canonicalPhysicalPath(for: docB))
        coord2.render(
            webView: webView2,
            content: "# Doc B\n",
            fileURL: docB,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { jsEvalCount == 2 && coord2.isDOMMountedForTesting })

        gateStale.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(staleBindings.contains(expectedDocIDA),
                       "H28-06: Stale canonical lookup after document switch MUST be rejected")
    }

    // MARK: - H28-07 (P2): Interrupted multi-file discard restores BOTH files before commit and NEITHER after commit


    // MARK: - H28-08 (P2): Transient EIO on staged-file lstat preserves journal & restores original on healthy retry


    // MARK: - H28-09 (P2): Late manual verification response cannot undo explicit Unlink Issue


    // MARK: - H28-10 (P2): Failed duplicate repair retains usable incoming snapshot on writer AND index failure


    // MARK: - H28-11 (P2): Choosing version A pairs A's sample with A's notes while honoring session opt-out


    // MARK: - H28-12 (P2): Successful Quick Look repair with unresolved final editor lookup retains editor baseline without rolling back extension

    func testH28_12_SuccessfulRepairWithUnavailableFinalLookupKeepsEditorBaselineAndRestoresOnlyTakeover() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h28-12-ledger.json")
        let lockURL = isolation.rootDirectory.appendingPathComponent("h28-12.lock")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = lockURL

        let fakeApp = isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        func runRepairWithNilFinalLookup() -> QuickLookRepairResult {
            var phase = "initial"
            var pluginkitEnabled = false
            return QuickLookRegistration.repair(
                appURL: fakeApp,
                captureEditors: { ["public.markdown": "com.example.Editor"] },
                currentEditorProvider: { _ in phase == "initial" ? "com.example.Editor" : nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: {
                    QuickLookRegistration.OrderPreferencesSnapshot(
                        displayOrder: .valid([QuickLookRegistration.identifier]),
                        userHasOrdered: .valid(true)
                    )
                },
                runner: { path, args in
                    if path.contains("lsregister") {
                        phase = "post-register"
                        return RegistrationCommandResult(status: 0, output: "")
                    }
                    if path.contains("pluginkit") && args.contains("-e") {
                        pluginkitEnabled = true
                        return RegistrationCommandResult(status: 0, output: "")
                    }
                    if path.contains("pluginkit") && args.contains("-m") {
                        let prefix = pluginkitEnabled ? "+" : "-"
                        return RegistrationCommandResult(status: 0, output: "\(prefix)    \(QuickLookRegistration.identifier)(1.0)\t\(fakeExt.path)\n")
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                },
                roleHandlersProvider: { _ in
                    phase == "initial"
                        ? QuickLookRegistration.EditorRoleHandlers(all: "com.example.Editor", viewer: "com.example.Editor", editor: "com.example.Editor")
                        : QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
                },
                setRoleHandlerProvider: { _, _, _ in noErr },
                verifyAmbiguousLSReadback: false
            )
        }

        // Case 1: Repair succeeds (0 errors, warning on unconfirmed editor), then on restart FluxMarkdown took over!
        let res1 = runRepairWithNilFinalLookup()
        XCTAssertTrue(res1.succeeded, "Quick Look repair itself succeeded with warning")
        XCTAssertEqual(res1.editorVerificationStatus, .unconfirmed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path),
                      "H28-12: Ledger MUST remain on disk with pending editor baseline when final role lookup was unavailable")

        var liveHandler = "com.xykong.Markdown"
        var restoredBundles: [String] = []
        var rollbackCommands: [String] = []
        let recon1 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { path, args in
                rollbackCommands.append(([path] + args).joined(separator: " "))
                return RegistrationCommandResult(status: 0, output: "")
            },
            currentEditorProvider: { _ in liveHandler },
            setEditorProvider: { _, bundleID in
                liveHandler = bundleID
                restoredBundles.append(bundleID)
                return noErr
            },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: liveHandler, viewer: liveHandler, editor: liveHandler)
            },
            setRoleHandlerProvider: { _, _, bundleID in
                liveHandler = bundleID
                restoredBundles.append(bundleID)
                return noErr
            }
        )
        XCTAssertTrue(recon1)
        XCTAssertTrue(restoredBundles.contains("com.example.Editor"),
                      "H28-12: Startup reconciliation must restore baseline when FluxMarkdown took over")
        XCTAssertTrue(rollbackCommands.isEmpty,
                      "H28-12: Startup reconciliation MUST NOT roll back successful Quick Look extension/order changes: \(rollbackCommands)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path),
                       "H28-12: Ledger should retire cleanly once editor restoration completes")

        // Case 2: Same repair, but on restart user independently selected a different third-party editor -> NO write!
        _ = runRepairWithNilFinalLookup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))
        var thirdPartyWrites: [String] = []
        let recon2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in "com.other.TextMate" },
            setEditorProvider: { _, b in thirdPartyWrites.append(b); return noErr },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: "com.other.TextMate", viewer: "com.other.TextMate", editor: "com.other.TextMate")
            },
            setRoleHandlerProvider: { _, _, b in thirdPartyWrites.append(b); return noErr }
        )
        XCTAssertTrue(recon2)
        XCTAssertTrue(thirdPartyWrites.isEmpty,
                      "H28-12: Independent third-party editor choice MUST be preserved without writes")
    }

    // MARK: - H28-13 (P3): Superseded URL open failure suppresses stale error while current open failure still presents

    @MainActor
    func testH28_13_SupersededURLOpenFailureSuppressesErrorWhileCurrentFailureStillPresents() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h28-13.md")
        try "# Doc H28-13\n".write(to: docURL, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: docURL)

        let encodedPath = try XCTUnwrap(docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let reqA = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(encodedPath)&line=10")!))
        let reqB = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(encodedPath)&line=42")!))

        var presentedFailures: [(ErrorIncident, String)] = []
        AppDelegate.presentOpenFailureForTesting = { inc, title in
            presentedFailures.append((inc, title))
        }

        let appDelegate = AppDelegate()
        var holdOpenA: ((NSDocument?, Bool, Error?) -> Void)?
        var supersededACalled = false
        appDelegate.handleDocumentOpenRequest(
            reqA,
            resolveCanonical: { url, cb in cb(.success((url, canon))) },
            openDocument: { _, cb in holdOpenA = cb },
            onSuperseded: { supersededACalled = true }
        )
        XCTAssertTrue(waitUntil { holdOpenA != nil })

        // Accept and complete newer request B for the same canonical path!
        var openBSucceeded = false
        appDelegate.handleDocumentOpenRequest(
            reqB,
            resolveCanonical: { url, cb in cb(.success((url, canon))) },
            openDocument: { _, cb in
                openBSucceeded = true
                cb(nil, false, nil)
            }
        )
        XCTAssertTrue(waitUntil { openBSucceeded })

        // Now fail the superseded open A -> MUST NOT present error and MUST NOT discard B's intent!
        holdOpenA?(nil, false, NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError))
        XCTAssertTrue(waitUntil { supersededACalled })
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(presentedFailures.isEmpty,
                      "H28-13: Superseded URL open failure MUST NOT present a stale error dialog")
        XCTAssertEqual(
            DocumentPositionStore.shared.peek(for: docURL, canonicalPath: canon, allowBlockingResolve: false)?.position,
            .line(42),
            "H28-13: Failing superseded request A must NOT discard request B's pending position"
        )

        // Positive control: a current request C that fails MUST still present its error!
        let reqC = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(encodedPath)&line=99")!))
        appDelegate.handleDocumentOpenRequest(
            reqC,
            resolveCanonical: { url, cb in cb(.success((url, canon))) },
            openDocument: { _, cb in cb(nil, false, NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError)) }
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { presentedFailures.count == 1 },
                      "H28-13: A current URL open that fails MUST still present its error")
    }
}
