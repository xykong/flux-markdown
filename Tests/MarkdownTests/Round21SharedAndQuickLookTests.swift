import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R21AttachmentURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class Round21SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r21-shared")
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.window?.close()
        }
        openedWindows.removeAll()
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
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
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.markdownquicklook.r21.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedPreferences() -> AppearancePreference {
        let storeURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        return AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: storeURL, alwaysReload: false),
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
    }

    private func makeIsolatedController(preferences: AppearancePreference? = nil) -> PreviewViewController {
        let vc = PreviewViewController()
        vc.appearancePreferences = preferences ?? makeIsolatedPreferences()
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        vc.eventMonitorInstaller = { _, _ in nil }
        vc.eventMonitorRemover = { _ in }
        vc.view.frame = NSRect(x: 0, y: 0, width: 760, height: 520)
        _ = vc.view
        vc.webView?.stopLoading()
        return vc
    }

    private func makeRevision(inode: UInt64 = 42, size: UInt64, sec: Int) -> PreviewFileRevision {
        PreviewFileRevision.syntheticForTesting(size: size, modifiedSec: sec, inode: inode)
    }

    private func tinyPNGData() -> Data {
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")!
    }

    // MARK: - Q21-01: Stale session save must not restore a removed Issue link


    // MARK: - Q21-02: Follow must detect in-place rewrite even when file size increases

    func testQ21_02_ReadTailDetectsGrowingInPlaceRewriteWhileAllowingPureAppend() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q21-02", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Growing in-place rewrite between scan and final tail seek MUST be flagged as torn/replaced.
        let rewriteURL = dir.appendingPathComponent("rewrite.md")
        try "AB\n\n12345678".write(to: rewriteURL, atomically: false, encoding: .utf8)
        var didRewrite = false
        let rewriteSnap = try PreviewFileReader.readTail(
            rewriteURL,
            window: 8,
            beforeFinalTailSeekForTesting: {
                didRewrite = true
                // Overwrite same inode in-place with a 1-byte-longer single line!
                if let handle = try? FileHandle(forWritingTo: rewriteURL) {
                    defer { try? handle.close() }
                    try? handle.seek(toOffset: 0)
                    try? handle.write(contentsOf: Data("abcdefghijklm".utf8))
                }
            }
        )
        XCTAssertTrue(didRewrite)
        XCTAssertTrue(rewriteSnap.changedDuringRead, "Growing in-place rewrite must set changedDuringRead")
        XCTAssertTrue(rewriteSnap.tailTruncatedOrReplaced, "Growing in-place rewrite must set tailTruncatedOrReplaced so Follow resamples")
        XCTAssertNil(rewriteSnap.tailCheckpoint)

        // 2. Pure append control: bytes before and at the tail boundary stay identical while file grows -> accepted!
        let appendURL = dir.appendingPathComponent("append.md")
        try "AB\n\n12345678".write(to: appendURL, atomically: false, encoding: .utf8)
        let appendSnap = try PreviewFileReader.readTail(
            appendURL,
            window: 8,
            beforeFinalTailSeekForTesting: {
                if let handle = try? FileHandle(forWritingTo: appendURL) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: Data("XYZ".utf8))
                }
            }
        )
        XCTAssertFalse(appendSnap.changedDuringRead, "Genuine pure append must make forward progress")
        XCTAssertFalse(appendSnap.tailTruncatedOrReplaced)
        XCTAssertEqual(appendSnap.content, "12345678")
        XCTAssertEqual(appendSnap.startLine, 2)
        XCTAssertEqual(appendSnap.observedPostReadSize, 15)
    }

    // MARK: - Q21-03: Brief head-read contention must not immediately fail fresh Follow request

    func testQ21_03_BriefHeadReadContentionWaitsForSlotAndFollowStaysEnabled() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q21-03", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A v1\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let tracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 4, maxPerPathSlots: 1)
        let vc = makeIsolatedController()
        vc.physicalReloadTracker = tracker
        vc.setWebViewLoadedForTesting(true)
        vc.fileReadTimeoutIntervalForTesting = 2.0
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        let rev1 = makeRevision(inode: 501, size: 7, sec: 100)
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(content: "# A v1\n", isTruncated: false, revision: rev1)
        }

        let prep1 = expectation(description: "prepare A initial")
        vc.preparePreviewOfFile(at: fileA) { _ in prep1.fulfill() }
        wait(for: [prep1], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Start an ordinary head poll that blocks inside reloadFileReaderForTesting.
        let headEntered = DispatchSemaphore(value: 0)
        let headRelease = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var tailReadCount = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
            if !following {
                headEntered.signal()
                _ = headRelease.wait(timeout: .now() + 5.0)
                return nil
            }
            lock.lock(); tailReadCount += 1; lock.unlock()
            return PreviewFileReader.Snapshot(
                content: "# A tail\n",
                isTruncated: false,
                revision: self.makeRevision(inode: 501, size: 9, sec: 101)
            )
        }

        vc.triggerFollowPollTickForTesting()
        XCTAssertEqual(headEntered.wait(timeout: .now() + 3.0), .success)
        XCTAssertEqual(tracker.totalActiveCount, 1)

        // Reprepare A (advancing documentGeneration while old head poll still occupies physical slot).
        let prep2 = expectation(description: "reprepare A")
        vc.preparePreviewOfFile(at: fileA) { _ in prep2.fulfill() }
        wait(for: [prep2], timeout: 5.0)
        XCTAssertEqual(tracker.totalActiveCount, 1)

        // Enable Follow before old head poll releases: must wait boundedly, NOT fail immediately!
        vc.startFollowingForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting, "Follow must remain enabled while waiting for briefly contended slot")

        // Release old head poll well before deadline -> exactly ONE tail read runs and Follow stays enabled!
        headRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            lock.lock(); defer { lock.unlock() }
            return tailReadCount == 1 && vc.pendingMarkdownForTesting == "# A tail\n" && tracker.totalActiveCount == 0
        })
        XCTAssertTrue(vc.isFollowEnabledForTesting, "Follow must still be enabled after contended slot clears")
        let reloadNotices = vc.view.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .reload }
        XCTAssertTrue(reloadNotices.isEmpty, "No false ETIMEDOUT reload failure notice may appear")

        // Control: genuine timeout when slot stays permanently blocked turns Follow off cleanly.
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# A head\n",
                isTruncated: false,
                revision: self.makeRevision(inode: 501, size: 9, sec: 102)
            )
        }
        vc.userStopsFollowingForTesting() // turn off
        XCTAssertTrue(waitUntil(timeout: 3.0) { tracker.totalActiveCount == 0 && !vc.isFollowEnabledForTesting && vc.pendingMarkdownForTesting == "# A head\n" })

        vc.fileReadTimeoutIntervalForTesting = 0.08
        let blockEntered = DispatchSemaphore(value: 0)
        let blockRelease = DispatchSemaphore(value: 0)
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            blockEntered.signal()
            _ = blockRelease.wait(timeout: .now() + 5.0)
            return nil
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertEqual(blockEntered.wait(timeout: .now() + 3.0), .success)
        let prep3 = expectation(description: "reprepare A for timeout control")
        vc.preparePreviewOfFile(at: fileA) { _ in prep3.fulfill() }
        wait(for: [prep3], timeout: 5.0)
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !vc.isFollowEnabledForTesting }, "Genuine timeout must stop Follow")

        // Control: switching to B cancels waiter cleanly.
        let prepB = expectation(description: "prepare B")
        vc.preparePreviewOfFile(at: fileB) { _ in prepB.fulfill() }
        wait(for: [prepB], timeout: 5.0)
        blockRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { tracker.totalActiveCount == 0 })
        vc.viewWillDisappear()
    }

    // MARK: - Q21-04: Find must not launch host after initial size check times out

    func testQ21_04_FindDoesNotLaunchHostAfterPrepareTimeoutUntilValidSmallRefresh() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q21-04", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("oversized.md")
        try "# Small placeholder\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        vc.setWebViewLoadedForTesting(true)
        vc.fileReadTimeoutIntervalForTesting = 0.06
        let releaseSlowPrepare = DispatchSemaphore(value: 0)
        vc.prepareFileReaderForTesting = { _, _, _ in
            _ = releaseSlowPrepare.wait(timeout: .now() + 5.0)
            return PreviewFileReader.Snapshot(
                content: "# Never used\n",
                isTruncated: true,
                revision: self.makeRevision(inode: 601, size: UInt64(BoundedFileReader.documentLimit) + 1024, sec: 100)
            )
        }
        var searchLaunchCount = 0
        vc.searchDocumentOutcomeOpener = { _, cb in
            searchLaunchCount += 1
            cb(.confirmed)
        }

        let prepExp = expectation(description: "prepare times out")
        vc.preparePreviewOfFile(at: file) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)

        // Pressing Cmd+F after prepare timeout must NOT blindly launch host while the size check
        // remains unavailable/oversized (Q21-04 & Q32-04 bounded recheck on `.failed`)!
        vc.searchSizeRecheckForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        vc.triggerSearchRequestForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(searchLaunchCount, 0, "Find must not launch host after initial size check timed out")

        // After a successful small-file reload, Find MUST launch exactly once!
        vc.fileReadTimeoutIntervalForTesting = 2.0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Small\n",
                isTruncated: false,
                revision: self.makeRevision(inode: 601, size: 8, sec: 101)
            )
        }
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        let reloadDone = expectation(description: "small reload succeeds")
        vc.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            reloadDone.fulfill()
        }
        wait(for: [reloadDone], timeout: 5.0)

        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { searchLaunchCount == 1 }, "Find must launch once after valid small-file refresh")
        releaseSlowPrepare.signal()
        vc.viewWillDisappear()

        // Also verify direct .unknown size state runs bounded metadata recheck before launching.
        let unknownVC = makeIsolatedController()
        unknownVC.setWebViewLoadedForTesting(true)
        unknownVC.currentURL = file
        var unknownLaunches = 0
        unknownVC.searchDocumentOutcomeOpener = { _, cb in
            unknownLaunches += 1
            cb(.confirmed)
        }
        unknownVC.searchSizeRecheckForTesting = { _ in UInt64(BoundedFileReader.documentLimit) + 4096 }
        unknownVC.triggerSearchRequestForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(unknownLaunches, 0, "Unknown size recheck resolving oversized must block host launch")
        unknownVC.viewWillDisappear()
    }

    // MARK: - Q21-05: Image examples inside HTML attributes must not displace real images

    func testQ21_05_MarkdownImageExamplesInsideHTMLAttributesAreIgnored() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q21-05", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("doc.md")
        try tinyPNGData().write(to: dir.appendingPathComponent("example.png"))
        try tinyPNGData().write(to: dir.appendingPathComponent("real.png"))
        for i in 1...32 {
            try tinyPNGData().write(to: dir.appendingPathComponent("ex\(i).png"))
        }

        let simple = #"<span title="![demo](example.png)">tip</span> ![photo](real.png)"#
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: simple),
            ["real.png"],
            "Markdown image syntax inside HTML title attribute must be ignored"
        )

        // Under a 1-image budget, real.png must NOT be displaced by example.png.
        let oneLimit = MarkdownImageDataCollector.Limits(maxImageCount: 1, maxImageBytes: 2048, maxTotalBytes: 2048)
        let oneAnalysis = MarkdownImageDataCollector.analyze(from: mdURL, content: simple, limits: oneLimit, includeInlinePayload: true)
        XCTAssertEqual(oneAnalysis.authorizedResources.map { $0.canonicalURL.lastPathComponent }, ["real.png"])
        XCTAssertEqual(oneAnalysis.inlinePayload.assets.count, 1)

        // 32 title examples cannot crowd out real.png under the production 32-image budget.
        let thirtyTwoExamples = (1...32).map { "![d\($0)](ex\($0).png)" }.joined(separator: " ")
        let crowded = "<span title=\"\(thirtyTwoExamples)\">tip</span> ![photo](real.png)"
        let prodAnalysis = MarkdownImageDataCollector.analyze(from: mdURL, content: crowded, includeInlinePayload: true)
        XCTAssertEqual(prodAnalysis.authorizedResources.map { $0.canonicalURL.lastPathComponent }, ["real.png"])

        // Real HTML img src, srcset, SVG image, and Markdown between tags remain extracted.
        let realHTML = #"<img src="real.png" srcset="ex1.png 2x"><svg><image href="ex2.png"/></svg><div>![mid](ex3.png)</div>"#
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: realHTML),
            ["ex1.png", "ex2.png", "ex3.png", "real.png"]
        )
    }

    // MARK: - Q21-06: Image failure during transient notice must reveal recovery after dismissal

    func testQ21_06_ImageFailureQueuedDuringTransientNoticeAppearsUponDismissal() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q21-06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("doc.md")
        try "# Doc\n\n![Missing](missing.png)\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: mdURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting && vc.activeImageResourceGenerationForTesting > 0 })

        // Mount a transient link notice, then simulate a local image read failure while it's visible.
        vc.triggerLinkClickForTesting("./other.md")
        let linkNotice = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.first { $0.failureKind == .link })
        let activeGen = vc.activeImageResourceGenerationForTesting
        vc.simulateImageReadFailureForTesting(generation: activeGen)

        // While link notice is mounted, no image notice replaces it yet.
        XCTAssertTrue(vc.view.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .images }.isEmpty)

        // Dismiss the link notice -> queued image incident MUST appear immediately with recovery & report actions!
        linkNotice.removeFromSuperview()
        let imageNotices = vc.view.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .images }
        XCTAssertEqual(imageNotices.count, 1, "Dismissing the transient link notice must reveal the queued image failure notice")
        XCTAssertFalse(imageNotices[0].isHidden)

        // Switching to a new document retires any queued image incident cleanly.
        let mdURL2 = dir.appendingPathComponent("doc2.md")
        try "# Clean\n".write(to: mdURL2, atomically: true, encoding: .utf8)
        let prep2 = expectation(description: "prepare 2")
        vc.preparePreviewOfFile(at: mdURL2) { _ in prep2.fulfill() }
        wait(for: [prep2], timeout: 5.0)
        XCTAssertTrue(vc.view.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .images }.isEmpty)
        vc.viewWillDisappear()
    }

    // MARK: - Q21-07: Quick Look fallback window surfaces its own direct GitHub failures & timeouts


    // MARK: - Q21-08: Delayed Save Report must not overwrite a newer attachment deletion failure


    // MARK: - Q21-09: Shrinking a screen-filling non-fullscreen window saves the new size

    func testQ21_09_ShrinkingScreenFillingWindowPersistsNewSizeWhileExcludingFullscreenAndGrowToFill() throws {
        let prefs = makeIsolatedPreferences()
        prefs.quickLookSize = CGSize(width: 800, height: 600)
        let vc = makeIsolatedController(preferences: prefs)

        let screen = NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let window = NSWindow(
            contentRect: visibleFrame,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = vc
        window.setFrame(visibleFrame, display: false)

        // 1. Shrink from visible screen bounds down to 900x700 -> MUST persist 900x700!
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window)
        let shrunkFrame = NSRect(x: visibleFrame.minX + 50, y: visibleFrame.minY + 50, width: 900, height: 700)
        window.setFrame(shrunkFrame, display: false)
        vc.view.frame = NSRect(origin: .zero, size: NSSize(width: 900, height: 700))
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)

        XCTAssertEqual(prefs.quickLookSize?.width ?? 0, 900, accuracy: 2.0, "Shrinking from screen-filling bounds must save new width")
        XCTAssertEqual(prefs.quickLookSize?.height ?? 0, 700, accuracy: 2.0, "Shrinking from screen-filling bounds must save new height")

        // 2. Reverse transition (900x700 -> full visible bounds) must NOT overwrite saved 900x700!
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window)
        window.setFrame(visibleFrame, display: false)
        vc.view.frame = NSRect(origin: .zero, size: visibleFrame.size)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        XCTAssertEqual(prefs.quickLookSize?.width ?? 0, 900, accuracy: 2.0)
        XCTAssertEqual(prefs.quickLookSize?.height ?? 0, 700, accuracy: 2.0)

        // 3. Unmatched end event without matching start must NOT overwrite saved size!
        vc.view.frame = NSRect(origin: .zero, size: NSSize(width: 640, height: 480))
        window.setFrame(NSRect(x: visibleFrame.minX + 20, y: visibleFrame.minY + 20, width: 640, height: 480), display: false)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        XCTAssertEqual(prefs.quickLookSize?.width ?? 0, 900, accuracy: 2.0)

        vc.viewWillDisappear()
        window.orderOut(nil)
    }

    // MARK: - Q21-10: Oversized registration record is cleaned up as corrupt, not retried forever


    // MARK: - Q21-11: TSV reproduction packages must not invent Markdown image references

    func testQ21_11_TSVReproductionPackagesSkipMarkdownImageScanning() throws {
        let tsvSource = "name\texample\nsyntax\t![demo](sample.png)\n"
        let incidentID = UUID()

        XCTAssertEqual(FeedbackReproduction.references(tsvSource, sourceFormat: .tsv), [])
        XCTAssertEqual(FeedbackReproduction.references(tsvSource, sourceFormat: .markdown), ["sample.png"])

        let pkg = try FeedbackReproduction.prepare(
            source: tsvSource,
            mode: "document",
            diagnostics: "diag",
            incident: incidentID,
            originalURL: URL(fileURLWithPath: "/tmp/table.tsv"),
            sourceFormat: .tsv
        )
        XCTAssertTrue(pkg.missing.isEmpty, "TSV package must not list cell syntax examples as missing image references")
        let manifestData = try XCTUnwrap(pkg.entries.first(where: { $0.name == "manifest.json" })?.data)
        let manifestObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        XCTAssertEqual(manifestObj["notIncludedReferences"] as? [String], [])

        // Budget calculation also agrees (no spurious missing references inflating manifest.json).
        let exactNoImageLimit = tsvSource.utf8.count + "diag".utf8.count + manifestData.count
        XCTAssertEqual(
            FeedbackReproduction.fitsWithinPackageBudgetDetailed(
                source: tsvSource,
                mode: "document",
                diagnostics: "diag",
                incident: incidentID,
                originalURL: URL(fileURLWithPath: "/tmp/table.tsv"),
                sourceFormat: .tsv,
                limit: exactNoImageLimit
            ),
            .fits
        )

        // Markdown format with identical text still discovers sample.png.
        let mdPkg = try FeedbackReproduction.prepare(
            source: tsvSource,
            mode: "document",
            diagnostics: "diag",
            incident: incidentID,
            originalURL: URL(fileURLWithPath: "/tmp/doc.md"),
            sourceFormat: .markdown
        )
        XCTAssertEqual(mdPkg.missing, ["sample.png"])
    }
}
