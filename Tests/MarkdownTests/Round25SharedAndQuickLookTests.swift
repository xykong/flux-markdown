import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

final class Round25SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r25-shared")
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        SafePasteboard.writerOverride = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        SafePasteboard.writerOverride = nil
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

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.tests.r25.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeIsolatedPreviewController(
        store: SharedPreferenceStore? = nil,
        defaults: UserDefaults? = nil
    ) -> PreviewViewController {
        let d = defaults ?? makeIsolatedDefaults()
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let shared = store ?? SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let prefs = AppearancePreference(sharedStore: shared, localStore: d, migrateFromAppGroup: false)
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        vc.eventMonitorInstaller = { _, _ in nil }
        vc.eventMonitorRemover = { _ in }
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.view.layoutSubtreeIfNeeded()
        vc.webView?.stopLoading()
        return vc
    }

    private func waitUntil(timeout: TimeInterval = 4.0, condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return condition()
    }

    private func findButton(in view: NSView, titleContains: String) -> NSButton? {
        if let b = view as? NSButton, b.title.contains(titleContains) { return b }
        for sub in view.subviews {
            if let found = findButton(in: sub, titleContains: titleContains) { return found }
        }
        return nil
    }

    private func collectTextFieldValues(in view: NSView) -> [String] {
        var result: [String] = []
        if let tf = view as? NSTextField { result.append(tf.stringValue) }
        for sub in view.subviews {
            result.append(contentsOf: collectTextFieldValues(in: sub))
        }
        return result
    }

    // MARK: - Q25-01 (P2): Follow tail window skips whitespace-only trailing blank-line suffix

    func testQ25_01_FollowTailTrailingBlankLinesPreservesLastVisibleLine() throws {
        // 1. UTF-8 LF: large file exceeding window ending with LAST\n\n\n
        let window = 4096
        let utf8LF = isolation.rootDirectory.appendingPathComponent("q25-01-lf.md")
        let prefixLF = String(repeating: "row\n", count: 1600) // 6400 bytes > 4096
        let fullLF = prefixLF + "LAST\n\n\n"
        try fullLF.write(to: utf8LF, atomically: true, encoding: .utf8)

        let snapLF = try PreviewFileReader.readTail(utf8LF, window: window)
        XCTAssertTrue(snapLF.content.contains("LAST"), "Tail window must not drop LAST in favor of trailing blank lines")
        XCTAssertLessThanOrEqual(snapLF.size - snapLF.startByte, UInt64(window))
        XCTAssertFalse(snapLF.prefixScanBounded)
        let prefixBytesLF = Data(fullLF.utf8.prefix(Int(snapLF.startByte)))
        let expectedLineLF = prefixBytesLF.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        XCTAssertEqual(snapLF.startLine, expectedLineLF)

        // 2. UTF-8 CRLF
        let utf8CRLF = isolation.rootDirectory.appendingPathComponent("q25-01-crlf.md")
        let prefixCRLF = String(repeating: "row\r\n", count: 1400) // 7000 bytes > 4096
        let fullCRLF = prefixCRLF + "LAST_CRLF\r\n\r\n\r\n"
        try fullCRLF.write(to: utf8CRLF, atomically: true, encoding: .utf8)

        let snapCRLF = try PreviewFileReader.readTail(utf8CRLF, window: window)
        XCTAssertTrue(snapCRLF.content.contains("LAST_CRLF"))
        XCTAssertLessThanOrEqual(snapCRLF.size - snapCRLF.startByte, UInt64(window))
        XCTAssertFalse(snapCRLF.prefixScanBounded)

        // 3. UTF-16LE with BOM
        let utf16URL = isolation.rootDirectory.appendingPathComponent("q25-01-utf16.md")
        let prefix16 = String(repeating: "row\n", count: 900) // 7200+ bytes > 4096
        let full16 = prefix16 + "LAST16\n\n\n"
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append(full16.data(using: .utf16LittleEndian)!)
        try utf16Data.write(to: utf16URL)

        let snap16 = try PreviewFileReader.readTail(utf16URL, window: window)
        XCTAssertTrue(snap16.content.contains("LAST16"))
        XCTAssertLessThanOrEqual(snap16.size - snap16.startByte, UInt64(window))
        XCTAssertFalse(snap16.prefixScanBounded)

        // 4. Blank line leading into a REAL final paragraph still prefers the blank-line boundary
        let paragraphURL = isolation.rootDirectory.appendingPathComponent("q25-01-para.md")
        let fullPara = String(repeating: "row\n", count: 1500) + "\nFINAL_PARAGRAPH_HEAD\nbody line"
        try fullPara.write(to: paragraphURL, atomically: true, encoding: .utf8)

        let snapPara = try PreviewFileReader.readTail(paragraphURL, window: window)
        XCTAssertTrue(snapPara.content.hasPrefix("FINAL_PARAGRAPH_HEAD\n"), "Blank line followed by visible paragraph must still start cleanly at that paragraph; got: \(snapPara.content.prefix(40))")
        XCTAssertLessThanOrEqual(snapPara.size - snapPara.startByte, UInt64(window))
    }

    // MARK: - Q25-02 (P2): Paused Follow appends preserve active feedback source & image authorizations until commit


    // MARK: - Q25-03 (P2): First render reconciles preference refresh completing mid-analysis

    @MainActor
    func testQ25_03_FirstRenderReconcilesCompletedPreferenceRefreshDuringAnalysis() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q25-03-prefs.plist")
        let initialPlist: [String: Any] = ["uiLanguage": "en", "enableMermaid": true]
        let initialData = try PropertyListSerialization.data(fromPropertyList: initialPlist, format: .binary, options: 0)
        try initialData.write(to: plistURL)

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        let prefs = AppearancePreference(sharedStore: store, localStore: makeIsolatedDefaults(), migrateFromAppGroup: false)

        let doc = isolation.rootDirectory.appendingPathComponent("q25-03.md")
        try "```mermaid\ngraph TD\nA-->B\n```\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController(store: store, defaults: makeIsolatedDefaults())
        vc.appearancePreferences = prefs
        defer { vc.viewWillDisappear() }
        vc.setPreviewModeForTesting(.expanded)
        vc.setWebViewLoadedForTesting(true)

        let analysisEntered = DispatchSemaphore(value: 0)
        let releaseAnalysis = DispatchSemaphore(value: 0)
        var blockedOnce = false
        vc.beforeImageAnalysisCompleteForTesting = {
            if !blockedOnce {
                blockedOnce = true
                analysisEntered.signal()
                _ = releaseAnalysis.wait(timeout: .now() + 3.0)
            }
        }

        var submittedScripts: [String] = []
        vc.asyncScriptRunnerForTesting = { script, done in
            submittedScripts.append(script)
            done(.success(["status": ["status": "completed"]]))
        }

        // Simulate host app updating preferences on disk BEFORE previewing the new file in a warm
        // extension, while holding the extension's off-main preference read until image analysis begins.
        let updatedPlist: [String: Any] = ["uiLanguage": "fr", "enableMermaid": false]
        let updatedData = try PropertyListSerialization.data(fromPropertyList: updatedPlist, format: .binary, options: 0)
        try updatedData.write(to: plistURL, options: .atomic)

        let refreshRelease = DispatchSemaphore(value: 0)
        var refreshReadEnteredOnce = false
        let refreshEntered = DispatchSemaphore(value: 0)
        store.diskDataReaderForTesting = { url in
            if !refreshReadEnteredOnce {
                refreshReadEnteredOnce = true
                refreshEntered.signal()
                _ = refreshRelease.wait(timeout: .now() + 3.0)
            }
            return try Data(contentsOf: url)
        }

        let prepDone = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: doc) { err in
            XCTAssertNil(err)
            prepDone.fulfill()
        }
        wait(for: [prepDone], timeout: 3.0)
        XCTAssertEqual(analysisEntered.wait(timeout: .now() + 3.0), .success)
        XCTAssertEqual(refreshEntered.wait(timeout: .now() + 3.0), .success)

        // Let the preference refresh complete WHILE the first image analysis is still held.
        refreshRelease.signal()
        XCTAssertTrue(waitUntil { LocalizationManager.activeLanguage == "fr" })

        // Now release first image analysis.
        releaseAnalysis.signal()
        XCTAssertTrue(waitUntil {
            vc.lastSubmittedRenderingPreferencesForTesting?.uiLanguage == "fr"
                && vc.lastSubmittedRenderingPreferencesForTesting?.enableMermaid == false
        })
        XCTAssertLessThanOrEqual(submittedScripts.count, 2, "At most one corrective render should run")
        let lastScript = try XCTUnwrap(submittedScripts.last)
        XCTAssertTrue(lastScript.contains("\"uiLanguage\":\"fr\""))
        XCTAssertTrue(lastScript.contains("\"enableMermaid\":false"))
    }

    // MARK: - Q25-04 (P2): Copying diagram B while diagram A is retrying settles A as cancelled

    @MainActor
    func testQ25_04_DiagramCopyBSupersedingRetrySettlesACancelled() throws {
        let pb = makeDisposablePasteboard(prefix: "r25-q04")
        let service = DiagramExportService()
        var pendingRasterizations: [(Data) -> Void] = []
        service.rasterizeOverride = { _, done in
            pendingRasterizations.append { png in done(.success(png)) }
            return nil
        }
        let bridge = DiagramExportBridge(service: service, pasteboard: pb)
        bridge.openForReadingWithOutcome = { _, done in done(.failed) }
        var replies: [(id: String, gen: String, status: String)] = []
        bridge.replyObserver = { id, gen, status in
            replies.append((id, gen, status))
        }

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let doc = isolation.rootDirectory.appendingPathComponent("q25-04.md")
        try "# diagram\n".write(to: doc, atomically: true, encoding: .utf8)
        let gen = "gen-q25-04"
        let svgA = "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'></svg>"
        let svgB = "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='20'></svg>"

        // 1. Trigger Quick Look save ("png") on diagram A -> openApp fails -> native notice appears with "Copy PNG".
        bridge.handleRequest(
            DiagramExportRequest(id: "1", generation: gen, action: "png", svg: svgA),
            webView: webView,
            generation: gen,
            fileURL: doc,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertTrue(waitUntil { replies.contains { $0.id == "1" && $0.status == "failed" } })
        let notice = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.first)
        let copyPNGBtn = try XCTUnwrap(findButton(in: notice, titleContains: "Copy PNG"))

        // 2. Click Copy PNG on A's notice -> emits retrying and holds A in rasterizer.
        copyPNGBtn.performClick(nil)
        XCTAssertTrue(waitUntil { replies.contains { $0.id == "1" && $0.status == "retrying" } && pendingRasterizations.count == 1 })

        // 3. Copy diagram B while A is still rasterizing.
        bridge.handleRequest(
            DiagramExportRequest(id: "2", generation: gen, action: "copy", svg: svgB),
            webView: webView,
            generation: gen,
            fileURL: doc,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertTrue(waitUntil { pendingRasterizations.count == 2 })

        // Complete stale A first, then B.
        let pngA = Data([0x89, 0x50, 0x4E, 0x47, 0x0A, 0x0A])
        let pngB = Data([0x89, 0x50, 0x4E, 0x47, 0x0B, 0x0B])
        pendingRasterizations[0](pngA)
        pendingRasterizations[1](pngB)

        XCTAssertTrue(waitUntil {
            replies.contains { $0.id == "1" && $0.status == "cancelled" }
                && replies.contains { $0.id == "2" && $0.status == "copied" }
        })
        XCTAssertEqual(replies.filter { $0.id == "1" && $0.status == "cancelled" }.count, 1)
        XCTAssertEqual(pb.data(forType: .png), pngB, "Superseded A must never overwrite pasteboard with stale PNG")

        // 4. Subsequent click on A (new id "3") succeeds cleanly.
        bridge.handleRequest(
            DiagramExportRequest(id: "3", generation: gen, action: "copy", svg: svgA),
            webView: webView,
            generation: gen,
            fileURL: doc,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertTrue(waitUntil { pendingRasterizations.count == 3 })
        pendingRasterizations[2](pngA)
        XCTAssertTrue(waitUntil { replies.contains { $0.id == "3" && $0.status == "copied" } })
    }

    // MARK: - Q25-05 (P2): Native diagram copy & Quick Look openApp emit acknowledged promptly

    @MainActor
    func testQ25_05_DiagramCopyAndQuickLookOpenAppAcknowledgePromptly() throws {
        let pb = makeDisposablePasteboard(prefix: "r25-q05")
        let service = DiagramExportService()
        var finishRasterize: ((Data) -> Void)?
        service.rasterizeOverride = { _, done in
            finishRasterize = { png in done(.success(png)) }
            return nil
        }
        let bridge = DiagramExportBridge(service: service, pasteboard: pb)
        var finishOpen: ((SearchLaunchOutcome) -> Void)?
        bridge.openForReadingWithOutcome = { _, done in
            finishOpen = done
        }
        var replies: [(id: String, gen: String, status: String)] = []
        bridge.replyObserver = { id, gen, status in
            replies.append((id, gen, status))
        }

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let doc = isolation.rootDirectory.appendingPathComponent("q25-05.md")
        try "# diagram\n".write(to: doc, atomically: true, encoding: .utf8)
        let gen = "gen-q25-05"
        let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='12' height='12'></svg>"

        // 1. Copy acknowledges immediately before async rasterization completes.
        bridge.handleRequest(
            DiagramExportRequest(id: "10", generation: gen, action: "copy", svg: svg),
            webView: webView,
            generation: gen,
            fileURL: doc,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertTrue(waitUntil { replies.contains { $0.id == "10" && $0.status == "acknowledged" } && finishRasterize != nil })
        XCTAssertFalse(replies.contains { $0.id == "10" && $0.status == "copied" })
        finishRasterize?(Data([0x89, 0x50, 0x4E, 0x47]))
        XCTAssertTrue(waitUntil { replies.contains { $0.id == "10" && $0.status == "copied" } })
        XCTAssertEqual(replies.filter { $0.id == "10" && $0.status == "copied" }.count, 1)

        // 2. Quick Look openApp (save "png") acknowledges immediately before XPC launch settles.
        bridge.handleRequest(
            DiagramExportRequest(id: "11", generation: gen, action: "png", svg: svg),
            webView: webView,
            generation: gen,
            fileURL: doc,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertTrue(waitUntil { replies.contains { $0.id == "11" && $0.status == "acknowledged" } })
        XCTAssertFalse(replies.contains { $0.id == "11" && $0.status == "openApp" })
        finishOpen?(.confirmed)
        XCTAssertTrue(waitUntil { replies.contains { $0.id == "11" && $0.status == "openApp" } })
        XCTAssertEqual(replies.filter { $0.id == "11" && $0.status == "openApp" }.count, 1)
    }

    // MARK: - Q25-06 (P2): Cold Quick Look startup performs zero synchronous filesystem reads

    @MainActor
    func testQ25_06_ColdQuickLookStartupDoesZeroSyncFilesystemIO() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q25-06-prefs.plist")
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["uiLanguage": "de", "enableMermaid": false],
            format: .binary,
            options: 0
        )
        try plistData.write(to: plistURL)

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true, deferInitialDiskLoad: true)
        XCTAssertEqual(store.diskReloadCountForTesting, 0, "Cold deferred store must perform zero synchronous disk reads during init")

        let readEntered = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        store.diskDataReaderForTesting = { url in
            readEntered.signal()
            _ = releaseRead.wait(timeout: .now() + 3.0)
            return try Data(contentsOf: url)
        }

        let prefs = AppearancePreference(
            sharedStore: store,
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true
        )
        XCTAssertEqual(store.diskReloadCountForTesting, 0, "Cold extension AppearancePreference init must perform zero sync disk reads")

        let prevProvider = PreviewViewController.defaultAppearancePreferencesProvider
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        defer { PreviewViewController.defaultAppearancePreferencesProvider = prevProvider }

        let vc = PreviewViewController()
        defer { vc.viewWillDisappear() }
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        vc.eventMonitorInstaller = { _, _ in nil }
        vc.eventMonitorRemover = { _ in }
        XCTAssertEqual(store.diskReloadCountForTesting, 0, "PreviewViewController construction must remain non-blocking")
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.webView?.stopLoading()
        XCTAssertEqual(store.diskReloadCountForTesting, 0, "Loading view must also perform zero sync preference disk reads")

        let doc = isolation.rootDirectory.appendingPathComponent("q25-06.md")
        try "# Cold Start\n".write(to: doc, atomically: true, encoding: .utf8)
        vc.setPreviewModeForTesting(.expanded)
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }

        // preparePreviewOfFile proceeds and arms its read deadline while preference I/O is still blocked on the latch.
        let prepDone = expectation(description: "prepare while prefs blocked")
        vc.preparePreviewOfFile(at: doc) { err in
            XCTAssertNil(err)
            prepDone.fulfill()
        }
        wait(for: [prepDone], timeout: 3.0)
        XCTAssertEqual(readEntered.wait(timeout: .now() + 3.0), .success)

        // Release blocked preference read -> current document adopts loaded settings.
        releaseRead.signal()
        XCTAssertTrue(waitUntil {
            vc.lastSubmittedRenderingPreferencesForTesting?.uiLanguage == "de"
                && vc.lastSubmittedRenderingPreferencesForTesting?.enableMermaid == false
        })
    }

    // MARK: - Q25-07 (P2): Quick Look report window shows selectable finalReportText and never recommends hidden Save


    // MARK: - Q25-08 (P3): Rejected Follow tail update restores source line offset and unknown flag

    @MainActor
    func testQ25_08_RejectedTailUpdateRestoresSourceLineOffsetAndUnknownFlag() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q25-08.md")
        let initialTail = "tail line 101\ntail line 102\n"
        try initialTail.write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        defer { vc.viewWillDisappear() }
        vc.currentURL = doc
        vc.setPreviewModeForTesting(.expanded)
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(["active": true, "paused": false, "selected": false, "copying": false], nil)
            } else {
                done(nil, nil)
            }
        }

        // Commit initial nonzero-start tail snapshot (offset = 100, unknown = false).
        let rev1 = PreviewFileRevision.syntheticForTesting(size: 5000, modifiedSec: 100, inode: 77)
        let snap1 = PreviewFileReader.Snapshot(
            content: initialTail,
            isTruncated: true,
            revision: rev1,
            startByte: 2952,
            startLine: 100,
            prefixScanBounded: false,
            encoding: .utf8
        )
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in snap1 }
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil {
            vc.hasCommittedUsableRenderForTesting
                && !vc.hasActiveRenderOwnerForTesting
                && vc.windowStartLineForTesting == 100
                && !vc.windowStartLineUnknownForTesting
        })

        // Offer a newer tail snapshot with offset = 140 and unknown = true, then pause in renderer.
        let rev2 = PreviewFileRevision.syntheticForTesting(size: 6200, modifiedSec: 101, inode: 77)
        let snap2 = PreviewFileReader.Snapshot(
            content: "newer tail line 141\n",
            isTruncated: true,
            revision: rev2,
            startByte: 4152,
            startLine: 140,
            prefixScanBounded: true,
            encoding: .utf8
        )
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in snap2 }
        var didReturnPaused = false
        vc.asyncScriptRunnerForTesting = { _, done in
            didReturnPaused = true
            done(.success(["result": ["pausedWhileWaiting": true], "status": ["status": "completed"]]))
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { didReturnPaused && vc.isFollowPausedForTesting })

        // Both line offset and unknown flag must roll back to 100 / false.
        XCTAssertEqual(vc.windowStartLineForTesting, 100)
        XCTAssertFalse(vc.windowStartLineUnknownForTesting)
        XCTAssertEqual(vc.pendingMarkdownForTesting, initialTail)

        // Immediate Source submission must carry original text & line offset 100.
        var sourceScript: String?
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("renderSource") {
                sourceScript = script
                done(["status": "completed"], nil)
            } else {
                done(nil, nil)
            }
        }
        let sourceDone = expectation(description: "source render")
        vc.triggerSourceRenderForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            sourceDone.fulfill()
        }
        wait(for: [sourceDone], timeout: 3.0)
        let capturedSource = try XCTUnwrap(sourceScript)
        XCTAssertTrue(capturedSource.contains("tail line 101"))
        XCTAssertTrue(capturedSource.contains(", 100)") || capturedSource.contains("\"sourceLineOffset\":100") || capturedSource.contains("\"lineNumberOffset\":100") || capturedSource.contains("100"))
    }

    // MARK: - Q25-09 (P3): Paused Follow render restores visible reading-time tracking without double-counting views

    private final class OfflineTelemetryURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
        override func stopLoading() {}
    }

    @MainActor
    func testQ25_09_PausedFollowRenderRestoresUsageTelemetryReadingTime() throws {
        let telemetryDir = isolation.rootDirectory.appendingPathComponent("q25-09-telemetry")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineTelemetryURLProtocol.self]
        let telemetry = UsageTelemetry(directory: telemetryDir, configuration: config)
        let enabledExp = expectation(description: "enable telemetry")
        telemetry.setEnabledAsync(true) { ok in
            XCTAssertTrue(ok)
            enabledExp.fulfill()
        }
        wait(for: [enabledExp], timeout: 3.0)

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let doc = isolation.rootDirectory.appendingPathComponent("q25-09.md")
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let session = UsageTelemetrySession(source: "quicklook", telemetry: telemetry, clock: { t0.addingTimeInterval(5) })
        defer { session.stop() }
        session.attach(hostView, document: doc)
        session.setHostVisible(true)

        session.rendered(now: t0)
        XCTAssertTrue(waitUntil { telemetry.peekCachedSnapshot()?.disclosed == true })

        // Simulate automatic Follow render starting (`rendering()`) then aborting with `pausedWhileWaiting` (`restoreReadyForRetainedPage()`).
        session.rendering()
        session.restoreReadyForRetainedPage()

        // Visible ticks must accumulate reading seconds while keeping view count at 1.
        session.simulateTickForTesting(seconds: 1, now: t0.addingTimeInterval(1))
        session.simulateTickForTesting(seconds: 1, now: t0.addingTimeInterval(2))
        session.simulateTickForTesting(seconds: 1, now: t0.addingTimeInterval(3))

        // Hidden ticks must remain excluded.
        session.setHostVisible(false)
        session.simulateTickForTesting(seconds: 1, now: t0.addingTimeInterval(4))
        session.stop()
        telemetry.drainQueueForTesting()

        let countersURL = telemetryDir.appendingPathComponent("counters.json")
        let countersData = try Data(contentsOf: countersURL)
        let decodedState = try JSONDecoder().decode(UsageTelemetryState.self, from: countersData)
        let totalSeconds = decodedState.buckets.reduce(0) { $0 + $1.active_seconds }
        let totalViews = decodedState.buckets.reduce(0) { $0 + $1.documents_viewed }
        XCTAssertGreaterThanOrEqual(totalSeconds, 3, "Paused retained page must keep counting visible reading seconds")
        XCTAssertEqual(totalViews, 1, "Restoring readiness on retained page must not double-count views")
    }

    // MARK: - Q25-10 (P3): Changing attachment visibility during verify clears Preparing state


    // MARK: - Q25-11 (P3): Oversized Quick Look notes show size remedy without claiming browser failure


    // MARK: - Q25-12 (P3): Full reply-tracking directory allows retry for an existing incident

    func testQ25_12_FullReplyTrackingDirectoryAllowsRetryForExistingIncident() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q25-12-pending", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var seededIDs: [UUID] = []
        let now = Date()
        for _ in 0..<PendingDirectFeedbackRegistration.maxRetained {
            let id = UUID()
            seededIDs.append(id)
            let reg = PendingDirectFeedbackRegistration(incidentID: id, date: now, createdAt: now)
            try reg.persist(in: dir, now: now)
        }

        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".json") }
        XCTAssertEqual(filesBefore.count, PendingDirectFeedbackRegistration.maxRetained)

        // Retrying an existing incident at full capacity (50/50) must succeed without increasing file count.
        let existingID = seededIDs[0]
        let retryReg = PendingDirectFeedbackRegistration(incidentID: existingID, date: now, createdAt: now.addingTimeInterval(1))
        XCTAssertNoThrow(try retryReg.persist(in: dir, now: now.addingTimeInterval(1)))
        let filesAfterRetry = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".json") }
        XCTAssertEqual(filesAfterRetry.count, PendingDirectFeedbackRegistration.maxRetained)

        // A genuinely new 51st incident must still be rejected at cap 50.
        let brandNewReg = PendingDirectFeedbackRegistration(incidentID: UUID(), date: now, createdAt: now.addingTimeInterval(2))
        XCTAssertThrowsError(try brandNewReg.persist(in: dir, now: now.addingTimeInterval(2)))
    }

    // MARK: - Q25-13 (P3): Shortcut probe respects remaining node and depth budgets before materializing children

    func testQ25_13_ShortcutProbeRespectsRemainingNodeAndDepthBudget() {
        let maxNodes = 32
        let maxDepth = 2
        var materializedChildrenTotal = 0
        var depthCapInspects = 0

        let report = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: maxNodes,
            maxDepth: maxDepth,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            isFocusUnchanged: { true },
            inspectNode: { nodeID, budget in
                if nodeID == 0 {
                    // Simulate a Finder list exposing 10,000 children; adapter only materializes up to remainingChildCapacity.
                    let totalAvailable = 10_000
                    XCTAssertEqual(budget.remainingChildCapacity, maxNodes - 1)
                    XCTAssertFalse(budget.atDepthCap)
                    let fetched = (1...min(totalAvailable, budget.remainingChildCapacity)).map { $0 }
                    materializedChildrenTotal += fetched.count
                    return QuickLookShortcutProbeScanner.NodeResult(
                        role: "AXOutline",
                        identifier: "",
                        hasPressAction: false,
                        pid: 100,
                        children: fetched,
                        childrenTruncatedByNodeCap: totalAvailable > budget.remainingChildCapacity,
                        childrenTruncatedByDepthCap: false,
                        axErrorOccurred: false
                    )
                }
                if budget.atDepthCap {
                    depthCapInspects += 1
                    // At depth cap, adapter must not materialize child handles; just report depth truncation.
                    return QuickLookShortcutProbeScanner.NodeResult(
                        role: "AXRow",
                        identifier: "",
                        hasPressAction: false,
                        pid: 100,
                        children: [],
                        childrenTruncatedByNodeCap: false,
                        childrenTruncatedByDepthCap: true,
                        axErrorOccurred: false
                    )
                }
                // Depth 1 node exposes 1 child to reach depth cap (depth 2).
                let child = 100_000 + nodeID
                let count = min(1, budget.remainingChildCapacity)
                let children = count > 0 ? [child] : []
                materializedChildrenTotal += children.count
                return QuickLookShortcutProbeScanner.NodeResult(
                    role: "AXGroup",
                    identifier: "",
                    hasPressAction: false,
                    pid: 100,
                    children: children,
                    childrenTruncatedByNodeCap: 1 > budget.remainingChildCapacity,
                    childrenTruncatedByDepthCap: false,
                    axErrorOccurred: false
                )
            },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )

        XCTAssertLessThanOrEqual(materializedChildrenTotal, maxNodes - 1, "Must never materialize more children than remaining node budget")
        XCTAssertTrue(report.truncatedByNodeCap)
        XCTAssertEqual(report.status, "inconclusive-scan")
        XCTAssertEqual(depthCapInspects, 0, "Root filled node cap cleanly")

        // Separate depth-cap test verifying 0 child materialization at depth cap.
        var depthCapRequestedChildren = 0
        let depthReport = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 64,
            maxDepth: 1,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            isFocusUnchanged: { true },
            inspectNode: { nodeID, budget in
                if nodeID == 0 {
                    return QuickLookShortcutProbeScanner.NodeResult(
                        role: "AXGroup",
                        identifier: "",
                        hasPressAction: false,
                        pid: 100,
                        children: [1],
                        axErrorOccurred: false
                    )
                }
                XCTAssertTrue(budget.atDepthCap)
                if !budget.atDepthCap {
                    depthCapRequestedChildren += 100
                }
                return QuickLookShortcutProbeScanner.NodeResult(
                    role: "AXRow",
                    identifier: "",
                    hasPressAction: false,
                    pid: 100,
                    children: [],
                    childrenTruncatedByNodeCap: false,
                    childrenTruncatedByDepthCap: true,
                    axErrorOccurred: false
                )
            },
            authenticatePID: { _ in (true, "com.xykong.Markdown.QuickLook", true) }
        )
        XCTAssertEqual(depthCapRequestedChildren, 0)
        XCTAssertTrue(depthReport.truncatedByDepthCap)
        XCTAssertEqual(depthReport.status, "inconclusive-scan")
    }

    // MARK: - Q25-14 (P3): Visible usage disclosure refreshes localization in place across all 6 locales

    @MainActor
    func testQ25_14_VisibleUsageDisclosureRefreshesLocalizationAcrossSixLocales() throws {
        let telemetryDir = isolation.rootDirectory.appendingPathComponent("q25-14-telemetry")
        let telemetry = UsageTelemetry(directory: telemetryDir)
        let enabledExp = expectation(description: "enable telemetry")
        telemetry.setEnabledAsync(true) { ok in
            XCTAssertTrue(ok)
            enabledExp.fulfill()
        }
        wait(for: [enabledExp], timeout: 3.0)

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        let doc = isolation.rootDirectory.appendingPathComponent("q25-14.md")
        let session = UsageTelemetrySession(source: "quicklook", telemetry: telemetry)
        defer { session.stop() }
        session.attach(hostView, document: doc)
        session.setHostVisible(true)
        session.rendered()
        XCTAssertTrue(waitUntil { telemetry.peekCachedSnapshot()?.disclosed == true && !hostView.subviews.isEmpty })

        // Banner is mounted and installation is already marked disclosed.
        let banner = try XCTUnwrap(hostView.subviews.first)

        for lang in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
            LocalizationManager.apply(languageCode: lang)
            session.refreshLocalization()

            let expectedTurnOff = ErrorFeedback.text("Turn Off Usage Statistics")
            let expectedDismiss = ErrorFeedback.text("Dismiss")
            let expectedMessage = ErrorFeedback.text("Usage statistics are on: random installation identifier, app/system versions, CPU architecture, system timezone, daily reading time, view counts, and first-use measurement. No document names or contents. You can turn this off in Settings.")

            XCTAssertNotNil(findButton(in: banner, titleContains: expectedTurnOff), "Missing localized Turn Off button in \(lang)")
            XCTAssertNotNil(findButton(in: banner, titleContains: expectedDismiss), "Missing localized Dismiss button in \(lang)")
            XCTAssertTrue(collectTextFieldValues(in: banner).contains(expectedMessage), "Missing localized message in \(lang)")
            let expectedDir: NSUserInterfaceLayoutDirection = (lang == "ar") ? .rightToLeft : .leftToRight
            XCTAssertEqual(banner.userInterfaceLayoutDirection, expectedDir, "Wrong layout direction in \(lang)")
        }

        // Dismiss banner, then refresh localization again -> must NOT resurrect the dismissed banner.
        LocalizationManager.apply(languageCode: "en")
        session.refreshLocalization()
        let dismissBtn = try XCTUnwrap(findButton(in: banner, titleContains: ErrorFeedback.text("Dismiss")))
        dismissBtn.performClick(nil)
        XCTAssertTrue(hostView.subviews.isEmpty)

        LocalizationManager.apply(languageCode: "ar")
        session.refreshLocalization()
        XCTAssertTrue(hostView.subviews.isEmpty, "Refreshing localization must never resurrect a dismissed banner")
    }
}
