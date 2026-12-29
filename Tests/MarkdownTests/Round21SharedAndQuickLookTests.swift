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
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        PendingDirectFeedbackRegistration.readFileDataForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.window?.close()
        }
        openedWindows.removeAll()
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        PendingDirectFeedbackRegistration.readFileDataForTesting = nil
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

    func testQ21_01_StaleSessionDoesNotRestoreUnlinkedIssueWhilePreservingUnrelatedEditsAndFreshLinks() throws {
        let reportR = UUID()
        let reportOther = UUID()
        let now = Date()
        let issue17 = FeedbackIssue(
            number: 17,
            title: "Original Issue #17",
            body: "",
            author: "reporter",
            createdAt: now
        )
        let issue18 = FeedbackIssue(
            number: 18,
            title: "Fresh Issue #18",
            body: "",
            author: "reporter",
            createdAt: now
        )
        let reply17 = FeedbackReply(
            id: 101,
            author: "maintainer",
            body: "Old reply",
            createdAt: now
        )

        var initial = FeedbackFollowUpState()
        initial.register(incident: reportR, date: now)
        try initial.associate(incident: reportR, candidates: [issue17], manual: true)
        initial.merge(number: 17, replies: [reply17])
        initial.updateCommentCursor(
            incident: reportR,
            issueNumber: 17,
            cursor: FeedbackCommentCursor(sinceISO: "2026-12-01T00:00:00Z", nextPage: 2, overLimit: false)
        )

        // Session A unlinks #17 and persists to disk.
        var diskAfterA = initial
        XCTAssertTrue(diskAfterA.unlinkIssue(incident: reportR, expectedIssueNumber: 17))
        XCTAssertNil(diskAfterA.reports.first(where: { $0.incident == reportR })?.issue)

        // Session B started from `initial` (loaded R -> #17), makes an unrelated edit (registers reportOther),
        // and merges into `diskAfterA`. R must stay unlinked with no stale replies or cursor!
        var sessionB = initial
        sessionB.register(incident: reportOther, date: now)
        var merged = diskAfterA
        try merged.mergeAtomicDelta(
            from: sessionB,
            loadedFromDisk: [reportR],
            untracked: [],
            loadedPrimariesFromDisk: [reportR: 17]
        )

        let mergedR = try XCTUnwrap(merged.reports.first(where: { $0.incident == reportR }))
        XCTAssertNil(mergedR.issue, "Stale session B must not restore unlinked Issue #17")
        XCTAssertTrue(mergedR.replies.isEmpty)
        XCTAssertNil(mergedR.commentCursor)
        XCTAssertNotNil(merged.reports.first(where: { $0.incident == reportOther }), "Unrelated edit from session B must survive")

        // Positive control 1: linking a fresh Issue #18 from session C still succeeds.
        var sessionC = initial
        _ = sessionC.unlinkIssue(incident: reportR, expectedIssueNumber: 17)
        try sessionC.associate(incident: reportR, candidates: [issue18], manual: true)
        var mergedWith18 = diskAfterA
        try mergedWith18.mergeAtomicDelta(
            from: sessionC,
            loadedFromDisk: [reportR],
            untracked: [],
            loadedPrimariesFromDisk: [reportR: 17]
        )
        XCTAssertEqual(mergedWith18.reports.first(where: { $0.incident == reportR })?.issue?.number, 18)

        // Positive control 2: explicit intentional relink of #17 via `relinkedIssues` succeeds.
        var mergedRelink = diskAfterA
        try mergedRelink.mergeAtomicDelta(
            from: initial,
            loadedFromDisk: [reportR],
            untracked: [],
            relinkedIssues: [reportR: 17],
            loadedPrimariesFromDisk: [reportR: 17]
        )
        XCTAssertEqual(mergedRelink.reports.first(where: { $0.incident == reportR })?.issue?.number, 17)
    }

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

    func testQ21_07_QuickLookFallbackWindowSurfacesDirectReportFailuresTimeoutsAndLocalRejections() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let incident = ErrorIncident(kind: .renderer, source: .quicklook, stage: "display")

        var nextOutcome: SearchLaunchOutcome = .failed
        var capturedDirectOpIDs: [UUID?] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            if transport == .directGitHub {
                capturedDirectOpIDs.append(IncidentFeedbackRequest.decode(data)?.operationID)
            }
            finish(nextOutcome)
        }

        // 1. Open fallback window via failed My Feedback handoff.
        ErrorFeedback.openFollowUp(incident)
        let win = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(win)
        XCTAssertFalse(win.hostHandoffRetryButtonForTesting.isHidden)

        // 2. Choose Continue Without Attachment with unconfirmed timeout -> updates status to unconfirmed,
        // hides stale My Feedback retry button, preserves edited notes & operationID on retry!
        win.setIncludeDocumentForTesting(false)
        win.notesTextForTesting = "User edited notes"
        nextOutcome = .unconfirmedTimeout
        win.clickSubmitForTesting()
        let d1 = Date().addingTimeInterval(2.0)
        while capturedDirectOpIDs.count < 1 && Date() < d1 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(win.hostHandoffRetryButtonForTesting.isHidden, "Direct submission failure must replace stale My Feedback retry button")
        XCTAssertEqual(
            win.statusTextForTesting,
            ErrorFeedback.text("Could not confirm opening the feedback page in time. If the GitHub page did not open in your browser, copy the report or try again.")
        )
        XCTAssertFalse(win.isFailureActionsHiddenForTesting)
        XCTAssertEqual(win.notesTextForTesting, "User edited notes")

        // Retry while unconfirmed -> reuses exact operationID; on definite failure shows failed message.
        nextOutcome = .failed
        win.clickSubmitForTesting()
        let d2 = Date().addingTimeInterval(2.0)
        while capturedDirectOpIDs.count < 2 && Date() < d2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(capturedDirectOpIDs.count, 2)
        XCTAssertNotNil(capturedDirectOpIDs[0])
        XCTAssertEqual(capturedDirectOpIDs[0], capturedDirectOpIDs[1], "Retry after unconfirmed timeout must reuse operationID")
        XCTAssertEqual(
            win.statusTextForTesting,
            ErrorFeedback.text("The feedback page could not be opened. Copy the report, then use Help → Report an Issue in FluxMarkdown.")
        )

        // 3. Local validation rejection (notes > 8,000 UTF-8 bytes) also surfaces specific guidance without launching (Q25-13).
        let callsBeforeOversized = capturedDirectOpIDs.count
        win.notesTextForTesting = String(repeating: "a", count: 8200)
        win.clickSubmitForTesting()
        XCTAssertEqual(capturedDirectOpIDs.count, callsBeforeOversized, "Oversized notes must reject locally without XPC launch")
        XCTAssertEqual(
            win.statusTextForTesting,
            ErrorFeedback.text("The feedback description is too long to send directly from Quick Look (maximum 8,000 bytes). Shorten the description or copy the full report.")
        )
        XCTAssertFalse(win.isFailureActionsHiddenForTesting)
    }

    // MARK: - Q21-08: Delayed Save Report must not overwrite a newer attachment deletion failure

    func testQ21_08_DelayedSaveReportDoesNotOverwriteAttachmentDeletionError() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q21-08", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(incident)
        draft.notes = String(repeating: "n", count: 700) // triggers URL truncation -> exposes Save Report
        draft.materialContext = FeedbackMaterialContext(
            document: "# Sample\n",
            sample: nil,
            originalURL: nil,
            provenance: "test",
            displayName: "sample.md"
        )
        draft.includeDocument = true
        let zipURL = try draft.prepareDocumentAttachment()
        let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)

        // Stage and upload a persisted attachment job so Delete Uploaded Attachment is active,
        // then make DELETE fail so deletion shows retry guidance while Save Report is in flight.
        let job = try await FeedbackAttachmentCoordinator.shared.prepare(
            draft,
            zip: zipURL,
            expectedZipSHA256: zipSHA,
            expectedRevocationGeneration: FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id),
            timeout: 5.0
        )
        let zipSize = try Data(contentsOf: zipURL).count
        let receiptID = String(repeating: "a", count: 64)
        let deleteToken = String(repeating: "b", count: 64)
        let receiptJSON = """
        {"schema_version":2,"id":"\(receiptID)","url":null,"size":\(zipSize),"sha256":"\(zipSHA)","delete_token":"\(deleteToken)","expires_at":4102444800,"visibility":"private"}
        """
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R21AttachmentURLProtocol.self]
        R21AttachmentURLProtocol.handler = { req in
            let url = req.url!
            if req.httpMethod == "DELETE" {
                throw URLError(.cannotConnectToHost)
            }
            if req.httpMethod == "GET" {
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (resp, Data())
            }
            if req.httpMethod == "POST" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(receiptJSON.utf8))
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }
        defer { R21AttachmentURLProtocol.handler = nil }
        let uploadedClient = FeedbackAttachmentClient(configuration: config)
        _ = try await FeedbackAttachmentCoordinator.shared.upload(
            incident: incident.id,
            expectedKey: job.key,
            expectedSHA256: job.zipSHA256 ?? zipSHA,
            sharePublic: false,
            client: uploadedClient
        )
        draft.includeDocument = false

        let win = await MainActor.run { () -> IncidentReportWindow in
            let w = IncidentReportWindow(draft: draft)
            self.openedWindows.append(w)
            w.attachmentClient = { uploadedClient }
            return w
        }
        let waitAsync: (TimeInterval, @MainActor @escaping () -> Bool) async -> Bool = { timeout, condition in
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if await MainActor.run(body: condition) { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return await MainActor.run(body: condition)
        }

        let deleteShown = await waitAsync(3.0) { !win.isDeleteAttachmentHiddenForTesting }
        XCTAssertTrue(deleteShown)

        let dest1 = dir.appendingPathComponent("report-1.md")
        let saveStarted = DispatchSemaphore(value: 0)
        let releaseSave = DispatchSemaphore(value: 0)
        await MainActor.run {
            win.saveReportDestinationProviderForTesting = { dest1 }
            win.saveReportFileWriterForTesting = { text, url in
                saveStarted.signal()
                _ = releaseSave.wait(timeout: .now() + 5.0)
                try PrivateFileWriter.writeAtomic(Data(text.utf8), to: url)
            }
            win.saveReportForTesting()
        }
        XCTAssertEqual(saveStarted.wait(timeout: .now() + 3.0), .success)

        // Trigger Delete Uploaded Attachment while Save Report is in flight -> deletion fails!
        let deleteFailureText = ErrorFeedback.text("Could not delete attachment. Keep this window and retry.")
        await MainActor.run {
            win.clickDeleteForTesting()
        }
        let sawDeleteFailure = await waitAsync(5.0) { win.statusTextForTesting == deleteFailureText }
        XCTAssertTrue(sawDeleteFailure, "Attachment deletion failure must be visible while Save Report is in flight")

        // Release Save Report -> file writes cleanly, but deletion failure guidance MUST remain!
        releaseSave.signal()
        let wroteDest1 = await waitAsync(5.0) { FileManager.default.fileExists(atPath: dest1.path) }
        XCTAssertTrue(wroteDest1)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let statusAfterSave = await MainActor.run { win.statusTextForTesting }
        XCTAssertEqual(
            statusAfterSave,
            deleteFailureText,
            "Delayed Save Report success must not erase newer attachment deletion error guidance"
        )

        // Control: ordinary Save Report without intervening error displays "Report saved."
        let dest2 = dir.appendingPathComponent("report-2.md")
        await MainActor.run {
            win.saveReportDestinationProviderForTesting = { dest2 }
            win.saveReportFileWriterForTesting = { text, url in
                try PrivateFileWriter.writeAtomic(Data(text.utf8), to: url)
            }
            win.saveReportForTesting()
        }
        let sawSaved = await waitAsync(5.0) { win.statusTextForTesting == ErrorFeedback.text("Report saved.") }
        XCTAssertTrue(sawSaved)
    }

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

    func testQ21_10_OversizedRegistrationRecordIsCleanedUpWhileTransientReadErrorRemainsRetained() throws {
        let now = Date()
        let dir = isolation.rootDirectory.appendingPathComponent("q21-10", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let oversizedID = UUID()
        let oversizedPath = dir.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + oversizedID.uuidString + ".json")
        try PrivateFileWriter.writeAtomic(Data(repeating: 0x20, count: PendingDirectFeedbackRegistration.maxBytes + 1), to: oversizedPath)

        let validID = UUID()
        let validReg = PendingDirectFeedbackRegistration(incidentID: validID, date: now, createdAt: now)
        try validReg.persist(in: dir, now: now)

        let batch = PendingDirectFeedbackRegistration.peekAll(in: dir, now: now)
        XCTAssertFalse(batch.hadTransientFailure, "Confirmed over-limit record must not trigger infinite transient retry")
        XCTAssertEqual(batch.records.map(\.incidentID), [validID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: oversizedPath.path), "Oversized corrupt record must be cleaned up")

        // Verify slot capacity is recovered (49 more valid registrations can persist up to 50 total).
        for _ in 0..<49 {
            let extra = PendingDirectFeedbackRegistration(incidentID: UUID(), date: now, createdAt: now)
            try extra.persist(in: dir, now: now)
        }

        // Control: genuine transient I/O error MUST still set hadTransientFailure and retain file on disk.
        let ioDir = isolation.rootDirectory.appendingPathComponent("q21-10-io", isDirectory: true)
        try FileManager.default.createDirectory(at: ioDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let transientID = UUID()
        try PendingDirectFeedbackRegistration(incidentID: transientID, date: now, createdAt: now).persist(in: ioDir, now: now)
        let transientPath = ioDir.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + transientID.uuidString + ".json")
        PendingDirectFeedbackRegistration.readFileDataForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        let ioBatch = PendingDirectFeedbackRegistration.peekAll(in: ioDir, now: now)
        XCTAssertTrue(ioBatch.hadTransientFailure)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transientPath.path), "Transient I/O error must preserve marker for retry")
    }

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
