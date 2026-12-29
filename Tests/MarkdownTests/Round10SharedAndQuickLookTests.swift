import AppKit
import CryptoKit
import Foundation
import WebKit
import XCTest

private final class R10PromotionURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var requestCount = 0

    static func reset() {
        lock.lock()
        requestCount = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requestCount += 1
        Self.lock.unlock()
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round10SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var tempDirs: [URL] = []
    private var userDefaultsSuites: [(String, UserDefaults)] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Install shared isolation guard BEFORE any PreviewViewController / ErrorFeedback construction (B11-02).
        isolation = try TestEnvironmentIsolationGuard(label: "r10-shared")
    }

    override func tearDown() {
        FeedbackAttachmentJob.directoryOverride = nil
        R10PromotionURLProtocol.reset()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        for (suite, defaults) in userDefaultsSuites {
            defaults.removePersistentDomain(forName: suite)
        }
        userDefaultsSuites.removeAll()
        for dir in tempDirs {
            // Restore permissions in case a test chmod'd a file or directory to 0o000.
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
            .appendingPathComponent("flux-r10-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedPreferences(label: String, history: SettingsHistoryStore? = nil) throws -> (AppearancePreference, SharedPreferenceStore, UserDefaults, URL) {
        let dir = try makeTempDir(label: label)
        let suiteName = "com.xykong.flux.r10.\(label).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        userDefaultsSuites.append((suiteName, defaults))
        let storeURL = dir.appendingPathComponent("prefs.plist")
        let sharedStore = SharedPreferenceStore(fileURL: storeURL)
        let prefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: defaults,
            migrateFromAppGroup: false,
            history: history
        )
        prefs.applyLocalLanguage = { _ in }
        prefs.applyObservedLanguage = { _ in }
        return (prefs, sharedStore, defaults, dir)
    }

    private func pumpMainRunLoop(timeout: TimeInterval = 3.0, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    // MARK: - Q10-01: Follow tail replacement with UTF-16LE on same inode decodes freshly

    func testQ10_01_FollowTailInPlaceReplacementWithUTF16LEDecodesFreshly() throws {
        let dir = try makeTempDir(label: "q10-01")
        let file = dir.appendingPathComponent("follow.md")

        // Build > 2 MiB multiline Windows-1252 file (café = 0xE9 byte).
        var win1252 = Data()
        let line = Data("caf".utf8) + Data([0xE9]) + Data(" log entry line 0123456789abcdef\n".utf8)
        while win1252.count <= PreviewFileReader.previewLimit + 65_536 {
            win1252.append(line)
        }
        try win1252.write(to: file)

        let initialTail = try PreviewFileReader.readTail(file, window: PreviewFileReader.previewLimit)
        XCTAssertGreaterThan(initialTail.startByte, 0, "Initial >2 MiB file should produce a tail window starting past byte 0")
        XCTAssertNotEqual(initialTail.encoding, String.Encoding.utf8, "Initial Windows-1252 file should not be UTF-8")
        XCTAssertNotNil(initialTail.tailCheckpoint, "Multiline file should produce a tail checkpoint")
        var stBefore = stat()
        XCTAssertEqual(stat(file.path, &stBefore), 0)

        // Rewrite the exact same inode in place with short UTF-16LE + BOM ("A\n").
        let fh = try FileHandle(forWritingTo: file)
        defer { try? fh.close() }
        try fh.truncate(atOffset: 0)
        try fh.seek(toOffset: 0)
        let utf16LE = Data([0xFF, 0xFE, 0x41, 0x00, 0x0A, 0x00])
        try fh.write(contentsOf: utf16LE)
        try fh.synchronize()
        var stAfter = stat()
        XCTAssertEqual(stat(file.path, &stAfter), 0)
        XCTAssertEqual(stBefore.st_ino, stAfter.st_ino)

        let replaced = try PreviewFileReader.readTail(file, window: PreviewFileReader.previewLimit, previous: initialTail)
        XCTAssertFalse(replaced.isTruncated)
        XCTAssertEqual(replaced.content, "A\n")
    }

    // MARK: - Q10-02: Inline Try Again for moduleUnavailable / renderer / source reloads preview in place

    func testQ10_02_ModuleUnavailableRecoverReloadsPreviewInPlace() throws {
        let dir = try makeTempDir(label: "q10-02")
        let file = dir.appendingPathComponent("diagram.md")
        try "# Diagram\n```mermaid\ngraph TD; A-->B;\n```\n".write(to: file, atomically: true, encoding: .utf8)

        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q10-02-prefs")
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        _ = vc.view
        vc.webView?.stopLoading()
        vc.asyncScriptRunnerForTesting = { _, done in done(.success(["result": [:], "status": ["status": "completed"]])) }
        vc.setWebViewLoadedForTesting(true)

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        _ = pumpMainRunLoop(timeout: 0.2) { !vc.activeCopyGenerationForTesting.isEmpty }

        let readVersionBefore = vc.currentFileReadVersionForTesting
        let generation = vc.currentFeedbackScopeForTesting

        // Record the moduleUnavailable Mermaid failure, then activate its inline Try Again recover action.
        XCTAssertTrue(vc.receiveErrorFeedbackForTesting([
            "action": "record",
            "kind": "mermaid",
            "reason": "moduleUnavailable",
            "generation": generation,
            "id": "1"
        ]))
        vc.handleErrorFeedbackForTesting([
            "action": "recover",
            "kind": "mermaid",
            "reason": "moduleUnavailable",
            "generation": generation,
            "id": "1"
        ])
        XCTAssertTrue(
            pumpMainRunLoop(timeout: 2.0) { vc.currentFileReadVersionForTesting > readVersionBefore },
            "moduleUnavailable recover must trigger an in-place reload instead of host handoff"
        )
    }

    // MARK: - Q10-03: Oversized (>32 MiB) diagram save refuses host launch and offers local Copy PNG

    func testQ10_03_OversizedDiagramSaveRefusesHostLaunchAndOffersLocalCopyPNG() throws {
        let dir = try makeTempDir(label: "q10-03")
        let file = dir.appendingPathComponent("huge.md")
        try "# Huge\n".write(to: file, atomically: true, encoding: .utf8)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x00])
        let service = DiagramExportService()
        service.rasterizeOverride = { _, completion in
            completion(.success(fakePNG))
            return nil
        }
        var openAppCalled = false
        let bridge = DiagramExportBridge(service: service, pasteboard: pasteboard)
        bridge.openForReading = { _, done in
            openAppCalled = true
            done(true)
        }
        var replies: [String] = []
        bridge.replyObserver = { _, _, status in replies.append(status) }

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let generation = UUID().uuidString
        let req = DiagramExportRequest(
            id: "1",
            generation: generation,
            action: "savePng",
            svg: "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'></svg>"
        )

        bridge.handleRequest(
            req,
            webView: webView,
            generation: generation,
            fileURL: file,
            quickLook: true,
            canOpenInHostApp: false,
            isCurrent: { true },
            reload: {}
        )

        XCTAssertFalse(openAppCalled, "Save PNG must NOT launch host app when file exceeds 32 MiB")
        XCTAssertEqual(replies, ["failed"])
        let notices = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(notices.count, 1)
        let notice = try XCTUnwrap(notices.first)
        XCTAssertEqual(notice.failureKind, .previewLimitBeyondApp)

        // Click the primary recovery button ("Copy PNG") and verify it copies locally to pasteboard.
        notice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(
            pumpMainRunLoop(timeout: 2.0) { replies.contains("copied") },
            "Clicking Copy PNG recovery should copy diagram PNG locally"
        )
        XCTAssertEqual(pasteboard.data(forType: .png), fakePNG)
        XCTAssertFalse(openAppCalled)
    }

    // MARK: - Q10-04: Automatic recovery preserves feedback fallback overlays

    func testQ10_04_AutomaticRecoveryPreservesFeedbackFallbackOverlay() throws {
        let dir = try makeTempDir(label: "q10-04")
        let file = dir.appendingPathComponent("note.md")
        try "# Initial\n".write(to: file, atomically: true, encoding: .utf8)

        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q10-04-prefs")
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        _ = vc.view
        vc.webView?.stopLoading()
        var initialRenderCount = 0
        vc.asyncScriptRunnerForTesting = { _, done in
            initialRenderCount += 1
            done(.success(["result": [:], "status": ["status": "completed"]]))
        }
        vc.setWebViewLoadedForTesting(true)

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) { initialRenderCount >= 1 && !vc.hasActiveRenderOwnerForTesting })
        let fallbackIncident = ErrorFeedback.capture(.reload, stage: "quicklook-reload")
        IncidentNotice.fallback(in: vc.view, draft: IncidentDraft(fallbackIncident))
        let fallback = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.isFallbackOverlay })
        XCTAssertTrue(fallback.isFallbackOverlay)

        // Trigger automatic recovery read with updated content.
        try "# Updated\n".write(to: file, atomically: true, encoding: .utf8)
        let pollExp = expectation(description: "poll")
        vc.triggerAutoPollReloadForTesting { _ in pollExp.fulfill() }
        wait(for: [pollExp], timeout: 5.0)

        XCTAssertTrue(
            vc.currentAllNoticesForTesting().contains { $0 === fallback },
            "Automatic recovery must preserve active feedback fallback overlays"
        )
    }

    // MARK: - Q10-05 & H10-19 & B11-35: Shared deadline covers BOTH shared plist AND slow settings history

    func testQ10_05_FlushSharedPreferencesSharedDeadlineCoversSlowHistoryWrite() throws {
        let dir = try makeTempDir(label: "q10-05")
        let historyURL = dir.appendingPathComponent("settings-history.json")
        let history = SettingsHistoryStore(fileURL: historyURL, appVersion: "1.0.0")
        let blockWrite = DispatchSemaphore(value: 0)
        let enteredWrite = DispatchSemaphore(value: 0)
        let enterLock = NSLock()
        var enteredHistoryPhase = false
        history.beforeWriteForTesting = {
            enterLock.lock(); enteredHistoryPhase = true; enterLock.unlock()
            enteredWrite.signal()
            _ = blockWrite.wait(timeout: .now() + 5)
        }
        defer { blockWrite.signal() }

        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q10-05-prefs", history: history)
        prefs.baseFontSize = 18.0
        history.record(key: "baseFontSize", oldValue: 16.0, newValue: 18.0, source: .settings)

        var flushResult: Bool?
        var callbackCount = 0
        let start = ProcessInfo.processInfo.systemUptime
        prefs.flushSharedPreferencesAsync(timeout: 0.35) { ok in
            callbackCount += 1
            flushResult = ok
        }

        // B11-35: Prove the history flush phase actually entered BEFORE accepting the timeout!
        XCTAssertEqual(enteredWrite.wait(timeout: .now() + 1.0), .success, "Flush must enter the blocked history write phase before timing out")
        enterLock.lock()
        let didEnterBeforeTimeout = enteredHistoryPhase
        enterLock.unlock()
        XCTAssertTrue(didEnterBeforeTimeout)

        XCTAssertTrue(
            pumpMainRunLoop(timeout: 1.5) { flushResult != nil },
            "flushSharedPreferencesAsync must settle within bounded shared deadline even when history write stalls"
        )
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertEqual(flushResult, false)
        XCTAssertLessThan(elapsed, 1.2)

        // Release blocked history write, wait deterministically for history queue AND main-queue drain, then verify single settlement.
        blockWrite.signal()
        history.waitForQueueDrainForTesting()
        let mainDrained = expectation(description: "main queue drained after history write")
        DispatchQueue.main.async { mainDrained.fulfill() }
        wait(for: [mainDrained], timeout: 2.0)
        XCTAssertEqual(callbackCount, 1, "flushSharedPreferencesAsync must settle strictly once")
    }

    // MARK: - Q10-06: Follow stops cleanly when renderer handshake times out during startup

    func testQ10_06_FollowStopsOnStartupHandshakeTimeout() throws {
        let dir = try makeTempDir(label: "q10-06")
        let file = dir.appendingPathComponent("startup.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)

        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q10-06-prefs")
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.handshakeTimeoutIntervalForTesting = 0.08
        _ = vc.view
        vc.startFollowingForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        let prepExp = expectation(description: "prepare timeout")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        XCTAssertTrue(
            pumpMainRunLoop(timeout: 1.0) { !vc.isFollowEnabledForTesting },
            "Follow must turn off on startup handshake timeout instead of staying stuck on Stop Following"
        )
    }

    // MARK: - Q10-07: Crossing 32 MiB limit with unchanged prefix forces re-render to refresh labels

    func testQ10_07_Crossing32MiBWithUnchangedPrefixTriggersRerender() throws {
        let dir = try makeTempDir(label: "q10-07")
        let file = dir.appendingPathComponent("growing.md")
        let prefix = "# Growing\n```mermaid\ngraph TD; A-->;\n```\n"
        try prefix.write(to: file, atomically: true, encoding: .utf8)

        // Write 31 MiB valid UTF-8 Markdown file (under 32 MiB host limit) without NUL bytes.
        let chunk = Data(repeating: 0x20, count: 1024 * 1024 - 1) + Data([0x0A])
        try prefix.write(to: file, atomically: true, encoding: .utf8)
        let fh = try FileHandle(forWritingTo: file)
        try fh.seekToEnd()
        for _ in 0..<31 {
            try fh.write(contentsOf: chunk)
        }
        try fh.synchronize()
        try fh.close()

        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q10-07-prefs")
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        _ = vc.view
        vc.webView?.stopLoading()
        var renderCallCount = 0
        vc.asyncScriptRunnerForTesting = { _, done in
            renderCallCount += 1
            done(.success(["result": [:], "status": ["status": "completed"]]))
        }
        vc.setWebViewLoadedForTesting(true)

        let prepExp = expectation(description: "prepare 31MiB")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) { renderCallCount >= 1 && !vc.hasActiveRenderOwnerForTesting })
        let renderBefore = vc.currentRenderVersionForTesting

        // Append 2 MiB of valid UTF-8 to cross the 32 MiB host limit WITHOUT changing the first 2 MiB prefix.
        let fh2 = try FileHandle(forWritingTo: file)
        try fh2.seekToEnd()
        for _ in 0..<2 {
            try fh2.write(contentsOf: chunk)
        }
        try fh2.synchronize()
        try fh2.close()

        let pollExp = expectation(description: "poll 33MiB")
        vc.triggerAutoPollReloadForTesting { _ in pollExp.fulfill() }
        wait(for: [pollExp], timeout: 5.0)

        XCTAssertGreaterThan(
            vc.currentRenderVersionForTesting,
            renderBefore,
            "Crossing the 32 MiB limit must trigger a re-render to update canOpenInHostApp and inline labels"
        )
    }

    // MARK: - Q10-08: Closing a preview preserves deliberate live-resize size over later programmatic layout

    func testQ10_08_ViewWillDisappearPreservesLastUserResizedSizeOverProgrammaticLayout() throws {
        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q10-08")
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 940, height: 720),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }

        window.contentView = vc.view
        vc.enableResizeTrackingForTesting()
        vc.view.frame = NSRect(x: 0, y: 0, width: 940, height: 720)
        vc.viewDidLayout()

        // Validated paired live resize at 940x720.
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        XCTAssertEqual(prefs.quickLookSize, CGSize(width: 940, height: 720))

        // Host programmatically lays out the same window at 1080x820 without a live-resize pair.
        vc.view.frame = NSRect(x: 0, y: 0, width: 1080, height: 820)
        vc.viewDidLayout()

        // Closing the preview must NOT overwrite 940x720 with programmatic 1080x820.
        vc.viewWillDisappear()
        XCTAssertEqual(
            prefs.quickLookSize,
            CGSize(width: 940, height: 720),
            "viewWillDisappear must persist only the last validated live-resize size"
        )
    }

    // MARK: - Q10-09 & B11-27: Nonce-bearing TSV probe skips Markdown verifyQuickLookProbe while Markdown positive control runs it

    func testQ10_09_TSVProbeFileDoesNotRequireMarkdownSelfTestVerification() throws {
        let dir = try makeTempDir(label: "q10-09")
        let token = UUID().uuidString
        let nonce = UUID().uuidString
        let tsvProbe = dir.appendingPathComponent("flux-quicklook-probe-\(token)--\(nonce).tsv")
        try "colA\tcolB\n1\t2\n".write(to: tsvProbe, atomically: true, encoding: .utf8)
        let mdProbe = dir.appendingPathComponent("flux-quicklook-probe-\(token)--\(nonce).md")
        try QuickLookProbeEvidence.fixture(nonce: nonce).write(to: mdProbe, atomically: true, encoding: .utf8)

        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q10-09-prefs")

        // 1. Nonce-bearing TSV probe: must render via async script runner WITHOUT invoking window.verifyQuickLookProbe.
        let tsvVC = PreviewViewController()
        tsvVC.appearancePreferences = prefs
        _ = tsvVC.view
        tsvVC.webView?.stopLoading()
        tsvVC.setWebViewLoadedForTesting(true)
        var tsvScripts: [String] = []
        tsvVC.asyncScriptRunnerForTesting = { script, done in
            tsvScripts.append(script)
            done(.success(["result": [:], "status": ["status": "completed"]]))
        }
        let tsvExp = expectation(description: "prepare nonce TSV probe")
        tsvVC.preparePreviewOfFile(at: tsvProbe) { _ in tsvExp.fulfill() }
        wait(for: [tsvExp], timeout: 5.0)
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) { !tsvScripts.isEmpty }, "TSV probe must actually execute a render script")

        XCTAssertNotNil(QuickLookProbeEvidence.probeInfo(for: tsvProbe)?.nonce)
        XCTAssertFalse(
            tsvScripts.contains { $0.contains("verifyQuickLookProbe") },
            "Nonce-bearing TSV probe must not invoke Markdown window.verifyQuickLookProbe"
        )

        // 2. Nonce-bearing Markdown positive control: MUST invoke window.verifyQuickLookProbe!
        let mdVC = PreviewViewController()
        mdVC.appearancePreferences = prefs
        _ = mdVC.view
        mdVC.webView?.stopLoading()
        mdVC.setWebViewLoadedForTesting(true)
        var mdScripts: [String] = []
        mdVC.asyncScriptRunnerForTesting = { script, done in
            mdScripts.append(script)
            done(.success([
                "result": [:],
                "status": ["status": "completed"],
                "probe": ["ok": false, "reason": "wrong-dom"]
            ]))
        }
        let mdExp = expectation(description: "prepare nonce Markdown probe")
        mdVC.preparePreviewOfFile(at: mdProbe) { _ in mdExp.fulfill() }
        wait(for: [mdExp], timeout: 5.0)
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) { !mdScripts.isEmpty }, "Markdown probe must execute render script")

        XCTAssertTrue(
            mdScripts.contains { $0.contains("verifyQuickLookProbe") },
            "Nonce-bearing Markdown positive control must invoke window.verifyQuickLookProbe"
        )
    }

    // MARK: - Q10-10: GitHub link failure in Quick Look uses Copy Link for repository URL

    func testQ10_10_GitHubLinkFailureUsesCopyLinkForRepositoryURL() throws {
        let dir = try makeTempDir(label: "q10-10")
        let file = dir.appendingPathComponent("readme.md")
        try "# Readme\n".write(to: file, atomically: true, encoding: .utf8)

        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q10-10-prefs")
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.simulateRendererReadyForTesting()
        vc.githubRepositoryOpenerForTesting = { done in done(false) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)

        vc.simulateLinkClickForTesting(GitHubStar.repository.absoluteString)
        let noticeFound = pumpMainRunLoop(timeout: 2.0) {
            vc.currentAllNoticesForTesting().contains { $0.failureKind == .browser }
        }
        XCTAssertTrue(noticeFound, "Failed GitHub repository handoff should mount a .browser incident notice")
        let notice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.failureKind == .browser })
        XCTAssertEqual(
            notice.primaryRecoveryTitleForTesting,
            ErrorFeedback.text("Copy Link"),
            "GitHub link failure recovery must copy the repository link, not open the previewed document"
        )
    }

    // MARK: - Q10-11: Completed debounced preference save clears pending write indicator

    func testQ10_11_CompletedDebouncedPreferenceSaveClearsPendingWrites() throws {
        let dir = try makeTempDir(label: "q10-11")
        let history = SettingsHistoryStore(fileURL: dir.appendingPathComponent("history.json"), appVersion: "1.0.0")
        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q10-11-prefs", history: history)

        prefs.baseFontSize = 19.0
        history.record(key: "baseFontSize", oldValue: 16.0, newValue: 19.0, source: .settings)
        XCTAssertTrue(prefs.hasPendingSharedPreferenceWrites)

        XCTAssertTrue(
            pumpMainRunLoop(timeout: 3.0) { !prefs.hasPendingSharedPreferenceWrites },
            "After debounced plist and history writes complete, hasPendingSharedPreferenceWrites must return false"
        )
    }

    // MARK: - Q10-12 & H10-40: Allowed stages include compound repair warnings and host feedback stages

    func testQ10_12_And_H10_40_AllowedStagesAcceptCompoundRepairAndHostStages() {
        let expectedStages = [
            "repair-warn-cache-spotlight",
            "repair-warn-cache-editor",
            "repair-warn-editor-spotlight",
            "repair-warn-cache-editor-spotlight",
            "repair-validate-arguments",
            "material-read",
            "material-validate",
            "material-package",
            "usage-read",
            "follow-up-sync",
            "export-diagram",
            "help-open"
        ]
        for stage in expectedStages {
            let incident = ErrorFeedback.capture(.fileRead, stage: stage)
            XCTAssertEqual(incident.stage, stage, "Stage '\(stage)' must survive ErrorIncident allowlist validation")
            XCTAssertTrue(incident.report.contains("Stage: \(stage)"))
        }
    }

    // MARK: - Q10-13: Notice bottom inset is weakly tracked and cleared on viewWillDisappear

    func testQ10_13_NoticeBottomInsetClearedOnDisappearAndReleasedWithView() throws {
        let vc = PreviewViewController()
        _ = vc.view
        IncidentNotice.setBottomInset(52, for: vc.view)
        XCTAssertEqual(IncidentNotice.bottomInsetForTesting(for: vc.view), 52)
        vc.viewWillDisappear()
        XCTAssertEqual(IncidentNotice.bottomInsetForTesting(for: vc.view), 0)

        weak var weakView: NSView?
        autoreleasepool {
            let transient = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
            weakView = transient
            IncidentNotice.setBottomInset(52, for: transient)
            XCTAssertEqual(IncidentNotice.bottomInsetForTesting(for: transient), 52)
        }
        XCTAssertNil(weakView, "Bottom-inset tracking must not strongly retain retired views")
    }

    // MARK: - H10-01 & H10-41: Transient metadata read errors preserve folder; corrupt JSON requires explicit confirmation

    func testH10_01_And_H10_41_TransientReadPreservesJobAndScanSeparatesStates() throws {
        let root = try makeTempDir(label: "h10-01")
        FeedbackAttachmentJob.directoryOverride = root

        let validZip = root.appendingPathComponent("valid.zip")
        try Data("PK\u{03}\u{04}valid".utf8).write(to: validZip)
        let unreadableZip = root.appendingPathComponent("unreadable.zip")
        try Data("PK\u{03}\u{04}unreadable".utf8).write(to: unreadableZip)

        // 1. Valid job
        let validIncident = ErrorFeedback.capture(.fileRead, stage: "test")
        let validDraft = IncidentDraft(validIncident)
        validDraft.includeDocument = true
        validDraft.materialContext = FeedbackMaterialContext(document: "# Valid\n", sample: nil, originalURL: nil, provenance: "test", mode: "document")
        let validJob = try FeedbackAttachmentJob.prepare(validDraft, zip: validZip)

        // 2. Unreadable metadata job (chmod 0o000 on meta.json)
        let unreadableIncident = ErrorFeedback.capture(.fileRead, stage: "test")
        let unreadableDraft = IncidentDraft(unreadableIncident)
        unreadableDraft.includeDocument = true
        unreadableDraft.materialContext = FeedbackMaterialContext(document: "# Unreadable\n", sample: nil, originalURL: nil, provenance: "test", mode: "document")
        _ = try FeedbackAttachmentJob.prepare(unreadableDraft, zip: unreadableZip)
        let unreadableDir = root.appendingPathComponent(unreadableIncident.id.uuidString, isDirectory: true)
        let unreadableMeta = unreadableDir.appendingPathComponent("job.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableMeta.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableMeta.path)
        }

        // 3. Confirmed corrupt metadata job
        let corruptIncident = ErrorFeedback.capture(.fileRead, stage: "test")
        let corruptDir = root.appendingPathComponent(corruptIncident.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("{not valid json".utf8).write(to: corruptDir.appendingPathComponent("job.json"))

        // H10-41: scanAllMetadata separates all three states cleanly.
        let scan = FeedbackAttachmentJob.scanAllMetadata()
        XCTAssertEqual(scan.jobs.map(\.incident.id), [validJob.incident.id])
        XCTAssertEqual(scan.unreadableIncidentIDs, [unreadableIncident.id])
        XCTAssertEqual(scan.corruptIncidentIDs, [corruptIncident.id])

        // H10-01: inspectMetadata distinguishes transient I/O error from corrupt JSON.
        if case .transientIOError = FeedbackAttachmentJob.inspectMetadata(unreadableIncident.id) {
            // expected
        } else {
            XCTFail("chmod 000 meta.json must classify as .transientIOError")
        }
        if case .corruptJournal = FeedbackAttachmentJob.inspectMetadata(corruptIncident.id) {
            // expected
        } else {
            XCTFail("Invalid JSON meta.json must classify as .corruptJournal")
        }

        // discardCorruptLocalJob must REFUSE to delete unreadable folder.
        let discardExp = expectation(description: "discard transient error")
        var discardError: Error?
        Task {
            do {
                _ = try await FeedbackAttachmentCoordinator.shared.discardCorruptLocalJob(incident: unreadableIncident.id)
            } catch {
                discardError = error
            }
            discardExp.fulfill()
        }
        wait(for: [discardExp], timeout: 3.0)
        XCTAssertEqual(discardError as? FeedbackAttachmentError, .transientReadError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadableDir.path), "Transient read error must preserve attachment folder")

        // IncidentReportWindow offers Retry Reading Attachment and restores Delete Uploaded Attachment once readable.
        let unreadableWindow = IncidentReportWindow(draft: unreadableDraft)
        XCTAssertTrue(
            pumpMainRunLoop(timeout: 2.0) {
                !unreadableWindow.isDeleteAttachmentHiddenForTesting &&
                unreadableWindow.deleteAttachmentTitleForTesting == ErrorFeedback.text("Retry Reading Attachment")
            }
        )
        unreadableWindow.clickDeleteForTesting()
        XCTAssertTrue(pumpMainRunLoop(timeout: 1.0) {
            unreadableWindow.statusTextForTesting == ErrorFeedback.text("Could not read attachment metadata. Local deletion record was preserved; check permissions and retry.")
        })
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadableDir.path), "Clicking retry while unreadable must NOT delete folder")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableMeta.path)
        unreadableWindow.clickDeleteForTesting()
        XCTAssertTrue(
            pumpMainRunLoop(timeout: 2.0) {
                unreadableWindow.deleteAttachmentTitleForTesting == ErrorFeedback.text("Delete Uploaded Attachment")
            }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadableDir.path), "First retry recovery re-binds without immediate deletion")

        // Confirmed corrupt journal requires explicit confirmation before local discard.
        let corruptDraft = IncidentDraft(corruptIncident)
        let corruptWindow = IncidentReportWindow(draft: corruptDraft)
        XCTAssertTrue(
            pumpMainRunLoop(timeout: 2.0) {
                corruptWindow.deleteAttachmentTitleForTesting == ErrorFeedback.text("Discard Damaged Local Record…")
            }
        )
        corruptWindow.confirmCorruptLocalDiscardForTesting = { false }
        corruptWindow.clickDeleteForTesting()
        _ = pumpMainRunLoop(timeout: 0.3) { false }
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptDir.path), "Declining confirmation must preserve corrupt directory")

        corruptWindow.confirmCorruptLocalDiscardForTesting = { true }
        corruptWindow.clickDeleteForTesting()
        XCTAssertTrue(
            pumpMainRunLoop(timeout: 2.0) { !FileManager.default.fileExists(atPath: corruptDir.path) },
            "Accepting explicit confirmation should discard confirmed corrupt local record"
        )
    }

    // MARK: - H10-03: UsageTelemetry tracks and flushes pending preference writes under bounded timeout

    func testH10_03_UsageTelemetryFlushPendingPreferenceWritesAsync() throws {
        let dir = try makeTempDir(label: "h10-03")
        let telemetry = UsageTelemetry(directory: dir)
        let block = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        telemetry.beforeInteractivePreferenceWriteHook = {
            entered.signal()
            _ = block.wait(timeout: .now() + 5)
        }
        defer { block.signal() }

        telemetry.setEnabledAsync(false) { _ in }
        XCTAssertTrue(telemetry.hasPendingPreferenceWrites)
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)

        var timedOutResult: Bool?
        telemetry.flushPendingPreferenceWritesAsync(timeout: 0.15) { ok in
            timedOutResult = ok
        }
        XCTAssertTrue(pumpMainRunLoop(timeout: 1.5) { timedOutResult != nil })
        XCTAssertEqual(timedOutResult, false)

        block.signal()
        var flushedResult: Bool?
        telemetry.flushPendingPreferenceWritesAsync(timeout: 2.0) { ok in
            flushedResult = ok
        }
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.5) { flushedResult != nil })
        XCTAssertEqual(flushedResult, true)
        XCTAssertFalse(telemetry.hasPendingPreferenceWrites)
    }

    // MARK: - H10-11: PDFPublicationArbiter allows external cancel after runner pre-commit failure

    func testH10_11_PDFPublicationArbiterPreCommitFailureAllowsExternalCancel() {
        let arbiter = PDFPublicationArbiter()
        XCTAssertTrue(arbiter.tryMarkRunnerPreCommitFailure())
        XCTAssertTrue(arbiter.isCancelled)
        XCTAssertFalse(arbiter.isExternallyCancelled)
        XCTAssertFalse(arbiter.isFinished)

        // Watchdog can still claim external cancellation if runner stalls cleaning staging.
        XCTAssertTrue(arbiter.tryCancelBeforeCommit())
        XCTAssertTrue(arbiter.isExternallyCancelled)
        XCTAssertTrue(arbiter.isFinished)
        XCTAssertFalse(arbiter.tryBeginCommit())
    }

    // MARK: - H10-12: PreviewFileReader.readWithRevision detects concurrent in-place rewrite

    func testH10_12_PreviewFileReaderReadWithRevisionDetectsInPlaceRewrite() throws {
        let dir = try makeTempDir(label: "h10-12")
        let file = dir.appendingPathComponent("table.tsv")
        try "a\tb\n1\t2\n".write(to: file, atomically: true, encoding: .utf8)

        let clean = try PreviewFileReader.readWithRevision(file)
        XCTAssertFalse(clean.changedDuringRead)

        let mutated = try PreviewFileReader.readWithRevision(file, onRevisionOpened: { _ in
            try? "a\tb\n1\t2\n3\t4\n5\t6\n".write(to: file, atomically: true, encoding: .utf8)
        })
        XCTAssertTrue(mutated.changedDuringRead, "Concurrent replacement during read must flag changedDuringRead")
    }

    // MARK: - H10-17: SharedPreferenceStore migration lock timeout defers without blocking startup

    func testH10_17_SharedPreferenceStoreMigrationDefersUnderFlockContention() throws {
        let dir = try makeTempDir(label: "h10-17")
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let lockURL = dir.appendingPathComponent(".prefs.plist.lock")
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer {
            _ = flock(fd, LOCK_UN)
            Darwin.close(fd)
        }
        XCTAssertEqual(flock(fd, LOCK_EX), 0)

        let sourceSuite = "com.xykong.flux.r10.migrate.\(UUID().uuidString)"
        let sourceDefaults = UserDefaults(suiteName: sourceSuite)!
        userDefaultsSuites.append((sourceSuite, sourceDefaults))
        sourceDefaults.set(22.0, forKey: "baseFontSize")

        let store = SharedPreferenceStore(fileURL: plistURL)
        let start = ProcessInfo.processInfo.systemUptime
        store.migrateFromAppGroupIfNeeded(legacyDefaults: sourceDefaults, lockTimeout: 0.08)
        let elapsed = ProcessInfo.processInfo.systemUptime - start

        XCTAssertLessThan(elapsed, 1.0, "Startup migration must defer promptly under cross-process flock contention")
        XCTAssertNil(store.object(forKey: "baseFontSize"), "Deferred migration should wait until lock is available")

        // Release lock and retry: migration succeeds cleanly.
        _ = flock(fd, LOCK_UN)
        store.migrateFromAppGroupIfNeeded(legacyDefaults: sourceDefaults, lockTimeout: 1.0)
        XCTAssertEqual(store.double(forKey: "baseFontSize"), 22.0)
    }

    // MARK: - H10-22: ErrorIncidentStore.clear returns false and preserves history on write failure

    func testH10_22_ErrorIncidentStoreClearRestoresHistoryOnDiskFailure() throws {
        let dir = try makeTempDir(label: "h10-22")
        // Put a directory at the history file path so atomic rename onto it fails.
        let blockingDir = dir.appendingPathComponent("incidents.json", isDirectory: true)
        try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: true)

        let store = ErrorIncidentStore(fileURL: blockingDir)
        let inc = ErrorFeedback.capture(.fileRead, stage: "test")
        store.record(inc)
        XCTAssertEqual(store.incidents.count, 1)

        let cleared = store.clear()
        XCTAssertFalse(cleared, "clear() must return false when disk persistence fails")
        XCTAssertEqual(store.incidents.count, 1, "clear() must restore in-memory incidents when disk clear fails")
    }

    // MARK: - H10-34 & H10-35: Follow-up comment watermark & persisted pagination/state validation

    func testH10_34_And_H10_35_FollowUpWatermarkAndStateValidation() throws {
        let dir = try makeTempDir(label: "h10-34-35")
        var state = FeedbackFollowUpState()
        let incID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = Date(timeIntervalSince1970: 1_700_000_600)
        let issue = FeedbackIssue(number: 99, title: "Test", body: "Incident: \(incID.uuidString)", author: "tester", createdAt: t0)
        state.register(incident: incID, date: t0)
        try state.associate(incident: incID, candidates: [issue])
        state.advanceCommentScanWatermark(number: 99, maxDate: t1, maxID: 420)
        XCTAssertEqual(state.reports.first?.lastScannedCommentDate, t1)
        XCTAssertEqual(state.reports.first?.lastScannedCommentID, 420)
        XCTAssertEqual(state.reports.first?.effectiveLastReplyDate, t1)

        // H10-35: Invalid nextPage (Int.max) and duplicate matchedIssues numbers must be rejected on load.
        let baseData = try JSONEncoder().encode(state)
        let baseObj = try XCTUnwrap(JSONSerialization.jsonObject(with: baseData) as? [String: Any])
        var badObj = baseObj
        var badReports = try XCTUnwrap(badObj["reports"] as? [[String: Any]])
        badReports[0]["discoveryProgress"] = [
            "sinceISO": "2026-01-01T00:00:00Z",
            "nextPage": Int.max,
            "matchedIssues": []
        ]
        badObj["reports"] = badReports
        let badPageURL = dir.appendingPathComponent("bad-page.json")
        try JSONSerialization.data(withJSONObject: badObj).write(to: badPageURL)
        XCTAssertThrowsError(try FeedbackFollowUpState.load(from: badPageURL))

        let issueData = try JSONEncoder().encode(issue)
        let issueObj = try JSONSerialization.jsonObject(with: issueData)
        var dupObj = baseObj
        var dupReports = try XCTUnwrap(dupObj["reports"] as? [[String: Any]])
        dupReports[0]["discoveryProgress"] = [
            "sinceISO": "2026-01-01T00:00:00Z",
            "nextPage": 2,
            "matchedIssues": [issueObj, issueObj]
        ]
        dupObj["reports"] = dupReports
        let dupIssuesURL = dir.appendingPathComponent("dup-issues.json")
        try JSONSerialization.data(withJSONObject: dupObj).write(to: dupIssuesURL)
        XCTAssertThrowsError(try FeedbackFollowUpState.load(from: dupIssuesURL))
    }

    // MARK: - H10-43 & H10-53: Archived notes recovery & compact 640pt window geometry

    func testH10_43_And_H10_53_IncidentReportWindowRestoresArchivedNotesAndFitsCompactScreen() {
        let inc = ErrorFeedback.capture(.fileRead, stage: "test")
        let draft = IncidentDraft(inc)
        draft.notes = "New note"
        draft.archivedUnrelatedJobNotes = ["old-job-key": "Archived earlier troubleshooting notes"]

        let win = IncidentReportWindow(draft: draft)
        XCTAssertTrue(win.hasArchivedNotesRecoveryForTesting)
        win.clickRestoreArchivedNotesForTesting()
        XCTAssertEqual(win.notesTextForTesting, "Archived earlier troubleshooting notes")
        // Clicking restore again swaps back to the previously active note so neither is lost.
        XCTAssertTrue(win.hasArchivedNotesRecoveryForTesting)
        win.clickRestoreArchivedNotesForTesting()
        XCTAssertEqual(win.notesTextForTesting, "New note")

        // H10-53: Compact 640pt screen height fits both initialSize and minSize with visible chrome margin.
        let compact = IncidentReportWindow.fittedWindowGeometry(
            forVisibleFrame: NSRect(x: 0, y: 0, width: 1024, height: 640)
        )
        XCTAssertLessThanOrEqual(compact.initialSize.height, 640)
        XCTAssertLessThanOrEqual(compact.minSize.height, compact.initialSize.height)
        XCTAssertLessThanOrEqual(compact.initialSize.width, 1024)
    }

    // MARK: - H10-48: FeedbackReproduction.writeZIP honors beforeCommit arbiter

    func testH10_48_FeedbackReproductionWriteZIPHonorsBeforeCommitArbiter() throws {
        let dir = try makeTempDir(label: "h10-48")
        let dest = dir.appendingPathComponent("bundle.zip")
        let sentinel = Data("keep-existing".utf8)
        try sentinel.write(to: dest)

        let pkg = FeedbackReproduction.Package(
            entries: [FeedbackReproduction.Entry(name: "document.md", data: Data("# Test\n".utf8))],
            missing: []
        )
        XCTAssertThrowsError(try pkg.writeZIP(to: dest, beforeCommit: { false })) { err in
            XCTAssertTrue(err is CancellationError)
        }
        XCTAssertEqual(try Data(contentsOf: dest), sentinel, "Cancelled beforeCommit must leave existing destination untouched")
    }

    // MARK: - H10-52: PromotionClaimClient surfaces .unavailable distinctly from .disabled

    func testH10_52_PromotionClaimClientSurfacesUnavailableDistinctFromDisabled() throws {
        let code = String(repeating: "a", count: 64)
        let req = try XCTUnwrap(PromotionClaimRequest(url: URL(string: "markdownpreview://attribution?code=\(code)")!))
        let installID = UUID().uuidString.lowercased()

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R10PromotionURLProtocol.self]
        R10PromotionURLProtocol.reset()

        let client = PromotionClaimClient(
            configuration: config,
            installation: { nil },
            availabilityLookup: { .unavailable },
            authorizeResumeDetailed: { _, _ in .unavailable },
            clientVersion: "1.0.0"
        )
        let exp = expectation(description: "claim unavailable")
        var received: Result<PromotionClaimAcknowledgement, PromotionClaimError>?
        client.redeem(req, installationID: installID) { result in
            received = result
            exp.fulfill()
        }
        wait(for: [exp], timeout: 3.0)

        if case .failure(let err) = received {
            XCTAssertEqual(err, .unavailable)
        } else {
            XCTFail("Expected .unavailable error, got \(String(describing: received))")
        }
        XCTAssertEqual(R10PromotionURLProtocol.requestCount, 0, "Unavailable telemetry state must not transmit a network claim")
    }
}
