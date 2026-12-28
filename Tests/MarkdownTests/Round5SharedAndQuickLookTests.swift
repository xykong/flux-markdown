import AppKit
import Foundation
import WebKit
import XCTest

/// Comprehensive regression tests for Round 5 Codex Slice 2 & shared-core findings
/// (S5-01..S5-35, H5-01, H5-08..H5-13, H5-16, H5-22, H5-24, B5-35, B5-36).
final class Round5SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var tempDirs: [URL] = []
    private var isolatedDefaultsNames: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        // B8-19: Isolate ALL global providers including IncidentDraft.attachmentDirectoryOverride.
        isolation = try TestEnvironmentIsolationGuard(label: "r5-shared")
    }

    override func tearDown() {
        ErrorFeedback.clearHistory()
        isolation?.tearDown()
        isolation = nil
        for name in isolatedDefaultsNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        isolatedDefaultsNames.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    /// Bounded synchronous waiter that stops immediately at deadline without leaving
    /// self-rescheduling closures running past test teardown (B8-21).
    private func waitUntil(timeout: TimeInterval = 5.0, pollInterval: TimeInterval = 0.02, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(pollInterval))
        }
        return condition()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r5-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedPreferences(_ prefix: String) throws -> (pref: AppearancePreference, storeURL: URL, defaults: UserDefaults) {
        let dir = try makeTempDir(prefix)
        let plist = dir.appendingPathComponent("shared-preferences.plist")
        let suiteName = "com.xykong.Markdown.test.\(prefix).\(UUID().uuidString)"
        isolatedDefaultsNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        return (pref, plist, defaults)
    }

    private func installIsolatedQuickLookProviders(_ pref: AppearancePreference) {
        NativeMagnifyingWebView.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
        ErrorFeedback.preferenceProvider = { pref }
    }

    // MARK: - S5-01 / H5-01: ReadingSnapshot accepts `mode` (`preview` / `source`) and preserves backward compatibility

    func testS5_01_ReadingSnapshotAcceptsModeFieldAndRoundTrips() throws {
        let previewPayload: [String: Any] = [
            "id": "heading-1",
            "hash": "abc123",
            "index": 4,
            "top": 12.5,
            "scrollY": 420.0,
            "zoom": 1.25,
            "mode": "preview"
        ]
        let previewSnap = try XCTUnwrap(ReadingSnapshot(body: previewPayload))
        XCTAssertEqual(previewSnap.mode, .preview)
        XCTAssertEqual(previewSnap.object["mode"] as? String, "preview")

        let sourcePayload: [String: Any] = [
            "id": "",
            "hash": "",
            "index": 0,
            "top": 0.0,
            "scrollY": 880.0,
            "zoom": 1.0,
            "sourceLine": 42,
            "mode": "source"
        ]
        let sourceSnap = try XCTUnwrap(ReadingSnapshot(body: sourcePayload))
        XCTAssertEqual(sourceSnap.mode, .source)
        XCTAssertEqual(sourceSnap.sourceLine, 42)
        XCTAssertEqual(sourceSnap.object["mode"] as? String, "source")

        // Legacy payload without `mode` still decodes cleanly.
        let legacyPayload: [String: Any] = [
            "id": "old",
            "hash": "def456",
            "index": 1,
            "top": 0.0,
            "scrollY": 100.0,
            "zoom": 1.0
        ]
        let legacySnap = try XCTUnwrap(ReadingSnapshot(body: legacyPayload))
        XCTAssertNil(legacySnap.mode)
        XCTAssertNil(legacySnap.object["mode"])

        // Invalid `mode` value or extra unknown keys are still rejected.
        var badMode = previewPayload
        badMode["mode"] = "split"
        XCTAssertNil(ReadingSnapshot(body: badMode))
        var extraKey = previewPayload
        extraKey["unexpected"] = true
        XCTAssertNil(ReadingSnapshot(body: extraKey))

        // Persist and reload from an isolated ReadingJourneyStore.
        let suiteName = "com.xykong.Markdown.test.r5-journey.\(UUID().uuidString)"
        isolatedDefaultsNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        let store1 = ReadingJourneyStore(defaults: defaults)
        let dir = try makeTempDir("reading-mode")
        let doc = dir.appendingPathComponent("note.md")
        try "# Note\n".write(to: doc, atomically: true, encoding: .utf8)
        store1.jump(in: doc, from: previewSnap, to: sourceSnap)

        let store2 = ReadingJourneyStore(defaults: defaults)
        let restored = try XCTUnwrap(store2.state(for: doc))
        XCTAssertEqual(restored.mode, .source)
        XCTAssertEqual(restored.sourceLine, 42)
    }

    // MARK: - S5-02 & S5-06 & S5-08: Same-file reload keeps copy generation until commit, picks up fresh theme after analysis, and detects NFC vs NFD

    func testS5_02_S5_06_S5_08_QuickLookReloadCopyGenerationFreshThemeAndNormalization() throws {
        let (pref, _, _) = try makeIsolatedPreferences("ql-reload-sync")
        pref.currentMode = .light
        installIsolatedQuickLookProviders(pref)

        let dir = try makeTempDir("ql-reload")
        let file = dir.appendingPathComponent("doc.md")
        try "![x][\u{00E9}]\n\n[\u{00E9}]: one.png\n[e\u{0301}]: two.png\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = PreviewViewController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        let prepExp = expectation(description: "initial prepare")
        var renderedScripts: [String] = []
        var pendingRenderCallback: ((Result<Any, Error>) -> Void)?
        vc.asyncScriptRunnerForTesting = { script, completion in
            renderedScripts.append(script)
            if renderedScripts.count == 1 {
                completion(.success(["result": [:], "status": ["status": "completed"]]))
            } else {
                // Hold the 2nd (same-document reload) render open so we can verify activeCopyGeneration stays on old DOM!
                pendingRenderCallback = completion
            }
        }
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5)

        // Wait for initial render to commit.
        let initialCommittedExp = expectation(description: "initial render committed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { initialCommittedExp.fulfill() }
        wait(for: [initialCommittedExp], timeout: 2)
        XCTAssertEqual(renderedScripts.count, 1)
        let initialCopyGen = vc.activeCopyGenerationForTesting
        XCTAssertFalse(initialCopyGen.isEmpty)

        // Switch theme to dark DURING async image analysis of the second render (S5-06)!
        let analysisEntered = expectation(description: "entered image analysis")
        let themeSwitched = DispatchSemaphore(value: 0)
        vc.beforeImageAnalysisCompleteForTesting = {
            analysisEntered.fulfill()
            _ = themeSwitched.wait(timeout: .now() + 3)
        }

        // Rewrite file changing ONLY NFC é -> NFD e\u{0301} (same canonical Swift String, different UTF-8 bytes, S5-08)!
        Thread.sleep(forTimeInterval: 0.02)
        try "![x][e\u{0301}]\n\n[\u{00E9}]: one.png\n[e\u{0301}]: two.png\n".write(to: file, atomically: true, encoding: .utf8)
        let reloadDone = expectation(description: "reload completed")
        var reloadOutcome: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome in
            reloadOutcome = outcome
            reloadDone.fulfill()
        }

        wait(for: [analysisEntered], timeout: 5)
        // Toggle Quick Look theme to dark while image analysis is paused!
        vc.toggleThemeForTesting() // light -> dark
        XCTAssertEqual(vc.effectiveAppearanceModeForTesting, .dark)
        themeSwitched.signal()

        // Wait for JS submission of the 2nd render (held open in pendingRenderCallback).
        let submitted = waitUntil(timeout: 5.0) { renderedScripts.count >= 2 }
        XCTAssertTrue(submitted, "Timed out waiting for second render submission")
        guard renderedScripts.count >= 2 else {
            return XCTFail("Expected at least 2 rendered scripts, got \(renderedScripts.count)")
        }

        // S5-06: Submitted renderMarkdown options must carry `"theme":"dark"` (not stale `"light"`).
        XCTAssertTrue(renderedScripts[1].contains("\"theme\":\"dark\""), "Fresh dark theme must win after async analysis")
        // S5-02 & S2-05: While same-document reload has NOT committed DOM yet, BOTH activeCopyGeneration
        // and currentFeedbackScope stay on the previous displayed DOM so existing feedback & copy buttons still work!
        XCTAssertEqual(vc.activeCopyGenerationForTesting, initialCopyGen)
        XCTAssertEqual(vc.currentFeedbackScopeForTesting, initialCopyGen)

        // Commit the 2nd render -> BOTH activeCopyGeneration and feedback scope advance atomically to the staged new scope!
        pendingRenderCallback?(.success(["result": [:], "status": ["status": "completed"]]))
        wait(for: [reloadDone], timeout: 5)
        XCTAssertEqual(reloadOutcome, .succeeded)
        XCTAssertNotEqual(vc.currentFeedbackScopeForTesting, initialCopyGen, "Same-doc NFC->NFD commit rotated staged feedback scope")
        XCTAssertEqual(vc.activeCopyGenerationForTesting, vc.currentFeedbackScopeForTesting)
    }

    // MARK: - S5-04: Navigation stall before didFinish triggers deadline and lets manual reload rebuild WebView

    func testS5_04_StalledNavigationBeforeDidFinishTimesOutAndAllowsManualRebuild() throws {
        let (pref, _, _) = try makeIsolatedPreferences("ql-stall")
        installIsolatedQuickLookProviders(pref)

        let dir = try makeTempDir("ql-stall")
        let file = dir.appendingPathComponent("stall.md")
        try "# Stall\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = PreviewViewController()
        vc.handshakeTimeoutIntervalForTesting = 0.05
        _ = vc.view
        let initialEpoch = vc.currentWebViewEpochForTesting
        let wv = try XCTUnwrap(vc.webView)

        // Stop the real local renderer load and simulate WebKit calling ONLY didStartProvisionalNavigation
        // and stalling forever before didFinish or rendererReady.
        wv.stopLoading()
        vc.webView(wv, didStartProvisionalNavigation: nil)

        let timedOut = expectation(description: "stalled navigation timed out")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { timedOut.fulfill() }
        wait(for: [timedOut], timeout: 2)

        XCTAssertTrue(vc.isRendererReloadNeededForTesting, "Stall before didFinish must mark rendererNeedsReload")
        XCTAssertTrue(vc.view.subviews.contains { ($0 as? IncidentNotice)?.failureKind == .renderer })

        // Bind file (rebuilds stalled WebView -> epoch advances), stall it again, then verify manual Cmd-R rebuilds it!
        let prep = expectation(description: "prep")
        vc.preparePreviewOfFile(at: file) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5)
        let epochAfterPrep = vc.currentWebViewEpochForTesting
        XCTAssertGreaterThan(epochAfterPrep, initialEpoch)
        let wv2 = try XCTUnwrap(vc.webView)
        wv2.stopLoading()
        vc.webView(wv2, didStartProvisionalNavigation: nil)
        let timedOut2 = expectation(description: "second stall timed out")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { timedOut2.fulfill() }
        wait(for: [timedOut2], timeout: 2)
        XCTAssertTrue(vc.isRendererReloadNeededForTesting)

        vc.triggerManualReloadForTesting()
        XCTAssertGreaterThan(vc.currentWebViewEpochForTesting, epochAfterPrep, "Manual Cmd-R must rebuild stalled WebView")
    }

    // MARK: - S5-07 & S5-11 & S5-14 & S5-15 & S5-32: Zoom rebuild, early Follow fail, monitor reinstall, manual reload failure

    func testS5_07_S5_11_S5_14_S5_15_QuickLookLifecycleHardening() throws {
        let (pref, plist, _) = try makeIsolatedPreferences("ql-life")
        pref.zoomLevel = 1.5
        installIsolatedQuickLookProviders(pref)

        let dir = try makeTempDir("ql-life")
        let missing = dir.appendingPathComponent("missing.md")

        let vc = PreviewViewController()
        _ = vc.view

        // S5-14: viewWillDisappear removes key monitor; viewWillAppear reinstalls it idempotently.
        XCTAssertTrue(vc.hasKeyDownMonitorForTesting)
        vc.viewWillDisappear()
        XCTAssertFalse(vc.hasKeyDownMonitorForTesting)
        vc.viewWillAppear()
        XCTAssertTrue(vc.hasKeyDownMonitorForTesting)

        // S5-11: Turning Follow on during an initial prepare that fails on file read stops Follow cleanly.
        let failPrep = expectation(description: "missing file prepare")
        vc.preparePreviewOfFile(at: missing) { _ in failPrep.fulfill() }
        vc.startFollowingForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting)
        wait(for: [failPrep], timeout: 5)
        XCTAssertFalse(vc.isFollowEnabledForTesting, "Failed initial file read must stop queued Follow")

        // S5-15: Auto-poll failure sets suspended=true; explicit manual reload STILL surfaces actionable notice!
        var follow = QuickLookFollowState()
        XCTAssertTrue(follow.failedAttempt(manual: false))
        XCTAssertFalse(follow.failedAttempt(manual: false), "Duplicate auto-poll failure remains deduplicated")
        XCTAssertTrue(follow.failedAttempt(manual: true), "Explicit manual reload must surface failure even when suspended")

        // S5-07: Zoom preserved across WebContent termination + manual rebuild.
        let validFile = dir.appendingPathComponent("ok.md")
        try "# OK\n".write(to: validFile, atomically: true, encoding: .utf8)
        let okPrep = expectation(description: "ok prepare")
        vc.preparePreviewOfFile(at: validFile) { _ in okPrep.fulfill() }
        wait(for: [okPrep], timeout: 5)
        vc.simulateRendererReadyForTesting()
        vc.webView?.adoptReadingZoom(1.6)
        vc.webViewWebContentProcessDidTerminate(try XCTUnwrap(vc.webView))
        vc.triggerManualReloadForTesting()
        XCTAssertEqual(Double(vc.pendingZoomAfterHandshakeForTesting ?? 0), 1.6, accuracy: 0.001)
        XCTAssertEqual(Double(vc.webView?.readingZoom ?? 0), 1.6, accuracy: 0.001)

        // S5-32 & Q23-05: Explicit manual reload refreshes shared preferences asynchronously off-main
        // without blocking UI or losing sessionThemeOverride.
        let externalStore = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        externalStore.set("dark", forKey: "preferredAppearanceMode")
        XCTAssertTrue(externalStore.synchronize())
        vc.triggerManualReloadForTesting()
        let prefDeadline = Date(timeIntervalSinceNow: 2.0)
        while Date() < prefDeadline && vc.effectiveAppearanceModeForTesting != .dark {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertEqual(vc.effectiveAppearanceModeForTesting, .dark)
    }

    // MARK: - S5-09 & S5-10: Bare CR line endings and backtick-fence info string validation

    func testS5_09_S5_10_BareCRAndBacktickFenceInfoValidation() throws {
        let dir = try makeTempDir("tail-cr-fence")

        // S5-09: `A\r\rB\r\rC\r` (8 bytes), tail window 7 bytes (cut=1) -> safe start at byte 3 (`B\r\rC\r`), line 2!
        let crFile = dir.appendingPathComponent("bare-cr.md")
        try Data("A\r\rB\r\rC\r".utf8).write(to: crFile)
        let crSnap = try PreviewFileReader.readTail(crFile, window: 7)
        XCTAssertEqual(crSnap.startByte, 3)
        XCTAssertEqual(crSnap.startLine, 2)
        XCTAssertEqual(crSnap.content, "B\r\rC\r")

        // S5-09: UTF-16LE bare CR produces matching line count and safe window start.
        let utf16File = dir.appendingPathComponent("bare-cr-utf16.md")
        var utf16Data = Data([0xFF, 0xFE]) // UTF-16LE BOM
        for scalar in "A\r\rB\r\rC\r".utf16 {
            utf16Data.append(UInt8(scalar & 0xFF))
            utf16Data.append(UInt8(scalar >> 8))
        }
        try utf16Data.write(to: utf16File)
        let utf16Snap = try PreviewFileReader.readTail(utf16File, window: 14) // BOM(2) + 8*2 = 18; cut=4
        XCTAssertEqual(utf16Snap.startLine, 2)
        XCTAssertEqual(utf16Snap.content, "B\r\rC\r")

        // S5-09: Bare CR fence masking and feedback line slicing.
        let crFenceMd = "~~~md\rexample\r~~~\r\r![lake](lake.png)"
        let crDest = MarkdownImageDataCollector.extractDocumentImageDestinations(in: crFenceMd)
        XCTAssertEqual(crDest, ["lake.png"])

        let crCtx = FeedbackMaterialContext.captured(document: "line1\rline2\rline3", url: crFile, first: 2, last: 2)
        XCTAssertEqual(crCtx.sample, "line2")

        // S5-10: Backtick fence with backtick in info string (` ```a`b `) is NOT a fence opener!
        let fenceMd = "```a`b\n\nalpha\n\n```\nignored\n\ninside\n```\n\nOK\n"
        let fenceFile = dir.appendingPathComponent("fence-info.md")
        try Data(fenceMd.utf8).write(to: fenceFile)
        let fenceSnap = try PreviewFileReader.readTail(fenceFile, window: 24)
        XCTAssertEqual(fenceSnap.startByte, 40)
        XCTAssertEqual(fenceSnap.content, "OK\n")
    }

    // MARK: - S5-16: LocalSchemeHandler re-entrant invalidateResources during didReceive(response)

    private final class ReentrantSchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        var onResponse: (() -> Void)?
        var responseCount = 0
        var dataCount = 0
        var finishCount = 0
        var failureCount = 0
        init(url: URL) { self.request = URLRequest(url: url) }
        func didReceive(_ response: URLResponse) { responseCount += 1; onResponse?() }
        func didReceive(_ data: Data) { dataCount += 1 }
        func didFinish() { finishCount += 1 }
        func didFailWithError(_ error: Error) { failureCount += 1 }
    }

    func testS5_16_LocalSchemeHandlerReentrantInvalidateCancelsDeliveringWaitersOnce() throws {
        let dir = try makeTempDir("scheme-reentrant")
        let img = dir.appendingPathComponent("pic.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]).write(to: img)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = dir
        handler.allowedFileURLs = [img]

        let reqURL = URL(string: "local-md://\(img.path)")!
        let task1 = ReentrantSchemeTask(url: reqURL)
        let task2 = ReentrantSchemeTask(url: reqURL)
        task1.onResponse = {
            // Re-entrantly invalidate resources inside task1's didReceive(response)!
            handler.invalidateResources()
        }

        let dummyWebView = WKWebView(frame: .zero)
        handler.webView(dummyWebView, start: task1)
        handler.webView(dummyWebView, start: task2)
        handler.waitForResourceQueueForTesting()

        let drained = expectation(description: "main queue delivery finished")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)

        XCTAssertEqual(task1.responseCount, 1)
        XCTAssertEqual(task1.dataCount, 0, "No data after re-entrant invalidation")
        XCTAssertEqual(task1.finishCount, 0, "No finish after re-entrant invalidation")
        XCTAssertEqual(task1.failureCount, 1, "Delivering waiter must receive exactly one cancellation error")
        XCTAssertEqual(task2.responseCount, 0, "Pending sibling waiter must not start response after invalidation")
        XCTAssertEqual(task2.failureCount, 1, "Pending sibling waiter must receive exactly one cancellation error")
        XCTAssertEqual(handler.activeTaskCountForTesting, 0, "activeTasks must have zero leaks")
    }

    // MARK: - S5-17..S5-21: Markdown image parsing parity & FeedbackReproduction query/fragment matching

    func testS5_17_to_S5_21_MarkdownImageParsingAndReproductionSuffixes() throws {
        // S5-17: Setext underline and thematic break end preceding paragraph so next line defines reference.
        let setext = "Title\n=====\n[photo]: lake.png\n\n![lake][photo]"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: setext), ["lake.png"])

        let thematic = "A\n\n***\n[photo]: lake.png\n\n![lake][photo]"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: thematic), ["lake.png"])

        let thematicSpaced = "A\n\n* * *\n[photo]: lake.png\n\n![lake][photo]"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: thematicSpaced), ["lake.png"])

        // Negative control: paragraph continuation still cannot start a definition.
        let paraCont = "Normal line\n[photo]: lake.png\n\n![lake][photo]"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: paraCont), [])

        // S5-18: Long alt (> 1024 chars) with short explicit label + unclosed 2nd bracket shortcut fallback.
        let longAlt = String(repeating: "a", count: 1025)
        let explicitLongAlt = "![\(longAlt)][pic]\n\n[pic]: lake.png"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: explicitLongAlt), ["lake.png"])

        let unclosedSecond = "![lake][unfinished\n\n[lake]: lake.png"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: unclosedSecond), ["lake.png"])

        // Negative control: closed undefined explicit label does NOT fall back to shortcut label.
        let definedMismatch = "![lake][other]\n\n[lake]: lake.png"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: definedMismatch), [])

        // S5-19: Inline code span on its own line in alt text & literal backticks in destination.
        let altCodeLine = "![red\n`cat`\nblue](lake.png)"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: altCodeLine), ["lake.png"])

        let backtickDest = "![x](sun`set`.png)"
        XCTAssertEqual(MarkdownImageDataCollector.extractDocumentImageDestinations(in: backtickDest), ["sun`set`.png"])

        // S5-20: Full HTML5 entity table parity (`&check;` -> U+2713, `&tilde;` -> U+02DC).
        let entityMd = "![a](ok&check;.png)\n![b](a&tilde;b.png)"
        let entityDests = MarkdownImageDataCollector.extractDocumentImageDestinations(in: entityMd)
        XCTAssertTrue(entityDests.contains("ok\u{2713}.png"), "Got: \(entityDests)")
        XCTAssertTrue(entityDests.contains("a\u{02DC}b.png"), "Got: \(entityDests)")

        // S5-21: FeedbackReproduction matches user-selected images referenced with ?query / #fragment.
        XCTAssertEqual(FeedbackReproduction.relativeName("lake.png?v=2"), "lake.png")
        XCTAssertEqual(FeedbackReproduction.relativeName("map.svg#detail"), "map.svg")

        let dir = try makeTempDir("repro-suffix")
        let mdURL = dir.appendingPathComponent("doc.md")
        let lakeURL = dir.appendingPathComponent("lake.png")
        let mapURL = dir.appendingPathComponent("map.svg")
        try Data([0x89, 0x50, 0x4E, 0x47, 1, 2]).write(to: lakeURL)
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8).write(to: mapURL)
        let source = "![a](lake.png?v=1)\n![b](lake.png?v=2)\n![c](map.svg#detail)\n"
        try source.write(to: mdURL, atomically: true, encoding: .utf8)

        let pkg = try FeedbackReproduction.prepare(
            source: source,
            mode: "document",
            diagnostics: "diag",
            incident: UUID(),
            originalURL: mdURL,
            resources: [lakeURL, mapURL]
        )
        XCTAssertTrue(pkg.missing.isEmpty, "Both lake.png and map.svg must match across query/fragment variants")
        let names = Set(pkg.entries.map(\.name))
        XCTAssertTrue(names.contains("lake.png"))
        XCTAssertTrue(names.contains("map.svg"))
    }

    // MARK: - S5-22, S5-23, S5-24, S5-25: Large-attribute HTML export, viewBox-less SVG rasterization, diagram engine attribution, .mmd line mapping

    func testS5_22_S5_23_S5_24_S5_25_ExportAndErrorLocationFixes() throws {
        // S5-22: `<img src="data:image/svg+xml,...(>72 KiB)..." srcset="__FLUX_IMG_...">` succeeds with NO 64 KiB cap!
        let dir = try makeTempDir("html-large-src")
        let pngURL = dir.appendingPathComponent("map.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 9, 8, 7, 6]).write(to: pngURL)
        let handler = LocalSchemeHandler()
        handler.baseDirectory = dir
        handler.allowedFileURLs = [pngURL]
        let snapshot = handler.currentAuthorizedResourcesSnapshot()

        let hugeDesc = String(repeating: "X", count: 70_000)
        let token = "__FLUX_IMG_0123456789abcdef_0__"
        let html = "<html><body><img src=\"data:image/svg+xml;charset=utf-8,%3Csvg%3E%3Cdesc%3E\(hugeDesc)%3C/desc%3E%3C/svg%3E\" srcset=\"\(token)\" alt=\"map\"></body></html>"
        let slot = ExportImageSlot(
            token: token,
            attribute: "srcset",
            required: true,
            candidates: [ExportImageCandidate(url: "local-md://\(pngURL.path)", descriptor: "2x", isLocal: true, fragment: nil)]
        )
        let assembled = HTMLExportAssembler.assemble(package: HTMLExportPackage(html: html, slots: [slot]), snapshot: snapshot)
        switch assembled {
        case .success(let output):
            XCTAssertTrue(output.contains("srcset=\"data:image/png;base64,"))
            XCTAssertFalse(output.contains(token))
        case .failure(let err):
            XCTFail("Expected success for >64 KiB preceding attribute, got \(err)")
        }

        // Security check preserved: token in prose outside tag is still rejected!
        let badHtml = "<html><body><p>\(token)</p></body></html>"
        if case .success = HTMLExportAssembler.assemble(package: HTMLExportPackage(html: badHtml, slots: [slot]), snapshot: snapshot) {
            XCTFail("Token outside permitted image attribute must be rejected")
        }

        // S5-23: Wide viewBox-less SVG synthesizes viewBox="0 0 4096 200" and scopes CSS to root `#flux-raster-root > svg`.
        let wideSVG = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4096\" height=\"200\"><rect x=\"3000\" y=\"0\" width=\"100\" height=\"200\" fill=\"green\"/></svg>"
        let raster = try XCTUnwrap(DiagramRasterizer.rasterizationHTML(for: wideSVG))
        XCTAssertEqual(raster.size, CGSize(width: 2048, height: 100))
        XCTAssertTrue(raster.html.contains("viewBox=\"0 0 4096 200\""))
        XCTAssertTrue(raster.html.contains("#flux-raster-root > svg{"))
        XCTAssertFalse(raster.html.contains("<style>svg{"))

        // Existing viewBox is preserved verbatim.
        let withVB = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"200\" height=\"100\" viewBox=\"10 20 200 100\"></svg>"
        let rasterVB = try XCTUnwrap(DiagramRasterizer.rasterizationHTML(for: withVB))
        XCTAssertTrue(rasterVB.html.contains("viewBox=\"10 20 200 100\""))

        // S5-24 / H5-22: Non-Mermaid diagram engine attribution.
        XCTAssertEqual(RendererExportPreparation.decode(["status": "diagram", "engine": "vega"]), .diagram(engine: .vega))
        XCTAssertEqual(DiagramBlockerEngine.failureKind(for: .vega), .vega)
        XCTAssertEqual(DiagramBlockerEngine.failureKind(for: nil), .diagram)
        var vegaIncident = ErrorIncident(kind: .exportPDF, source: .app)
        vegaIncident.renderingBlocker = .vega
        XCTAssertTrue(vegaIncident.isValid)
        XCTAssertTrue(vegaIncident.report.contains("Rendering blocker: vega"))
        var genericDiagramIncident = ErrorIncident(kind: .exportHTML, source: .app)
        genericDiagramIncident.renderingBlocker = .diagram
        XCTAssertTrue(genericDiagramIncident.isValid)
        XCTAssertTrue(genericDiagramIncident.report.contains("Rendering blocker: diagram"))

        // S5-25: Standalone `.mmd` virtual fence wrapper maps lines 1...3 back to line 1 of raw `.mmd`.
        let mmdURL = dir.appendingPathComponent("diagram.mmd")
        let mmdCtx = FeedbackMaterialContext.captured(
            document: "invalid",
            url: mmdURL,
            first: 1,
            last: 3,
            startLineOffset: 0,
            virtualWrapperLeadingLines: 1,
            virtualWrapperTrailingLines: 1
        )
        XCTAssertEqual(mmdCtx.sample, "invalid")
    }

    // MARK: - S5-26..S5-31, H5-08..H5-13, H5-16, H5-24, S5-33, B5-35: Feedback window, threads, history snapshot, diagnostics

    func testS5_26_to_S5_33_And_H5_08_to_H5_13_FeedbackAndDiagnosticsFixes() throws {
        let dir = try makeTempDir("feedback-r5")
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("uploads", isDirectory: true)
        let (pref, _, _) = try makeIsolatedPreferences("diag-r5")
        pref.uiLanguage = "fr"
        pref.finderPaneFontSize = 18
        ErrorFeedback.preferenceProvider = { pref }

        // B5-35: ErrorFeedback.capture uses injected preferenceProvider BEFORE DiagnosticEnvironment.current.
        let captured = ErrorFeedback.capture(.renderer)
        XCTAssertEqual(captured.environment["languagePreference"], "fr")

        // S5-33: DiagnosticSettings rejects out-of-range finderPaneFontSize=30 matching AppearancePreference.finderPaneFontSizeRange (9...24).
        let sanitizedOut = DiagnosticSettings.sanitize(["finderPaneFontSize": 30.0, "baseFontSize": 14.0])
        XCTAssertEqual(sanitizedOut["finderPaneFontSize"], "invalid")
        XCTAssertEqual(sanitizedOut["baseFontSize"], "14")
        let overrideIncident = ErrorFeedback.capture(.renderer, settingsOverrides: ["preferredAppearanceMode": "dark"])
        XCTAssertEqual(overrideIncident.settings["preferredAppearanceMode"], "dark")

        // H5-13: SettingsHistoryStore.snapshot() does not flush to disk or break pending slider coalescing.
        let historyFile = dir.appendingPathComponent("settings-history.json")
        let history = SettingsHistoryStore(fileURL: historyFile)
        history.record(key: "baseFontSize", oldValue: 14.0, newValue: 15.0, source: .settings)
        _ = history.snapshot()
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyFile.path), "snapshot() must not force synchronous write")
        history.record(key: "baseFontSize", oldValue: 15.0, newValue: 17.0, source: .settings)
        let coalescedSnap = history.snapshot()
        XCTAssertEqual(coalescedSnap.events.count, 1, "Slider edits across snapshot() must still coalesce")
        XCTAssertEqual(coalescedSnap.events.first?.oldValue, "14")
        XCTAssertEqual(coalescedSnap.events.first?.newValue, "17")

        // S5-26 / H5-16: Draft without document defaults includeDocument = false; setting document material enables it.
        let noDocDraft = IncidentDraft(ErrorIncident(kind: .relaunch, source: .app, stage: "preference-save"))
        XCTAssertFalse(noDocDraft.includeDocument)
        let withDocDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        withDocDraft.materialContext = .captured(document: "# Hello", url: nil, first: nil, last: nil)
        XCTAssertTrue(withDocDraft.includeDocument)

        // H5-11: finalReportText preserves Incident ID and private attachment reference even when diagnostics excluded.
        let reportDraft = IncidentDraft(ErrorIncident(kind: .exportPDF, source: .app))
        reportDraft.includeDiagnostics = false
        reportDraft.includeDocument = true
        reportDraft.shareAttachment = false
        reportDraft.uploadedAttachmentReference = "FM-" + String(repeating: "a", count: 64)
        XCTAssertTrue(reportDraft.finalReportText.contains("Incident: \(reportDraft.incident.id.uuidString)"))
        XCTAssertTrue(reportDraft.finalReportText.contains("Attachment reference: FM-"))

        // S5-27 / H5-08 & H5-24: applyChosenDocument updates displayedMaterialRevision so first Continue proceeds,
        // and marks chosen document provenance as `selected-at-report-time`.
        let docA = dir.appendingPathComponent("a.md")
        try "# Doc A\n".write(to: docA, atomically: true, encoding: .utf8)
        let winDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        let win = IncidentReportWindow(draft: winDraft)
        var openedCount = 0
        win.openFeedback = { _ in openedCount += 1 }

        // Failed document selection -> first click on Continue Without Attachment proceeds immediately!
        win.applyChosenDocument(dir.appendingPathComponent("does-not-exist.md"))
        XCTAssertFalse(win.includeDocumentStateForTesting)
        win.clickSubmitForTesting()
        XCTAssertEqual(openedCount, 1, "First Continue click after failed file choice must proceed without rebuilding")

        // Valid document selection -> provenance is selected-at-report-time.
        win.applyChosenDocument(docA)
        XCTAssertEqual(win.draft.materialContext?.provenance, "selected-at-report-time")
        win.window?.close()

        // S5-29: Persisted `.uploading` job with no active task in this process displays as `.uncertain`.
        let inc29 = ErrorIncident(kind: .renderer, source: .app)
        let d29 = IncidentDraft(inc29)
        d29.materialContext = .captured(document: "# Crash\n", url: docA, first: nil, last: nil)
        let zip29 = try d29.prepareDocumentAttachment(in: dir.appendingPathComponent("zips", isDirectory: true))
        let job29 = try FeedbackAttachmentJob.prepare(d29, zip: zip29, expectedZipSHA256: d29.attachmentZipSHA256)
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: inc29.id, expectedKey: job29.key) { cur in
            cur.uploadState = .uploading
            return true
        }
        let reloaded29 = try FeedbackAttachmentJob.loadMetadata(inc29.id)
        XCTAssertEqual(reloaded29.effectiveUploadState, .uploading)
        XCTAssertEqual(reloaded29.displayUploadState, .uncertain, "Orphaned uploading job after restart must display as uncertain")
        XCTAssertEqual(reloaded29.statusLabelKey, "Upload unconfirmed")

        // S5-30: Closing a window whose draft was evicted past the 100-entry cache bound releases it from drafts.
        ErrorFeedback.clearHistory()
        let oldDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        ErrorFeedback.showDraft(oldDraft, bringForward: false)
        let oldWindow = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: oldDraft.incident.id))
        for _ in 0..<105 {
            let d = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
            ErrorFeedback.report(d, review: false, openURL: { _ in false }, collectSupplement: false, bringForward: false)
        }
        XCTAssertTrue(ErrorFeedback.hasCachedDraftForTesting(incidentID: oldDraft.incident.id), "Open window keeps draft alive")
        oldWindow.window?.close()
        XCTAssertFalse(ErrorFeedback.hasCachedDraftForTesting(incidentID: oldDraft.incident.id), "Closing evicted window must release draft")
    }

    // MARK: - S5-35: Overlapping telemetry sessions compute exact union regardless of close order

    func testS5_35_UsageTelemetryOverlappingSessionsUnionIsOrderIndependent() throws {
        let baseEpoch: Int64 = 1_800_000_000
        let t11 = Date(timeIntervalSince1970: TimeInterval(baseEpoch + 11))
        let t15 = Date(timeIntervalSince1970: TimeInterval(baseEpoch + 15))

        // Order 1: short session B ([10, 12) = 2s) flushes BEFORE long session A ([1, 16) = 15s).
        var stateBA = UsageTelemetryState()
        let bFirst = stateBA.consumeNewlyCoveredSeconds(
            source: "quicklook",
            spans: [.init(start: baseEpoch + 10, end: baseEpoch + 12)],
            at: t11
        )
        let aSecond = stateBA.consumeNewlyCoveredSeconds(
            source: "quicklook",
            spans: [.init(start: baseEpoch + 1, end: baseEpoch + 16)],
            at: t15
        )
        XCTAssertEqual(bFirst, 2)
        XCTAssertEqual(aSecond, 13)
        XCTAssertEqual(bFirst + aSecond, 15, "Short session flushing first must still yield 15s union")

        // Order 2: long session A ([1, 16) = 15s) flushes BEFORE short session B ([10, 12) = 2s).
        var stateAB = UsageTelemetryState()
        let aFirst = stateAB.consumeNewlyCoveredSeconds(
            source: "quicklook",
            spans: [.init(start: baseEpoch + 1, end: baseEpoch + 16)],
            at: t15
        )
        let bSecond = stateAB.consumeNewlyCoveredSeconds(
            source: "quicklook",
            spans: [.init(start: baseEpoch + 10, end: baseEpoch + 12)],
            at: t15
        )
        XCTAssertEqual(aFirst, 15)
        XCTAssertEqual(bSecond, 0)
        XCTAssertEqual(aFirst + bSecond, 15, "Long session flushing first must also yield 15s union")
    }

    // MARK: - S5-05, S5-31, H5-06, H5-09, H5-10, H5-12/S5-28: Notice stacking, document handoff failure, off-main-thread prepare, expectedKey delete

    func testS5_05_S5_31_H5_06_NoticeStackingAndDocumentHandoffFailure() throws {
        let dir = try makeTempDir("notice-stack")
        let doc = dir.appendingPathComponent("note.md")
        try "# Note\n".write(to: doc, atomically: true, encoding: .utf8)

        // H5-06: Mounting a transient `.link` notice hides (does not destroy) an unresolved `.reload` notice;
        // removing the `.link` notice automatically reveals the unresolved `.reload` notice!
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        var reloadDismissed = false
        let reloadNotice = IncidentNotice.attach(
            to: container,
            incident: ErrorIncident(kind: .reload, source: .app),
            recoveryTitle: "Try Again",
            recovery: {},
            onDismiss: { reloadDismissed = true }
        )
        let linkNotice = IncidentNotice.attach(
            to: container,
            incident: ErrorIncident(kind: .link, source: .app),
            recoveryTitle: "Copy Link",
            recovery: {}
        )
        XCTAssertFalse(reloadDismissed, "Mounting unrelated notice must not dismiss unresolved reload notice")
        XCTAssertTrue(reloadNotice.isHidden)
        XCTAssertFalse(linkNotice.isHidden)

        linkNotice.removeFromSuperview()
        XCTAssertFalse(reloadNotice.isHidden, "Dismissing transient notice must restore unresolved reload notice")

        // S5-31: Document handoff failure shows dedicated Reveal-in-Finder recovery rather than feedback-page fallback.
        let handoffHost = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let inc = ErrorIncident(kind: .renderer, source: .quicklook)
        let handoffNotice = IncidentNotice.attachDocumentHandoffFailure(to: handoffHost, incident: inc, fileURL: doc)
        let texts = handoffNotice.subviews.flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [] }
            .compactMap { ($0 as? NSTextField)?.stringValue }
            .joined(separator: " ")
        XCTAssertFalse(texts.contains("feedback page could not be opened"), "Document handoff failure must not claim feedback page failed")
    }

    private final class ImmediateFailURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        }
        override func stopLoading() {}
    }

    func testH5_09_H5_10_S5_28_OffMainThreadPrepareExpectedKeyDeleteAndFailureStatusSync() throws {
        let dir = try makeTempDir("win-upload-r5")
        let stagingDir = dir.appendingPathComponent("staging", isDirectory: true)
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("uploads", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = stagingDir
        let doc = dir.appendingPathComponent("doc.md")
        try "# Doc\n".write(to: doc, atomically: true, encoding: .utf8)

        let inc = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(inc)
        draft.materialContext = .captured(document: "# Doc\n", url: doc, first: nil, last: nil)

        let win = IncidentReportWindow(draft: draft)
        defer { win.window?.close() }
        // Wait for initial local ZIP preparation with bounded polling (B8-21).
        XCTAssertTrue(waitUntil(timeout: 5.0) { win.isRevealEnabledForTesting }, "Timed out waiting for initial ZIP preparation")
        let stagedZip = try XCTUnwrap(draft.attachmentURL)
        XCTAssertTrue(
            stagedZip.standardizedFileURL.path.hasPrefix(stagingDir.standardizedFileURL.path + "/"),
            "Prepared ZIP must stay strictly inside isolated staging directory"
        )

        // Inject failing attachment client & main-thread probe for FeedbackAttachmentJob.prepare!
        var prepareRanOnMainThread: Bool?
        win.onPrepareThreadForTesting = { onMain in prepareRanOnMainThread = onMain }
        let failConfig = URLSessionConfiguration.ephemeral
        failConfig.protocolClasses = [ImmediateFailURLProtocol.self]
        win.attachmentClient = {
            FeedbackAttachmentClient(configuration: failConfig)
        }

        win.clickSubmitForTesting()
        XCTAssertTrue(
            waitUntil(timeout: 10.0, pollInterval: 0.05) {
                win.statusTextForTesting.contains("failed") && win.isSubmitEnabledForTesting
            },
            "Timed out waiting for upload failure and attachmentInfo update"
        )

        // S5-28 / H5-12: FeedbackAttachmentJob.prepare ran OFF the main thread!
        XCTAssertEqual(prepareRanOnMainThread, false, "FeedbackAttachmentJob.prepare must run off the main thread")
        // H5-10: After upload fails to `.uncertain`, attachmentInfo no longer says "Uploading and verifying attachment…"!
        XCTAssertFalse(win.attachmentInfoTextForTesting.contains("Uploading and verifying"), "attachmentInfo must sync off Uploading after failure; got: \(win.attachmentInfoTextForTesting)")
        XCTAssertTrue(win.attachmentInfoTextForTesting.contains("unconfirmed"), "Expected uncertain status in attachmentInfo; got: \(win.attachmentInfoTextForTesting)")

        // H5-09: Simulate another process replacing the persisted job with a brand-new key B!
        let oldJob = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(inc.id))
        try FileManager.default.removeItem(at: oldJob.folder)
        let replacementDraft = IncidentDraft(inc)
        replacementDraft.materialContext = .captured(document: "# Replacement\n", url: doc, first: nil, last: nil)
        let replacementZip = try replacementDraft.prepareDocumentAttachment(in: dir.appendingPathComponent("zips2", isDirectory: true))
        let newJob = try FeedbackAttachmentJob.prepare(replacementDraft, zip: replacementZip, expectedZipSHA256: replacementDraft.attachmentZipSHA256)
        XCTAssertNotEqual(newJob.key, oldJob.key)

        // Old window's Delete click must pass oldJob.key and NOT delete newJob!
        win.clickDeleteForTesting()
        let deleteSettled = expectation(description: "stale delete settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { deleteSettled.fulfill() }
        wait(for: [deleteSettled], timeout: 5)

        let surviving = try FeedbackAttachmentJob.loadMetadataIfPresent(inc.id)
        XCTAssertEqual(surviving?.key, newJob.key, "Stale window Delete must NOT delete replacement job B")
        win.window?.close()
    }
}
