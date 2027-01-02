import AppKit
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

/// Deterministic mock URLProtocol for Round 10 Host App follow-up tests.
private final class R10GitHubURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    static var requestedURLs: [URL] = []

    static func reset() {
        lock.lock()
        handler = nil
        requestedURLs = []
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        Self.requestedURLs.append(url)
        let activeHandler = Self.handler
        Self.lock.unlock()

        let (status, headers, data) = activeHandler?(request) ?? (200, [:], Data("[]".utf8))
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Controlled streaming URLProtocol delivering unknown-length chunks so tests can observe
/// incremental cap cancellation BEFORE the final chunk is ever delivered (B11-28).
private final class R10StreamingURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var chunksToSend: [Data] = []
    static var deliveredChunkCount = 0
    static var cancelledDuringStream = false

    static func reset() {
        lock.lock()
        chunksToSend = []
        deliveredChunkCount = 0
        cancelledDuringStream = false
        lock.unlock()
    }

    private let stopLock = NSLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        let chunks = Self.chunksToSend
        Self.lock.unlock()

        // Omit Content-Length completely (expectedContentLength == -1) to exercise incremental streaming cap!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        DispatchQueue.global(qos: .userInitiated).async {
            for chunk in chunks {
                self.stopLock.lock()
                let isStopped = self.stopped
                self.stopLock.unlock()
                if isStopped { return }

                Self.lock.lock()
                Self.deliveredChunkCount += 1
                Self.lock.unlock()
                self.client?.urlProtocol(self, didLoad: chunk)
                // Yield briefly so BoundedGitHubStreamDelegate's didReceive/cancel callback runs before the next chunk.
                Thread.sleep(forTimeInterval: 0.03)
            }
            self.stopLock.lock()
            let isStopped = self.stopped
            self.stopLock.unlock()
            if !isStopped {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        stopLock.lock()
        stopped = true
        stopLock.unlock()
        Self.lock.lock()
        Self.cancelledDuringStream = true
        Self.lock.unlock()
    }
}

final class Round10HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var tempDirs: [URL] = []
    private var userDefaultsSuites: [(String, UserDefaults)] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Install shared isolation guard BEFORE any controller/incident construction (B11-02).
        isolation = try TestEnvironmentIsolationGuard(label: "r10-host")
    }

    override func tearDown() {
        R10GitHubURLProtocol.reset()
        R10StreamingURLProtocol.reset()
        FeedbackAttachmentJob.directoryOverride = nil
        ErrorFeedback.alertPresenterForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        for (suite, defaults) in userDefaultsSuites {
            defaults.removePersistentDomain(forName: suite)
        }
        userDefaultsSuites.removeAll()
        for dir in tempDirs {
            if let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
                for case let item as URL in enumerator {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
                }
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeTempDir(label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r10-host-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults(label: String) -> UserDefaults {
        let suite = "com.xykong.flux.r10.host.\(label).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        userDefaultsSuites.append((suite, defaults))
        return defaults
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3.0, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R10GitHubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func pumpMain(timeout: TimeInterval = 3.0, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    // MARK: - H10-02: Open materials window merges live parent redactions/opt-out before handoff & ZIP


    // MARK: - H10-03, H10-19, H10-21: Unified termination deadline covers telemetry opt-out & defers relaunch

    @MainActor
    func testH10_03_H10_19_H10_21_UnifiedTerminationCoversTelemetryAndDefersRelaunch() {
        var launchCount = 0
        var terminateCount = 0
        let relaunch = AppRelaunchCoordinator(
            flushPreferences: { $0(true) },
            launchReplacement: { _, done in
                launchCount += 1
                done(true, nil)
            },
            terminateApp: { terminateCount += 1 },
            presentFailure: { _, _, _ in XCTFail("Unexpected failure") },
            deferLaunchUntilTerminationConfirmed: true
        )

        relaunch.requestRelaunch()
        XCTAssertTrue(pumpMain(timeout: 1.0) { terminateCount == 1 })
        XCTAssertTrue(relaunch.isRelaunching, "Relaunch state must stay active through quit decision")
        XCTAssertTrue(relaunch.hasPendingConfirmedRelaunch)
        XCTAssertEqual(launchCount, 0, "Replacement process must NOT launch before cancellable quit decision settles")

        // User cancels quit -> relaunch resets without ever spawning a duplicate instance.
        relaunch.cancelPendingRelaunch()
        XCTAssertFalse(relaunch.isRelaunching)
        XCTAssertFalse(relaunch.hasPendingConfirmedRelaunch)
        XCTAssertEqual(launchCount, 0)

        // Second request -> termination confirmed -> replacement spawns exactly once.
        relaunch.requestRelaunch()
        XCTAssertTrue(pumpMain(timeout: 1.0) { terminateCount == 2 })
        var confirmedResult: Bool?
        relaunch.launchPendingReplacementAfterConfirmedTermination { confirmedResult = $0 }
        XCTAssertTrue(pumpMain(timeout: 1.0) { confirmedResult != nil })
        XCTAssertEqual(confirmedResult, true)
        XCTAssertEqual(launchCount, 1)
    }

    // MARK: - H10-05: Physical canonical path resolves symlinked parent directories consistently

    func testH10_05_CanonicalPhysicalPathResolvesSymlinkedParentDirectories() throws {
        let dir = try makeTempDir(label: "h10-05")
        let realDir = dir.appendingPathComponent("real-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        let realFile = realDir.appendingPathComponent("notes.md")
        try "# Notes\n".write(to: realFile, atomically: true, encoding: .utf8)

        let linkDir = dir.appendingPathComponent("shortcut-dir")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        let viaSymlinkParent = linkDir.appendingPathComponent("notes.md")

        let exp = expectation(description: "resolve with canonical path")
        var resolvedPair: (url: URL, canonicalPath: String)?
        DocumentOpenSupport.resolveForOpeningWithCanonicalPathAsync(viaSymlinkParent) { result in
            if case .success(let pair) = result {
                resolvedPair = pair
            }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 3.0)

        let pair = try XCTUnwrap(resolvedPair)
        let expectedPhysical = DocumentOpenSupport.canonicalPhysicalPath(for: realFile)
        XCTAssertEqual(pair.canonicalPath, expectedPhysical, "Symlinked parent directory must index under physical canonical path")
        XCTAssertEqual(pair.canonicalPath, ReadingJourneyStore.path(realFile))
    }

    // MARK: - H10-06: Teardown before first render discards pending line/anchor position UUID

    func testH10_06_TeardownDiscardsTrackedPendingPositionRequest() throws {
        let dir = try makeTempDir(label: "h10-06")
        let file = dir.appendingPathComponent("doc.md")
        try "# Doc\n".write(to: file, atomically: true, encoding: .utf8)

        let canonical = DocumentOpenSupport.canonicalPhysicalPath(for: file)
        let id = DocumentPositionStore.shared.set(.line(42), for: file, canonicalPath: canonical)
        defer { DocumentPositionStore.shared.discard(for: file, id: id, canonicalPath: canonical) }

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let coordinator = MarkdownWebView.Coordinator()
        coordinator.currentWebView = webView
        coordinator.render(
            webView: webView,
            content: "# Doc\n",
            fileURL: file,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false
        )
        // Simulate receiving position notification before first render completes, then tearing down early.
        NotificationCenter.default.post(
            name: DocumentPositionStore.notification,
            object: file,
            userInfo: ["canonicalPath": canonical]
        )
        coordinator.teardown(webView: webView)

        XCTAssertNil(
            DocumentPositionStore.shared.consume(for: file, canonicalPath: canonical),
            "Closing before first render must discard the tracked position UUID so reopen never jumps to stale line"
        )
    }

    // MARK: - H10-10: Toolbar Help failure attaches contextual notice offering FluxMarkdown Help

    func testH10_10_ToggleHelpFailureAttachesContextualRecoveryNotice() {
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let coordinator = MarkdownWebView.Coordinator()
        coordinator.currentWebView = webView
        coordinator.helpJavaScriptEvaluatorForTesting = { _, cb in
            cb(false, nil)
        }

        coordinator.triggerToggleHelpForTesting()
        let found = pumpMain(timeout: 2.0) {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .renderer }
        }
        XCTAssertTrue(found, "Failed window.toggleHelp() must surface a contextual recovery notice")
        let notice = webView.subviews.compactMap { $0 as? IncidentNotice }.first { $0.failureKind == .renderer }
        XCTAssertEqual(notice?.primaryRecoveryTitleForTesting, ErrorFeedback.text("FluxMarkdown Help"))
    }

    // MARK: - H10-14: Confirmed PDF export interrupted by teardown during prepareExport still reports failure

    func testH10_14_PDFExportTeardownDuringPrepareDeliversSingleFailureWithReopen() throws {
        let dir = try makeTempDir(label: "h10-14")
        let file = dir.appendingPathComponent("report.md")
        try "# Report\n".write(to: file, atomically: true, encoding: .utf8)
        let pdfOut = dir.appendingPathComponent("report.pdf")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        window.contentView = webView

        let coordinator = MarkdownWebView.Coordinator()
        coordinator.currentWebView = webView
        coordinator.seedCommittedRenderForThemeTesting(webView: webView, content: "# Report\n", fileURL: file, appearanceMode: .light, resolvedTheme: "light")

        var pendingPrepareCB: ((Result<Any, Error>) -> Void)?
        coordinator.pdfPrepareEvaluatorForTesting = { cb in pendingPrepareCB = cb }
        var reopenedURL: URL?
        coordinator.pdfReopenDocumentForTesting = { reopenedURL = $0 }

        var presentedCount = 0
        var presentedStage: String?
        var presentedRecovery: (() -> Void)?
        ErrorFeedback.alertPresenterForTesting = { incident, _, _, recovery in
            presentedCount += 1
            presentedStage = incident.stage
            presentedRecovery = recovery
        }

        coordinator.exportPDF(webView: webView, to: pdfOut)
        XCTAssertNotNil(pendingPrepareCB)

        // Close/teardown while prepareExport is still pending, then fire late callback too.
        coordinator.teardown(webView: webView)
        pendingPrepareCB?(.success(["status": "ready"]))

        XCTAssertEqual(presentedCount, 1, "Teardown during prepareExport must deliver exactly ONE failure notification")
        XCTAssertEqual(presentedStage, "prepare-export")
        presentedRecovery?()
        XCTAssertEqual(reopenedURL, file)
    }

    // MARK: - H10-15: Completed theme-only change during deferred HTML save panel rejects stale Light HTML

    func testH10_15_CompletedThemeChangeInvalidatesDeferredHTMLSavePanel() throws {
        let dir = try makeTempDir(label: "h10-15")
        let file = dir.appendingPathComponent("theme.md")
        try "# Theme\n".write(to: file, atomically: true, encoding: .utf8)
        let outURL = dir.appendingPathComponent("theme.html")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        window.contentView = webView

        let coordinator = MarkdownWebView.Coordinator()
        coordinator.currentWebView = webView
        coordinator.seedCommittedRenderForThemeTesting(webView: webView, content: "# Theme\n", fileURL: file, appearanceMode: .light, resolvedTheme: "light")

        var themeEvalCount = 0
        coordinator.themeJavaScriptEvaluatorForTesting = { _, cb in
            themeEvalCount += 1
            cb(nil, nil)
        }
        coordinator.htmlExportProviderForTesting = { cb in
            cb(.success("<html>light-locked</html>"))
        }
        var savePanelCallback: ((URL?) -> Void)?
        coordinator.htmlSavePanelProviderForTesting = { _, cb in
            savePanelCallback = cb
        }
        var wroteHTML: String?
        coordinator.htmlFileWriterForTesting = { html, _, cb in
            wroteHTML = html
            cb(.success(()))
        }

        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.alphaValue = 0
        window.orderBack(nil)
        coordinator.triggerExportHTMLForTesting()
        XCTAssertTrue(pumpMain(timeout: 2.0) { savePanelCallback != nil })

        // Complete a Dark theme-only update BEFORE the user accepts the save panel.
        window.appearance = NSAppearance(named: .darkAqua)
        coordinator.render(
            webView: webView,
            content: "# Theme\n",
            fileURL: file,
            viewMode: .preview,
            appearanceMode: .dark,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false
        )
        XCTAssertTrue(pumpMain(timeout: 2.0) { themeEvalCount == 1 && !coordinator.hasPendingThemeUpdateForTesting })

        // Now accept the save panel: stale Light HTML must be rejected even though `hasPendingThemeUpdate` is false!
        savePanelCallback?(outURL)
        _ = pumpMain(timeout: 0.25) { false }
        XCTAssertNil(wroteHTML, "Completed theme-only change must invalidate stale Light HTML snapshot")
        XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .exportHTML })
    }

    // MARK: - H10-16: Overlapping HTML saves to same destination serialize in confirmation order

    func testH10_16_OverlappingHTMLSavesToSameDestinationPreserveNewerSnapshot() throws {
        let dir = try makeTempDir(label: "h10-16")
        let dest = dir.appendingPathComponent("output.html")

        let coordinator = MarkdownWebView.Coordinator()
        let enteredFirst = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var writeOrder: [String] = []

        coordinator.htmlFileWriterForTesting = { html, url, done in
            if html == "snapshot-A" {
                enteredFirst.signal()
                _ = releaseFirst.wait(timeout: .now() + 3.0)
            }
            try? html.write(to: url, atomically: true, encoding: .utf8)
            lock.lock()
            writeOrder.append(html)
            lock.unlock()
            done(.success(()))
        }

        coordinator.writeFrozenHTMLSnapshot(
            htmlString: "snapshot-A",
            to: dest,
            defaultFilename: "output.html",
            frozenScope: UUID(),
            frozenFileURL: nil,
            frozenSettings: [:],
            attemptSequence: 1,
            originWebView: nil
        )
        XCTAssertEqual(enteredFirst.wait(timeout: .now() + 2.0), .success)

        // Confirm snapshot-B to the SAME destination while snapshot-A is still writing.
        coordinator.writeFrozenHTMLSnapshot(
            htmlString: "snapshot-B",
            to: dest,
            defaultFilename: "output.html",
            frozenScope: UUID(),
            frozenFileURL: nil,
            frozenSettings: [:],
            attemptSequence: 2,
            originWebView: nil
        )
        releaseFirst.signal()

        XCTAssertTrue(pumpMain(timeout: 3.0) {
            lock.lock()
            defer { lock.unlock() }
            return writeOrder.count == 2
        })
        XCTAssertEqual(writeOrder, ["snapshot-A", "snapshot-B"])
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "snapshot-B", "Newer confirmed snapshot-B must always finish last on disk")
    }

    // MARK: - H10-18 & H10-22 & H10-23: Cold-start presenters, clear-history recovery & quit-time report wiring

    func testH10_18_H10_22_H10_23_MarkdownAppStartupClearAndTerminationContracts() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSource = try String(
            contentsOf: root.appendingPathComponent("Sources/Markdown/MarkdownApp.swift"),
            encoding: .utf8
        )
        // H10-18 & H17-37: Verify actual runtime startup order via `performWillFinishLaunchingSequence`,
        // AND restrict the source-level check strictly to the body of `applicationWillFinishLaunching`.
        var guiOrder: [String] = []
        AppDelegate.performWillFinishLaunchingSequence(
            isRegisterOnlyLaunch: false,
            installNotificationDelegate: { guiOrder.append("notification-delegate") },
            installPresenters: { guiOrder.append("presenters") },
            registerURLEventHandler: { guiOrder.append("url-handler") }
        )
        XCTAssertEqual(guiOrder, ["notification-delegate", "presenters", "url-handler"],
                       "Feedback presenters MUST be installed before URL event handler registration")

        var registerOnlyOrder: [String] = []
        AppDelegate.performWillFinishLaunchingSequence(
            isRegisterOnlyLaunch: true,
            installNotificationDelegate: { registerOnlyOrder.append("notification-delegate") },
            installPresenters: { registerOnlyOrder.append("presenters") },
            registerURLEventHandler: { registerOnlyOrder.append("url-handler") }
        )
        XCTAssertEqual(registerOnlyOrder, ["url-handler"])

        let willFinishStart = try XCTUnwrap(appSource.range(of: "func applicationWillFinishLaunching("))
        let didFinishStart = try XCTUnwrap(appSource.range(of: "func applicationDidFinishLaunching("))
        let willFinishBody = String(appSource[willFinishStart.lowerBound..<didFinishStart.lowerBound])
        let installCallRange = try XCTUnwrap(willFinishBody.range(of: "self.installFeedbackPresenters()"))
        let urlHandlerRange = try XCTUnwrap(willFinishBody.range(of: "NSAppleEventManager.shared().setEventHandler"))
        XCTAssertLessThan(installCallRange.lowerBound, urlHandlerRange.lowerBound,
                          "applicationWillFinishLaunching body must call installFeedbackPresenters before registering kAEGetURL")

        // H10-03 & H10-19 & H10-21 & H10-23 & H11-06 & H11-33: Unified termination flush checks telemetry + relaunch and offers contextual Report This Problem after cancelling quit.
        XCTAssertTrue(appSource.contains("UsageTelemetry.shared.capturePendingPreferenceWriteBatchID()"))
        XCTAssertTrue(appSource.contains("AppRelaunchCoordinator.shared.launchPendingReplacementAfterConfirmedTermination"))
        XCTAssertTrue(appSource.contains("AppRelaunchCoordinator.shared.cancelPendingRelaunch()"))
        XCTAssertTrue(appSource.contains("\"quit-save-multiple\""))
        XCTAssertTrue(appSource.contains("IncidentFeedbackControls(draft: frozenDraft)"))

        // H10-22: Clear Error History uses `clearErrorHistoryWithRecovery()` without writing a new incident into the history store.
        XCTAssertTrue(appSource.contains("Self.clearErrorHistoryWithRecovery()"))
        XCTAssertTrue(appSource.contains("stage: \"history-clear\""))

        // H10-09: Reload File and Open in External Editor disable when no file URL is active.
        XCTAssertTrue(appSource.contains(".disabled(documentPathSelection.url?.isFileURL != true)"))
    }

    // MARK: - H10-24, H10-25, H10-26, H10-27: Quick Look registration role preservation & ledger retirement

    func testH10_24_ExplicitSelfChoiceNotOverwrittenByTemporaryUpgradeFallback() throws {
        let dir = try makeTempDir(label: "h10-24")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)

        let selfID = "com.xykong.Markdown"
        var currentAll: [String: String] = [
            "net.daringfireball.markdown": "com.apple.dt.Xcode",
            "public.markdown": "com.apple.dt.Xcode",
            "net.ia.markdown": "com.apple.dt.Xcode",
        ]
        var roleSetCalls: [(String, LSRolesMask, String)] = []

        let result = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: [
                "net.daringfireball.markdown": selfID,
                "public.markdown": selfID,
                "net.ia.markdown": selfID,
            ],
            captureEditors: { currentAll },
            currentEditorProvider: { currentAll[$0] },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .valid([QuickLookRegistration.identifier]),
                    userHasOrdered: .valid(true)
                )
            },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(extURL.path)\n")
                }
                if exec.hasSuffix("lsregister") {
                    for k in currentAll.keys { currentAll[k] = selfID }
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { type in
                let v = currentAll[type]
                return QuickLookRegistration.EditorRoleHandlers(all: v, viewer: v, editor: v)
            },
            setRoleHandlerProvider: { type, role, editor in
                roleSetCalls.append((type, role, editor))
                currentAll[type] = editor
                return noErr
            }
        )

        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(roleSetCalls.isEmpty, "Explicit self selection must never write back temporary fallback com.apple.dt.Xcode")
    }

    func testH10_25_SplitRoleRepairRereadsEditorBeforeSetterAndSkipsConcurrentThirdPartyChoice() throws {
        let dir = try makeTempDir(label: "h10-25")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)

        let selfID = "com.xykong.Markdown"
        let uti = "net.daringfireball.markdown"
        var roles = QuickLookRegistration.EditorRoleHandlers(all: "com.viewer.A", viewer: "com.viewer.A", editor: "com.editor.B")
        var roleWrites: [(LSRolesMask, String)] = []

        let result = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            captureEditors: { roles.all.map { [uti: $0] } ?? [:] },
            currentEditorProvider: { $0 == uti ? roles.all : nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .valid([QuickLookRegistration.identifier]),
                    userHasOrdered: .valid(true)
                )
            },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(extURL.path)\n")
                }
                if exec.hasSuffix("lsregister") {
                    roles = QuickLookRegistration.EditorRoleHandlers(all: selfID, viewer: selfID, editor: selfID)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { $0 == uti ? roles : QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { type, role, target in
                guard type == uti else { return noErr }
                roleWrites.append((role, target))
                if role == .viewer {
                    roles.viewer = target
                    // Simulate concurrent user choice switching `.editor` to third-party C while viewer is restored!
                    roles.editor = "com.editor.C"
                } else if role == .editor {
                    roles.editor = target
                }
                return noErr
            }
        )

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(roleWrites.count, 1, "Must restore viewer A and skip overwriting concurrent editor C with stale B")
        XCTAssertEqual(roleWrites.first?.0, .viewer)
        XCTAssertEqual(roleWrites.first?.1, "com.viewer.A")
        XCTAssertEqual(roles.editor, "com.editor.C")
        XCTAssertEqual(result.editorVerificationStatus, .thirdPartyChanged)
    }

    func testH10_27_VerificationUsesEffectiveRestoredTargetInsteadOfReportingNoPriorEditor() throws {
        let dir = try makeTempDir(label: "h10-27")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)

        let selfID = "com.xykong.Markdown"
        let uti = "net.daringfireball.markdown"
        var roles = QuickLookRegistration.EditorRoleHandlers(all: selfID, viewer: selfID, editor: selfID)

        let result = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: [uti: "com.saved.EditorA"],
            captureEditors: { [uti: selfID] },
            currentEditorProvider: { $0 == uti ? roles.all : nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .valid([QuickLookRegistration.identifier]),
                    userHasOrdered: .valid(true)
                )
            },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(extURL.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { $0 == uti ? roles : QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { type, role, target in
                guard type == uti else { return noErr }
                if role == .all {
                    roles = QuickLookRegistration.EditorRoleHandlers(all: target, viewer: target, editor: target)
                }
                return noErr
            }
        )

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(roles.all, "com.saved.EditorA")
        XCTAssertEqual(
            result.editorVerificationStatus,
            .preserved,
            "Restoring an explicit saved editor when pre-reg resolved to self must verify as .preserved, not .noPriorEditor"
        )
    }

    // MARK: - H10-28: Self-test distinguishes invalid JSON log output from valid empty arrays

    func testH10_28_QuickLookProbeEvidenceReturnsThreeWayParseOutcome() {
        let exe = URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview")
        let token = UUID().uuidString
        XCTAssertEqual(
            QuickLookProbeEvidence.inspectRendered(in: "warning on stderr\n[]", token: token, version: "1.0.0", build: "1", executableURL: exe),
            .invalidJSON,
            "Merged stderr text corrupting JSON must classify as .invalidJSON, not .notMatched"
        )
        XCTAssertEqual(
            QuickLookProbeEvidence.inspectRendered(in: "[]", token: token, version: "1.0.0", build: "1", executableURL: exe),
            .notMatched
        )
    }

    // MARK: - H10-29: Invalid repair CLI invocations receive localized validation-stage incident without echoing JSON

    func testH10_29_InvalidRepairInvocationAndEditorStateProvideValidationIncident() {
        let inv = CLIErrorGuidance.formatInvalidInvocation(message: "unexpected argument", mode: "--repair-quicklook", languagePreference: "en")
        XCTAssertTrue(inv.contains("Stage: repair-validate-arguments"))
        XCTAssertTrue(inv.contains("https://github.com/xykong/flux-markdown/issues/new"))

        let badEditor = CLIErrorGuidance.formatInvalidEditorState(languagePreference: "zh-Hans")
        XCTAssertTrue(badEditor.contains("Stage: repair-validate-arguments"))
        XCTAssertTrue(badEditor.contains("FluxMarkdown --default-md-state"))
        XCTAssertTrue(badEditor.contains("https://github.com/xykong/flux-markdown/issues/new"))
    }

    // MARK: - H10-20, H10-33, H10-34, H10-36, H10-37, H10-38, H10-39, H10-41, H10-42: Follow-up controller fixes







    // MARK: - H10-44 & H10-45: Save-and-New-Report revision guard & FIFO archived draft rotation


    // MARK: - H10-46, H10-47, H10-49, H10-50, H10-51: FeedbackMaterialWindow fixes


    // MARK: - H10-52 & H10-55: Promotion unavailable retry & UsageTelemetrySetting explicit loading state

    func testH10_52_And_H10_55_PromotionUnavailableRetryAndUsageLoadingState() throws {
        // H10-52: `.unavailable` triggers bounded retry preserving original claimID (never silently dropped).
        let code = String(repeating: "b", count: 64)
        let req = try XCTUnwrap(PromotionClaimRequest(url: URL(string: "markdownpreview://attribution?code=\(code)")!))
        let ctrl = PromotionAttributionController.shared
        defer { ctrl.failurePresenterForTesting = nil }

        var capturedError: PromotionClaimError?
        var capturedRetry: (() -> Void)?
        ctrl.failurePresenterForTesting = { err, retry in
            capturedError = err
            capturedRetry = retry
        }
        var retriedClaimID: String?
        ctrl.handleClaimResultForTesting(
            .failure(.unavailable),
            request: req,
            installation: UUID().uuidString.lowercased(),
            retryAction: { retriedClaimID = $0.claimID }
        )
        XCTAssertEqual(capturedError, .unavailable)
        XCTAssertNotNil(capturedRetry, "Transient .unavailable must provide bounded retry")
        capturedRetry?()
        XCTAssertEqual(retriedClaimID, req.claimID, "Retry must preserve the original claim ID")

        // H10-55 & B11-38: Construct UsageTelemetrySetting with isolated unreadable telemetry, hold its
        // initial lock, assert real initial loading UI (ProgressIndicator, no NSSwitch), then release
        // and verify transition to resolved unavailable state without ProgressIndicator!
        let dir = try makeTempDir(label: "h10-55-telemetry")
        let stateFile = dir.appendingPathComponent("state.json")
        try Data("{corrupt-json".utf8).write(to: stateFile)
        let isolatedTelemetry = UsageTelemetry(directory: dir)
        let lockHeld = DispatchSemaphore(value: 0)
        let releaseLock = DispatchSemaphore(value: 0)
        defer { releaseLock.signal() }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = isolatedTelemetry.transaction(wait: true, lockTimeout: 5.0) { _ in
                lockHeld.signal()
                _ = releaseLock.wait(timeout: .now() + 5.0)
                return true
            }
        }
        XCTAssertEqual(lockHeld.wait(timeout: .now() + 2.0), .success)

        func collectSubviews(in root: NSView) -> [NSView] {
            var all = [root]
            for sub in root.subviews { all.append(contentsOf: collectSubviews(in: sub)) }
            return all
        }
        let host = NSHostingView(rootView: UsageTelemetrySetting(telemetry: isolatedTelemetry))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 140)
        host.layoutSubtreeIfNeeded()
        let initialViews = collectSubviews(in: host)
        XCTAssertTrue(initialViews.contains(where: { $0 is NSProgressIndicator }), "Initial unresolved view must render loading indicator")
        XCTAssertFalse(initialViews.contains(where: { $0 is NSSwitch }), "Initial unresolved view must not display Off toggle")

        releaseLock.signal()
        let transitioned = pumpMain(timeout: 3.0) {
            host.layoutSubtreeIfNeeded()
            return !collectSubviews(in: host).contains(where: { $0 is NSProgressIndicator })
        }
        XCTAssertTrue(transitioned, "After blocked read finishes with corrupt file, view must leave loading state and show unavailable recovery")
    }
}
