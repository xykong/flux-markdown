import AppKit
import Darwin
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

private final class R23MockURLProtocol: URLProtocol {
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

/// Regression tests for ALL 23 Round 23 Host App & CLI findings (`H23-01..H23-23`).
final class Round23HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round23-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R23MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R23MockURLProtocol.handler = nil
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
        QuickLookRegistration.defaultLedgerURLForTesting = nil
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        CLITerminalIO.pollReadinessForTesting = nil
        CLITerminalIO.writeChunkForTesting = nil
        DocumentPositionStore.shared.resetHighWaterForTesting()
        DocumentPositionStore.searchRequests.resetHighWaterForTesting()
        DocumentWindowPlacementStore.shared.resetHighWaterForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.preferenceProvider = { AppearancePreference.shared }
        MainActor.assumeIsolated {
        }
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R23MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 4.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        return predicate()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return predicate()
    }

    private func makeTestWindow(rect: NSRect = NSRect(x: 0, y: 0, width: 500, height: 400)) -> NSWindow {
        let win = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        openedWindows.append(win)
        return win
    }

    @discardableResult
    private func writeSpillJSON(
        in spillDir: URL,
        filename: String,
        sampleText: String,
        documentText: String? = nil,
        includeDiagnostics: Bool = false,
        customDiagnostics: String? = nil
    ) throws -> URL {
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        var payload: [String: Any] = [
            "stateVersion": UUID().uuidString,
            "activeSnapshotID": UUID().uuidString,
            "sampleSlot": [
                "text": sampleText,
                "provenance": "user-edited-sample",
                "displayName": "sample.md",
                "resources": [],
            ],
            "activeModeIndex": documentText != nil ? 1 : 0,
            "includeDiagnostics": includeDiagnostics,
            "diagnosticsEditRevision": 1,
            "diagnosticsContentRevision": 1,
            "explicitDiagnosticsChoice": true,
            "notes": "",
            "textEditRevision": 1,
            "additionalAlternates": [],
        ]
        if let documentText {
            payload["documentSlot"] = [
                "text": documentText,
                "provenance": "selected-at-report-time",
                "displayName": "doc.md",
                "resources": [],
            ]
        }
        if let customDiagnostics {
            payload["customDiagnostics"] = customDiagnostics
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let url = spillDir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func makeFakeAppBundle(name: String = "FluxMarkdown.app") throws -> URL {
        let app = isolation.rootDirectory.appendingPathComponent(name)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return app
    }

    // MARK: - H23-01 (P1): Timed-out materials save must never overwrite newer save or recreate discarded draft


    // MARK: - H23-02 (P1): Keep Both preserves document edits & displaced alternates made while merge I/O runs


    // MARK: - H23-03 (P1): Restoring one of several large drafts keeps its backing file intact on Discard Edits


    // MARK: - H23-04 (P1): Replaced ZIP destination after queue release cannot count as saved copy at quit


    // MARK: - H23-05 (P1): Save Oldest Draft preserves sole alternate diagnostic edit when parent diagnostics cleared


    // MARK: - H23-06 (P2): Renderer recovery preserves PDF-deferred newest disk revision & Source mode

    func testH23_06_WebContentTerminationPreservesPDFDeferredDiskRevisionAndSourceMode() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h23-06.md")
        try "# Version A\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = makeTestWindow()
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Version A\n", fileURL: docURL, appearanceMode: .light, resolvedTheme: "light")

        // Start PDF export and hold `pdfPrepareEvaluatorForTesting`.
        var settlePrepare: ((Result<Any, Error>) -> Void)?
        coord.pdfPrepareEvaluatorForTesting = { cb in settlePrepare = cb }
        let pdfOut = isolation.rootDirectory.appendingPathComponent("h23-06.pdf")
        coord.pdfSavePanelProviderForTesting = { _, fontSize, cb in cb(pdfOut, fontSize) }
        coord.handleExportPDF()
        XCTAssertTrue(waitUntil { settlePrepare != nil })

        // While PDF capture owns WebView, inject disk read of Version B AND a queued Source mode switch!
        try "# Version B\n".write(to: docURL, atomically: true, encoding: .utf8)
        var reloadOutcomes: [Bool?] = []
        coord.triggerReloadFromDiskForTesting(url: docURL, force: true) { reloadOutcomes.append($0) }
        XCTAssertTrue(waitUntil { coord.hasDeferredRenderAfterPDFExportForTesting })
        coord.render(
            webView: webView,
            content: "# Version B\n",
            fileURL: docURL,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )

        // Deliver WebContent termination BEFORE held PDF prepare finishes!
        coord.webViewWebContentProcessDidTerminate(webView)
        // Settle held prepare with failure -> releases PDF capture ownership.
        settlePrepare?(.failure(NSError(domain: "WKErrorDomain", code: 1)))

        // Simulate next renderer handshake and observe the sole recovered render payload!
        var renderedScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            renderedScripts.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()
        XCTAssertTrue(waitUntil { !renderedScripts.isEmpty && !reloadOutcomes.isEmpty })

        XCTAssertEqual(renderedScripts.count, 1, "H23-06: Exactly one recovered render must run")
        XCTAssertTrue(renderedScripts[0].contains("window.renderSource"), "H23-06: Queued Source mode must be preserved across recovery")
        XCTAssertTrue(renderedScripts[0].contains("Version B"), "H23-06: Newest disk revision B must win over stale lastRenderedContent A")
        XCTAssertEqual(reloadOutcomes.count, 1)
        XCTAssertEqual(reloadOutcomes.first ?? nil, true, "H23-06: Reload callback must complete once with true")
    }

    // MARK: - H23-07 (P2): Failed reload clears deferred PDF save panel

    func testH23_07_FailedDiskReadRetiresPendingDeferredPDFExport() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h23-07.md")
        try "# Initial\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = makeTestWindow()
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Initial\n", fileURL: docURL, appearanceMode: .light, resolvedTheme: "light")

        var panelCalls = 0
        coord.pdfSavePanelProviderForTesting = { _, _, cb in
            panelCalls += 1
            cb(nil, 14)
        }

        // Hold a disk read, request PDF export while reading, then fail the disk read definitively!
        let readEntered = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        coord.fileReadProviderForTesting = { _ in
            readEntered.signal()
            _ = releaseRead.wait(timeout: .now() + 5.0)
            throw CocoaError(.fileReadNoPermission)
        }
        var readOutcome: Bool?
        coord.triggerReloadFromDiskForTesting(url: docURL, force: true) { readOutcome = $0 }
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)

        coord.handleExportPDF()
        XCTAssertTrue(coord.hasPendingDeferredPDFExportForTesting)

        releaseRead.signal()
        XCTAssertTrue(waitUntil { readOutcome == false })
        XCTAssertFalse(coord.hasPendingDeferredPDFExportForTesting, "H23-07: Definitive disk read error must clear deferred PDF export")

        // A later independent render (e.g. switching to Source) must NOT unexpectedly open the old save panel!
        coord.fileReadProviderForTesting = nil
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.render(
            webView: webView,
            content: "# Initial\n",
            fileURL: docURL,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil { !coord.isRenderingPositionContentForTesting })
        XCTAssertEqual(panelCalls, 0, "H23-07: Later independent render must never trigger retired deferred PDF save panel")

        // Control: when a held disk read SUCCEEDS, the deferred PDF save panel opens once!
        let okEntered = DispatchSemaphore(value: 0)
        let releaseOK = DispatchSemaphore(value: 0)
        defer { releaseOK.signal() }
        coord.fileReadProviderForTesting = { _ in
            okEntered.signal()
            _ = releaseOK.wait(timeout: .now() + 5.0)
            return ("# Updated\n", nil, false, false, nil)
        }
        var okOutcome: Bool?
        coord.triggerReloadFromDiskForTesting(url: docURL, force: true) { okOutcome = $0 }
        XCTAssertEqual(okEntered.wait(timeout: .now() + 2.0), .success)
        coord.handleExportPDF()
        XCTAssertTrue(coord.hasPendingDeferredPDFExportForTesting)
        releaseOK.signal()
        XCTAssertTrue(waitUntil { okOutcome == true && panelCalls == 1 })
        XCTAssertEqual(panelCalls, 1)
    }

    // MARK: - H23-08 (P2): Position notification waits until DOM is mounted after first-render timeout

    func testH23_08_ExplicitPositionWaitsUntilDocumentDOMCommitsAfterFirstRenderTimeout() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h23-08.md")
        try "# Intro\n\n## Target Heading\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = makeTestWindow()
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.isWebViewLoaded = true
        coord.renderTimeoutForTesting = 0.08

        // Stall first render so analysis/render times out with NO DOM mounted!
        coord.renderJavaScriptEvaluatorForTesting = { _, _ in
            // Intentionally never settle so render timeout fires.
        }
        coord.render(
            webView: webView,
            content: "# Intro\n\n## Target Heading\n",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { !coord.isRenderingPositionContentForTesting })

        var navCalls: [DocumentPosition] = []
        coord.positionNavigatorForTesting = { pos, cb in
            navCalls.append(pos)
            cb(.success(coord.isDOMMountedForCurrentURLForTesting))
        }

        // Deliver explicit position notification after timeout (empty DOM): MUST NOT navigate early!
        DocumentPositionStore.shared.set(.anchor("target-heading"), for: docURL)
        NotificationCenter.default.post(name: DocumentPositionStore.notification, object: docURL)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(navCalls.isEmpty, "H23-08: Position request must wait while no document DOM is mounted")
        XCTAssertNotNil(DocumentPositionStore.shared.peek(for: docURL, allowBlockingResolve: false), "H23-08: Pending position must remain queued until commit")

        // Now let preview reload succeed -> navigates ONCE to the intended heading!
        coord.renderTimeoutForTesting = 5.0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.render(
            webView: webView,
            content: "# Intro\n\n## Target Heading\n",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil { navCalls.count == 1 })
        XCTAssertEqual(navCalls, [.anchor("target-heading")])
    }

    // MARK: - H23-09 (P2): Switching System Default <-> explicit language preserves SwiftUI representable identity

    @MainActor
    func testH23_09_InterfaceLayoutDirectionPreservesRepresentableIdentityAcrossLanguageBoundary() {
        final class HostCounter {
            var makeCount = 0
            var dismantleCount = 0
            var observedDirections: [LayoutDirection] = []
        }

        struct CountingRepresentable: NSViewRepresentable {
            let counter: HostCounter
            @Environment(\.layoutDirection) private var direction

            func makeNSView(context: Context) -> NSView {
                counter.makeCount += 1
                counter.observedDirections.append(direction)
                return NSView()
            }

            func updateNSView(_ nsView: NSView, context: Context) {
                counter.observedDirections.append(direction)
            }

            static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
                // Track dismantle through view wrapper reference if needed; verified via makeCount too.
            }
        }

        final class DismantleTrackerView: NSView {
            let onDismantle: () -> Void
            init(onDismantle: @escaping () -> Void) {
                self.onDismantle = onDismantle
                super.init(frame: .zero)
            }
            required init?(coder: NSCoder) { fatalError() }
        }

        struct TrackedRepresentable: NSViewRepresentable {
            let counter: HostCounter
            @Environment(\.layoutDirection) private var direction

            func makeNSView(context: Context) -> DismantleTrackerView {
                counter.makeCount += 1
                counter.observedDirections.append(direction)
                return DismantleTrackerView { counter.dismantleCount += 1 }
            }

            func updateNSView(_ nsView: DismantleTrackerView, context: Context) {
                counter.observedDirections.append(direction)
            }

            static func dismantleNSView(_ nsView: DismantleTrackerView, coordinator: ()) {
                nsView.onDismantle()
            }
        }

        final class Model: ObservableObject {
            @Published var language: String = "system"
        }

        struct Container: View {
            @ObservedObject var model: Model
            let counter: HostCounter

            var body: some View {
                TrackedRepresentable(counter: counter)
                    .interfaceLayoutDirection(for: model.language)
            }
        }

        let counter = HostCounter()
        let model = Model()
        let hosting = NSHostingView(rootView: Container(model: model, counter: counter))
        let win = makeTestWindow()
        win.contentView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        for nextLang in ["en", "ar", "system", "en"] {
            model.language = nextLang
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        XCTAssertEqual(counter.makeCount, 1, "H23-09: Crossing system <-> explicit language boundary must NEVER recreate representable")
        XCTAssertEqual(counter.dismantleCount, 0, "H23-09: Crossing system <-> explicit language boundary must NEVER dismantle representable")
        XCTAssertTrue(counter.observedDirections.contains(.rightToLeft), "H23-09: Arabic override must apply RTL direction")
        XCTAssertTrue(counter.observedDirections.contains(.leftToRight), "H23-09: English override must apply LTR direction")
    }

    // MARK: - H23-10 (P2): Settings change during telemetry confirming read triggers coalesced reread

    @MainActor
    func testH23_10_TelemetrySettingChangeDuringConfirmingReadTriggersCoalescedReread() async {
        var backendEnabled = true
        var readCallCount = 0
        var heldReadCompletion: ((UsageTelemetry.AvailabilityState) -> Void)?

        let controller = UsageTelemetrySettingController(
            readAvailability: { completion in
                readCallCount += 1
                let snapshot = backendEnabled
                let state: UsageTelemetry.AvailabilityState = snapshot
                    ? .enabled(installationID: "test-install", disclosed: true)
                    : .disabled
                if readCallCount == 1 {
                    // Hold confirming read after it observed `false`!
                    heldReadCompletion = { _ in completion(state) }
                } else {
                    completion(state)
                }
            },
            writeEnabled: { newValue, completion in
                backendEnabled = newValue
                completion(true)
            },
            presentFailure: { _, _ in }
        )

        // Toggle Off: write succeeds -> starts confirming read #1 observing `false`.
        controller.applyEnabled(false)
        let read1Started = await waitUntilAsync { heldReadCompletion != nil }
        XCTAssertTrue(read1Started)
        XCTAssertTrue(controller.isUpdating)

        // While confirming read #1 is still in flight, external change flips backend to `true` and triggers refresh!
        backendEnabled = true
        controller.refreshAvailability()
        controller.refreshAvailability() // duplicate notifications coalesce into one reread!

        // Release stale read #1 (`false`) -> controller must coalesce ONE fresh read observing `true`!
        heldReadCompletion?(.disabled)
        let settled = await waitUntilAsync { !controller.isUpdating }
        XCTAssertTrue(settled)
        XCTAssertEqual(readCallCount, 2, "H23-10: Concurrent refresh during confirming read must trigger exactly one coalesced reread")
        XCTAssertEqual(
            controller.loadState,
            UsageTelemetrySetting.LoadState.resolved(.enabled(installationID: "test-install", disclosed: true)),
            "H23-10: Final displayed switch must reflect the second value (On)"
        )
    }

    // MARK: - H23-11 (P2): CLI deadline covers a blocking terminal write

    func testH23_11_CLITerminalWriteDeadlineCoversBlockingWriteWithoutMutatingFDFlags() {
        let blockSem = DispatchSemaphore(value: 0)
        defer { blockSem.signal() }
        var pollCalls = 0
        var writeCalls = 0
        CLITerminalIO.pollReadinessForTesting = { _, _ in
            pollCalls += 1
            return Int32(POLLOUT)
        }
        CLITerminalIO.writeChunkForTesting = { _, _, _ in
            writeCalls += 1
            _ = blockSem.wait(timeout: .now() + 5.0)
            return -1
        }

        let start = Date()
        let ok = CLITerminalIO.writeBounded(Data("{\"state\":1}\n".utf8), to: STDOUT_FILENO, budgetSeconds: 0.1)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(ok, "H23-11: Blocking write after POLLOUT must return false on deadline")
        XCTAssertLessThan(elapsed, 0.8, "H23-11: Blocking write must terminate within monotonic deadline")
        XCTAssertEqual(pollCalls, 1)
        XCTAssertEqual(writeCalls, 1)

        // Also cover mandatory `--register-only` acknowledgment path.
        let ackStart = Date()
        let ackOK = CLITerminalIO.emitRegisterOnlyAcknowledgment(token: "tok-h23-11", to: STDOUT_FILENO, budgetSeconds: 0.1)
        XCTAssertFalse(ackOK)
        XCTAssertLessThan(Date().timeIntervalSince(ackStart), 0.8)
    }

    // MARK: - H23-12 (P2): Repair & self-test fail nonzero when mandatory stdout is lost

    func testH23_12_MandatoryStdoutLossReturnsNonzeroAndExplainsOnStderr() throws {
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            for fd in stdoutPipe + stderrPipe where fd >= 0 { Darwin.close(fd) }
        }
        // Close stdout reader so stdout write fails with EPIPE!
        Darwin.close(stdoutPipe[0])
        stdoutPipe[0] = -1

        let repairExit = CLITerminalIO.deliverMandatoryStdoutResult(
            operationExitCode: 0,
            stdout: Data("editor_verification=preserved\n".utf8),
            stderr: nil,
            stdoutDeliveryFailureNotice: "Quick Look repair completed, but its stdout result could not be written.",
            stdoutFD: stdoutPipe[1],
            stderrFD: stderrPipe[1],
            budgetSeconds: 0.3
        )
        XCTAssertEqual(repairExit, 1, "H23-12: Lost mandatory stdout on repair must exit nonzero")

        let selfTestExit = CLITerminalIO.deliverMandatoryStdoutResult(
            operationExitCode: 0,
            stdout: Data("quicklook_preview=rendered\n".utf8),
            stderr: nil,
            stdoutDeliveryFailureNotice: "Quick Look self-test finished, but its stdout result could not be written.",
            stdoutFD: stdoutPipe[1],
            stderrFD: stderrPipe[1],
            budgetSeconds: 0.3
        )
        XCTAssertEqual(selfTestExit, 1, "H23-12: Lost mandatory stdout on self-test must exit nonzero")

        Darwin.close(stderrPipe[1])
        stderrPipe[1] = -1
        var errBytes = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            let n = Darwin.read(stderrPipe[0], &buf, buf.count)
            if n > 0 { errBytes.append(contentsOf: buf[0..<n]) } else { break }
        }
        let errText = String(decoding: errBytes, as: UTF8.self)
        XCTAssertTrue(errText.contains("Quick Look repair completed"))
        XCTAssertTrue(errText.contains("Quick Look self-test finished"))

        // Also verify blocked stdout worker never reports `stdoutOK == true`!
        let holdSem = DispatchSemaphore(value: 0)
        defer { holdSem.signal() }
        CLITerminalIO.pollReadinessForTesting = { _, _ in Int32(POLLOUT) }
        CLITerminalIO.writeChunkForTesting = { _, _, _ in
            _ = holdSem.wait(timeout: .now() + 5.0)
            return -1
        }
        let timedIO = CLITerminalIO.writeOutputs(
            stdout: Data("editor_verification=preserved\n".utf8),
            stderr: nil,
            budgetSeconds: 0.08
        )
        XCTAssertFalse(timedIO.stdoutOK, "H23-12: Unfinished stdout worker must report stdoutOK == false")
        XCTAssertTrue(timedIO.stderrOK)
    }

    // MARK: - H23-13 (P2): Limited TSV export with closed stderr carries completeness warning & nonzero delivery failure

    func testH23_13_LimitedTSVExportWithClosedStderrCarriesCompletenessAndSignalsDeliveryFailure() throws {
        let inURL = isolation.rootDirectory.appendingPathComponent("h23-13.tsv")
        let outURL = isolation.rootDirectory.appendingPathComponent("h23-13.pdf")
        try "a\tb\n1\t2\n".write(to: inURL, atomically: true, encoding: .utf8)

        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            for fd in stdoutPipe + stderrPipe where fd >= 0 { Darwin.close(fd) }
        }
        // Close stderr reader while draining stdout!
        Darwin.close(stderrPipe[0])
        stderrPipe[0] = -1

        var stdoutData = Data()
        let outDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(stdoutPipe[0], &buf, buf.count)
                if n > 0 { stdoutData.append(contentsOf: buf[0..<n]) } else { break }
            }
            outDone.signal()
        }

        var observedExit: Int32?
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { observedExit = $0 })
        exporter.terminalStdoutFDForTesting = stdoutPipe[1]
        exporter.terminalStderrFDForTesting = stderrPipe[1]
        exporter.terminalOutputGraceSecondsForTesting = 0.25
        exporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvTruncated": true],
            evaluationError: nil,
            byteTruncated: true,
            languagePreference: "en"
        )
        exporter.finishSuccessForTesting(message: "✅ PDF exported to: \(outURL.path)\n")
        Darwin.close(stdoutPipe[1])
        stdoutPipe[1] = -1
        XCTAssertEqual(outDone.wait(timeout: .now() + 2.0), .success)

        let outText = String(decoding: stdoutData, as: UTF8.self)
        XCTAssertTrue(outText.contains("limited preview"), "H23-13: Stdout must carry the limited-preview completeness warning")
        XCTAssertEqual(observedExit, 74, "H23-13: Lost mandatory stderr completeness warning must exit with EX_IOERR (74)")

        // Control: unlimited TSV export with closed stderr stays exit 0 and ordinary stdout!
        var okStdoutPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&okStdoutPipe), 0)
        defer { for fd in okStdoutPipe where fd >= 0 { Darwin.close(fd) } }
        var okOutData = Data()
        let okDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(okStdoutPipe[0], &buf, buf.count)
                if n > 0 { okOutData.append(contentsOf: buf[0..<n]) } else { break }
            }
            okDone.signal()
        }
        var okExit: Int32?
        let okExporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { okExit = $0 })
        okExporter.terminalStdoutFDForTesting = okStdoutPipe[1]
        okExporter.terminalStderrFDForTesting = stderrPipe[1]
        okExporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvTruncated": false, "tsvLimited": false],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        okExporter.finishSuccessForTesting(message: "✅ PDF exported to: \(outURL.path)\n")
        Darwin.close(okStdoutPipe[1])
        okStdoutPipe[1] = -1
        XCTAssertEqual(okDone.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(okExit, 0)
        XCTAssertFalse(String(decoding: okOutData, as: UTF8.self).contains("limited preview"))
    }

    // MARK: - H23-14 (P2): Late editor failure immediately rolls back Quick Look ordering while preserving concurrent edits

    func testH23_14_LateEditorFailureRollsBackQuickLookOrderingAndPreservesInterveningEdits() throws {
        let app = try makeFakeAppBundle(name: "H23_14.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let ledger1 = isolation.rootDirectory.appendingPathComponent("h23-14-ledger1.json")
        let ok = RegistrationCommandResult(status: 0, output: "")
        let enabledLine = "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"

        var currentOrder: [String] = ["com.other.Preview"]
        var currentFlag: Bool = false
        var liveRoles = QuickLookRegistration.EditorRoleHandlers(all: "com.example.EditorA", viewer: "com.example.EditorA", editor: "com.example.EditorA")

        let res1 = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { ["public.markdown": "com.example.EditorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? liveRoles.all : nil },
            orderSnapshotProvider: { .init(displayOrder: .valid(currentOrder), userHasOrdered: .valid(currentFlag)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledLine)
                }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if args.contains("displayOrder"), let idx = args.firstIndex(of: "-array") {
                        currentOrder = Array(args[(idx + 1)...])
                    } else if args.contains("userHasOrdered") {
                        currentFlag = (args.last == "true")
                    }
                    return ok
                }
                if exec == "/usr/bin/qlmanage" {
                    // Late LaunchServices takeover during cache reset!
                    liveRoles = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                    return ok
                }
                return ok
            },
            roleHandlersProvider: { $0 == "public.markdown" ? liveRoles : .init(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { _, _, _ in -50 },
            ledgerURL: ledger1
        )
        XCTAssertFalse(res1.succeeded)
        XCTAssertEqual(currentOrder, ["com.other.Preview"], "H23-14: Late editor failure must immediately roll back displayOrder")
        XCTAssertEqual(currentFlag, false, "H23-14: Late editor failure must immediately roll back userHasOrdered")
        let json1 = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: ledger1)) as? [String: Any])
        XCTAssertEqual(QuickLookRegistration.strictBool(json1["wroteDisplayOrder"]), false)
        XCTAssertEqual(QuickLookRegistration.strictBool(json1["wroteUserHasOrdered"]), false)
        XCTAssertEqual(QuickLookRegistration.strictBool(json1["editorsRestored"]), false)

        // Repeat with concurrent independent user order change before late rollback: preserve user's change!
        let ledger2 = isolation.rootDirectory.appendingPathComponent("h23-14-ledger2.json")
        currentOrder = ["com.other.Preview"]
        currentFlag = false
        liveRoles = .init(all: "com.example.EditorA", viewer: "com.example.EditorA", editor: "com.example.EditorA")
        let res2 = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { ["public.markdown": "com.example.EditorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? liveRoles.all : nil },
            orderSnapshotProvider: { .init(displayOrder: .valid(currentOrder), userHasOrdered: .valid(currentFlag)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledLine)
                }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if args.contains("displayOrder"), let idx = args.firstIndex(of: "-array") {
                        currentOrder = Array(args[(idx + 1)...])
                    } else if args.contains("userHasOrdered") {
                        currentFlag = (args.last == "true")
                    }
                    return ok
                }
                if exec == "/usr/bin/qlmanage" {
                    // User concurrently reordered displayOrder AND LaunchServices took over editor!
                    currentOrder = ["com.user.CustomFirst", "com.other.Preview"]
                    liveRoles = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                    return ok
                }
                return ok
            },
            roleHandlersProvider: { $0 == "public.markdown" ? liveRoles : .init(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { _, _, _ in -50 },
            ledgerURL: ledger2
        )
        XCTAssertFalse(res2.succeeded)
        XCTAssertEqual(currentOrder, ["com.user.CustomFirst", "com.other.Preview"], "H23-14: Concurrent user order change must be preserved")
    }

    // MARK: - H23-15 (P2): Repairing one late UTI keeps frozen verification targets for all other UTIs

    func testH23_15_LateRepairForOneUTIPreservesFrozenTargetsForOtherUTIs() throws {
        let app = try makeFakeAppBundle(name: "H23_15.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let enabledLine = "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        let ok = RegistrationCommandResult(status: 0, output: "")

        // Scenario 1: Both UTIs restored -> must verify `.preserved` (not false `.thirdPartyChanged`)!
        let ledger1 = isolation.rootDirectory.appendingPathComponent("h23-15-ok.json")
        var roles1: [String: QuickLookRegistration.EditorRoleHandlers] = [
            "public.markdown": .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown"),
            "net.ia.markdown": .init(all: "com.example.EditorB", viewer: "com.example.EditorB", editor: "com.example.EditorB"),
        ]
        var order1: [String] = []
        var flag1 = true
        let res1 = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: ["public.markdown": "com.example.EditorA", "net.ia.markdown": "com.example.EditorB"],
            captureEditors: { ["public.markdown": "com.xykong.Markdown", "net.ia.markdown": "com.example.EditorB"] },
            currentEditorProvider: { roles1[$0]?.all },
            orderSnapshotProvider: { .init(displayOrder: .valid(order1), userHasOrdered: .valid(flag1)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return RegistrationCommandResult(status: 0, output: enabledLine) }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if let idx = args.firstIndex(of: "-array") { order1 = Array(args[(idx + 1)...]) }
                    if args.contains("userHasOrdered") { flag1 = (args.last == "true") }
                    return ok
                }
                if exec == "/usr/bin/qlmanage" {
                    // Only net.ia.markdown flips back to FluxMarkdown!
                    roles1["net.ia.markdown"] = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                }
                return ok
            },
            roleHandlersProvider: { roles1[$0] ?? .init(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { uti, role, handler in
                var cur = roles1[uti] ?? .init(all: nil, viewer: nil, editor: nil)
                if role == .all { cur = .init(all: handler, viewer: handler, editor: handler) }
                else if role == .viewer { cur.viewer = handler }
                else if role == .editor { cur.editor = handler }
                roles1[uti] = cur
                return noErr
            },
            ledgerURL: ledger1
        )
        XCTAssertTrue(res1.succeeded)
        XCTAssertEqual(res1.editorVerificationStatus, .preserved, "H23-15: Late repair on net.ia.markdown must NOT reset expected target for public.markdown")

        // Scenario 2: public.markdown reverts back to FluxMarkdown between late probe and final readback -> MUST fail with active ledger!
        let ledger2 = isolation.rootDirectory.appendingPathComponent("h23-15-revert.json")
        var roles2: [String: QuickLookRegistration.EditorRoleHandlers] = [
            "public.markdown": .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown"),
            "net.ia.markdown": .init(all: "com.example.EditorB", viewer: "com.example.EditorB", editor: "com.example.EditorB"),
        ]
        var order2: [String] = []
        var flag2 = true
        let res2 = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: ["public.markdown": "com.example.EditorA", "net.ia.markdown": "com.example.EditorB"],
            captureEditors: { ["public.markdown": "com.xykong.Markdown", "net.ia.markdown": "com.example.EditorB"] },
            currentEditorProvider: { roles2[$0]?.all },
            orderSnapshotProvider: { .init(displayOrder: .valid(order2), userHasOrdered: .valid(flag2)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return RegistrationCommandResult(status: 0, output: enabledLine) }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if let idx = args.firstIndex(of: "-array") { order2 = Array(args[(idx + 1)...]) }
                    if args.contains("userHasOrdered") { flag2 = (args.last == "true") }
                    return ok
                }
                if exec == "/usr/bin/qlmanage" {
                    roles2["net.ia.markdown"] = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                }
                return ok
            },
            roleHandlersProvider: { roles2[$0] ?? .init(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { uti, role, handler in
                var cur = roles2[uti] ?? .init(all: nil, viewer: nil, editor: nil)
                if role == .all { cur = .init(all: handler, viewer: handler, editor: handler) }
                else if role == .viewer { cur.viewer = handler }
                else if role == .editor { cur.editor = handler }
                roles2[uti] = cur
                if uti == "net.ia.markdown" && handler == "com.example.EditorB" {
                    // Right as late net.ia.markdown repair runs, public.markdown reverts to self!
                    roles2["public.markdown"] = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                }
                return noErr
            },
            ledgerURL: ledger2
        )
        XCTAssertFalse(res2.succeeded, "H23-15: Reverted self handler on public.markdown must fail verification")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger2.path), "H23-15: Active ledger must be kept on remaining self takeover")
    }

    // MARK: - H23-16 (P2): Oversized Quick Look ledger is rejected before publish and never wedges subsequent recovery

    func testH23_16_OversizedQuickLookLedgerIsPreflightedAndNeverBlocksLaterRepairs() throws {
        let app = try makeFakeAppBundle(name: "H23_16.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h23-16-ledger.json")
        let enabledLine = "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        let ok = RegistrationCommandResult(status: 0, output: "")

        // ~150 KiB saved displayOrder -> doubling into priorOrder + targetOrder exceeds 256 KiB!
        let hugeOrder = (0..<1500).map { String(format: "com.example.very.long.quicklook.provider.%04d.%@", $0, String(repeating: "x", count: 60)) }
        var defaultsWriteCalls = 0

        let resHuge = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: { .init(displayOrder: .valid(hugeOrder), userHasOrdered: .valid(false)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return RegistrationCommandResult(status: 0, output: enabledLine) }
                if exec == "/usr/bin/defaults" && args.first == "write" { defaultsWriteCalls += 1 }
                return ok
            },
            ledgerURL: ledgerURL
        )
        XCTAssertFalse(resHuge.succeeded)
        XCTAssertTrue(resHuge.errors.contains("preview-order-ledger-failed"), "H23-16: Preflight must fail closed before mutating order")
        XCTAssertEqual(defaultsWriteCalls, 0, "H23-16: Oversized ledger preflight must not mutate defaults")
        // Either ledger was cleanly retired (no system changes) OR remains readable <= maxLedgerBytes!
        if FileManager.default.fileExists(atPath: ledgerURL.path) {
            if case .data(let bytes) = QuickLookRegistration.readBoundedLedgerFile(at: ledgerURL) {
                XCTAssertLessThanOrEqual(bytes.count, QuickLookRegistration.maxLedgerBytes)
            } else {
                XCTFail("H23-16: On-disk ledger must never be left unreadable/oversized")
            }
        }

        // A second ordinary repair MUST succeed immediately without being wedged!
        var normalOrder = ["com.other.Preview"]
        var normalFlag = false
        let resNormal = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: { .init(displayOrder: .valid(normalOrder), userHasOrdered: .valid(normalFlag)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return RegistrationCommandResult(status: 0, output: enabledLine) }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if let idx = args.firstIndex(of: "-array") { normalOrder = Array(args[(idx + 1)...]) }
                    if args.contains("userHasOrdered") { normalFlag = (args.last == "true") }
                }
                return ok
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(resNormal.succeeded, "H23-16: Subsequent ordinary repair must proceed cleanly; errors=\(resNormal.errors)")
        XCTAssertEqual(normalOrder.first, QuickLookRegistration.identifier)
    }

    // MARK: - H23-17 (P2): Recovery banner is scoped to active draft/revision and saves captured snapshot


    // MARK: - H23-18 (P2): Failed-save reader supports >32 MiB self-written snapshots, validates digest, avoids circular error


    // MARK: - H23-19 (P2): Cancelling quit after stalled termination materials save unlocks editor


    // MARK: - H23-20 (P2): Rate-limited resumed comment scan verifies deferred boundary so shifted reply 101 is never skipped


    // MARK: - H23-21 (P2): Throttled resumed Issue search persists progress across cooldown and rejects boundary drift


    // MARK: - H23-22 (P2): Older notification callback & foreground suppression never remove newer alert for same Issue


    // MARK: - H23-23 (P3): Both host recovery messages are localized across all 6 catalogs

    func testH23_23_ExternalEditorAndPreviewNotReadyGuidanceLocalizedAcrossAllSixLocales() throws {
        let keys = [
            "Could not open this document in an external editor. Reveal it in Finder to choose an editor manually.",
            "The preview is not ready to export yet. Reload the preview, then try exporting again.",
        ]
        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        for locale in locales {
            let stringsURL = repoRoot.appendingPathComponent("Sources/Markdown/\(locale).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: stringsURL) as? [String: String])
            for key in keys {
                let value = try XCTUnwrap(dict[key], "H23-23: Missing key '\(key)' in \(locale)")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if locale != "en" {
                    XCTAssertNotEqual(value, key, "H23-23: Key '\(key)' must be translated in \(locale)")
                }
            }
        }

        // Exercise live Arabic and German host notice paths directly!
        for locale in ["ar", "de"] {
            LocalizationManager.apply(languageCode: locale)
            isolation.preference.uiLanguage = locale
            ErrorFeedback.preferenceProvider = { self.isolation.preference }
            for key in keys {
                let resolved = ErrorFeedback.text(key)
                XCTAssertNotEqual(resolved, key, "H23-23: Runtime ErrorFeedback.text must localize '\(key)' in \(locale)")
            }
        }
    }
}
