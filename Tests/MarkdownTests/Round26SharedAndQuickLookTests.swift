import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

final class Round26SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r26-shared")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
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
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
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
        let suite = "com.xykong.Markdown.tests.r26.\(UUID().uuidString)"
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
        let s = store ?? SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        let prefs = AppearancePreference(sharedStore: s, localStore: d, migrateFromAppGroup: false, reportSaveFailures: false)
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.physicalReloadTracker = PreviewViewController.PhysicalReloadSlotTracker()
        vc.physicalPrepareTracker = PreviewViewController.PhysicalReloadSlotTracker()
        return vc
    }

    private func pumpMainRunLoop(until deadline: TimeInterval = 0.25, condition: (() -> Bool)? = nil) {
        let end = Date().addingTimeInterval(deadline)
        while Date() < end {
            if let condition, condition() { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: - Q26-01: Late settings read after refreshAsync timeout must never start an endless render loop

    func testQ26_01_LateSettingsReadAfterTimeoutDoesNotCauseRenderLoop() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q26-01-prefs.plist")
        let prefsA: [String: Any] = ["showCopyButtons": false, "baseFontSize": 16.0]
        let prefsB: [String: Any] = ["showCopyButtons": true, "baseFontSize": 16.0]
        let dataA = try PropertyListSerialization.data(fromPropertyList: prefsA, format: .xml, options: 0)
        let dataB = try PropertyListSerialization.data(fromPropertyList: prefsB, format: .xml, options: 0)
        try dataA.write(to: plistURL, options: .atomic)

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true, deferInitialDiskLoad: false)
        let vc = makeIsolatedPreviewController(store: store)
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)

        let docURL = isolation.rootDirectory.appendingPathComponent("q26-01.md")
        try "# Hello\n".write(to: docURL, atomically: true, encoding: .utf8)

        var submissions = 0
        var lastShowCopyButtons: Bool? = nil
        vc.asyncScriptRunnerForTesting = { script, done in
            submissions += 1
            if script.contains("\"showCopyButtons\":true") {
                lastShowCopyButtons = true
            } else if script.contains("\"showCopyButtons\":false") {
                lastShowCopyButtons = false
            }
            DispatchQueue.main.async {
                done(.success(["status": ["status": "completed"]]))
            }
        }

        let prepExp = expectation(description: "prepare A")
        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        pumpMainRunLoop(until: 1.0) { submissions >= 1 }
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(lastShowCopyButtons, false)

        // Update file on disk to B, but gate the store's disk reader until AFTER refreshAsync's timeout!
        try dataB.write(to: plistURL, options: .atomic)
        let readerEntered = DispatchSemaphore(value: 0)
        let allowReader = DispatchSemaphore(value: 0)
        store.diskDataReaderForTesting = { url in
            readerEntered.signal()
            _ = allowReader.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }

        // Trigger a short-timeout refreshAsync so its callback settles with A while disk read is blocked.
        let timedOutExp = expectation(description: "refresh timed out")
        var didTimeOut = false
        store.refreshAsyncWithRevision(timeout: 0.08) { _, _, _, timedOut in
            didTimeOut = timedOut
            timedOutExp.fulfill()
        }
        XCTAssertEqual(readerEntered.wait(timeout: .now() + 2.0), .success)
        wait(for: [timedOutExp], timeout: 2.0)
        XCTAssertTrue(didTimeOut)

        // Release disk read B — updates cache to B with a higher revision while callback already settled.
        let (_, revBefore) = store.cachedSnapshotWithRevision()
        allowReader.signal()
        pumpMainRunLoop(until: 1.0) {
            store.cachedSnapshotWithRevision().revision > revBefore
        }
        XCTAssertEqual(store.cachedSnapshot()["showCopyButtons"] as? Bool, true)

        // Resize across the compact threshold -> submits B ONCE and MUST NOT loop!
        let beforeModeCount = submissions
        vc.view.frame = NSRect(x: 0, y: 0, width: 320, height: 260)
        vc.triggerUpdatePreviewModeForTesting()
        pumpMainRunLoop(until: 0.4)
        XCTAssertEqual(submissions, beforeModeCount + 1, "Mode change must render B once and never loop indefinitely")
        XCTAssertEqual(lastShowCopyButtons, true)

        // Subsequent file polling must run normally (renderer is no longer stuck busy).
        var pollReadCalled = false
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            pollReadCalled = true
            return nil
        }
        vc.triggerPollForChangesForTesting()
        pumpMainRunLoop(until: 1.0) { pollReadCalled }
        XCTAssertTrue(pollReadCalled, "File polling must run once the render settles")
        vc.viewWillDisappear()
    }

    // MARK: - Q26-02: Long line followed by two newlines or CRLF + blank lines must not render blank

    func testQ26_02_TailWindowDoesNotChooseBlankSuffixOverVisibleLongLine() throws {
        let window = 64

        // 1. Exact long ASCII line (window bytes) + two LFs (`cut = 2`).
        let twoLFURL = isolation.rootDirectory.appendingPathComponent("q26-02-two-lf.md")
        let twoLFData = Data(repeating: 0x61, count: window) + Data("\n\n".utf8)
        try twoLFData.write(to: twoLFURL)
        let snapTwoLF = try PreviewFileReader.readTail(twoLFURL, window: window)
        XCTAssertFalse(snapTwoLF.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       "Long line + two LFs must keep visible text instead of returning a single blank LF")
        XCTAssertTrue(snapTwoLF.content.contains("aaaa"))
        XCTAssertLessThanOrEqual(snapTwoLF.content.utf8.count, window)

        // 2. Long line + single LF (`cut = 1`).
        let oneLFURL = isolation.rootDirectory.appendingPathComponent("q26-02-one-lf.md")
        try (Data(repeating: 0x62, count: window) + Data("\n".utf8)).write(to: oneLFURL)
        let snapOneLF = try PreviewFileReader.readTail(oneLFURL, window: window)
        XCTAssertTrue(snapOneLF.content.contains("bbbb"))

        // 3. Long line + CRLF + blank lines.
        let crlfURL = isolation.rootDirectory.appendingPathComponent("q26-02-crlf.md")
        try (Data(repeating: 0x63, count: window) + Data("\r\n   \r\n\t\r\n".utf8)).write(to: crlfURL)
        let snapCRLF = try PreviewFileReader.readTail(crlfURL, window: window)
        XCTAssertTrue(snapCRLF.content.contains("cccc"))

        // 4. UTF-8 multi-byte long line + two LFs (character-aligned mid-line cut).
        let utf8URL = isolation.rootDirectory.appendingPathComponent("q26-02-utf8.md")
        let utf8Line = String(repeating: "你", count: 30) // 90 UTF-8 bytes > 64
        try (utf8Line + "\n\n").write(to: utf8URL, atomically: true, encoding: .utf8)
        let snapUTF8 = try PreviewFileReader.readTail(utf8URL, window: window)
        XCTAssertTrue(snapUTF8.content.contains("你"))

        // 5. Fixed-width UTF-16LE long line + two LFs.
        let utf16URL = isolation.rootDirectory.appendingPathComponent("q26-02-utf16.md")
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append((String(repeating: "z", count: 40) + "\n\n").data(using: .utf16LittleEndian)!)
        try utf16Data.write(to: utf16URL)
        let snapUTF16 = try PreviewFileReader.readTail(utf16URL, window: window)
        XCTAssertTrue(snapUTF16.content.contains("zzzz"))

        // 6. Control: when a real paragraph follows the blank line, safe boundary still wins!
        let controlURL = isolation.rootDirectory.appendingPathComponent("q26-02-control.md")
        try (String(repeating: "x", count: window) + "\n\nVisible paragraph\n").write(to: controlURL, atomically: true, encoding: .utf8)
        let snapControl = try PreviewFileReader.readTail(controlURL, window: window)
        XCTAssertEqual(snapControl.content, "Visible paragraph\n")
    }

    // MARK: - Q26-03: Cancelled Follow reload restores complete committed display coordinates for Source view

    func testQ26_03_CancelledFollowReloadRestoresCommittedCoordinatesBeforeSourceSwitch() throws {
        let vc = makeIsolatedPreviewController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)
        vc.renderTimeoutIntervalForTesting = 0.06
        vc.selectionProbeTimeoutForTesting = 0.2
        vc.maxSelectionDeferralCyclesForTesting = 1

        let docURL = isolation.rootDirectory.appendingPathComponent("q26-03.md")
        let snap1Content = "---\ntitle: First\n---\nLine 1\n"
        try snap1Content.write(to: docURL, atomically: true, encoding: .utf8)
        let snap1 = try PreviewFileReader.read(docURL, limit: 2 * 1024 * 1024)

        var renderIndex = 0
        var capturedSourceScript: String? = nil
        vc.asyncScriptRunnerForTesting = { script, done in
            if script.contains("window.renderSource") {
                capturedSourceScript = script
                DispatchQueue.main.async {
                    done(.success(["ok": true, "status": "completed"]))
                }
                return
            }
            renderIndex += 1
            if renderIndex == 1 {
                // Commit snapshot 1 cleanly.
                DispatchQueue.main.async {
                    done(.success(["status": ["status": "completed"]]))
                }
            }
            // Render #2 (forced Follow tail reload) stays pending until selection deadline fires!
        }
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(["paused": false, "selected": true, "copying": false], nil)
            } else if script.contains("cancelPendingRender") {
                done(["cancelled": true, "committed": false], nil)
            } else if script.contains("window.renderSource") {
                capturedSourceScript = script
                done(["ok": true, "status": "completed"], nil)
            } else {
                done(nil, nil)
            }
        }

        let prepExp = expectation(description: "initial prepare")
        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        pumpMainRunLoop(until: 1.0) { vc.hasCommittedPreviewForTesting }
        XCTAssertEqual(vc.windowStartByteForTesting, 0)
        XCTAssertEqual(vc.windowStartLineForTesting, 0)

        // Start Follow and deliver snapshot 2 whose tail starts past byte zero (startByte=100, startLine=12).
        let snap2Content = "Tail line 13\nTail line 14\n"
        try (String(repeating: "prefix\n", count: 15) + snap2Content).write(to: docURL, atomically: true, encoding: .utf8)
        let rev2 = try PreviewFileReader.revision(at: docURL)
        let snap2 = PreviewFileReader.Snapshot(
            content: snap2Content,
            isTruncated: false,
            revision: rev2,
            startByte: 100,
            startLine: 12,
            prefixScanBounded: false
        )

        let holdHeadRead = DispatchSemaphore(value: 0)
        var reloadStep = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
            reloadStep += 1
            if following {
                return snap2
            }
            // Hold the head read triggered by switching to Source!
            _ = holdHeadRead.wait(timeout: .now() + 2.0)
            return snap1
        }

        vc.startFollowingForTesting()
        // Wait for render #2's selection-deferred cancellation notice to appear.
        pumpMainRunLoop(until: 1.5) {
            vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "selection-deferred" }
        }
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "selection-deferred" })

        // Verify committed snapshot 1 coordinates were restored (NOT snap2's 100 / 12)!
        XCTAssertEqual(vc.windowStartByteForTesting, 0)
        XCTAssertEqual(vc.windowStartLineForTesting, 0)
        XCTAssertEqual(vc.pendingMarkdownForTesting, snap1Content)

        // Switch to Source while the new head read is delayed -> Source must render snap1 with NO tail offset!
        vc.toggleViewModeForTesting()
        pumpMainRunLoop(until: 1.0) { capturedSourceScript != nil }
        let sourceJS = try XCTUnwrap(capturedSourceScript)
        XCTAssertTrue(sourceJS.contains("title: First"), "Source view must show committed snapshot 1 text")
        XCTAssertFalse(sourceJS.contains("windowStartsAfterByteZero"), "Source view must not apply rejected tail's byte offset")
        XCTAssertFalse(sourceJS.contains("sourceLineStart"), "Source view must not apply rejected tail's line offset")

        holdHeadRead.signal()
        vc.viewWillDisappear()
    }

    // MARK: - Q26-04: Repeated Find requests while paused over 32 MiB coalesce and bound physical workers

    func testQ26_04_PausedFollowFindBurstCoalescesAndBoundsPhysicalWorkers() throws {
        let vc = makeIsolatedPreviewController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)
        vc.fileReadTimeoutIntervalForTesting = 0.08
        vc.maxPhysicalSearchSizeProbesForTesting = 2

        let docURL = isolation.rootDirectory.appendingPathComponent("q26-04.md")
        try "Small body\n".write(to: docURL, atomically: true, encoding: .utf8)
        let baseRev = try PreviewFileReader.revision(at: docURL)
        let bigSnap = PreviewFileReader.Snapshot(
            content: "Tail text\n",
            isTruncated: false,
            revision: baseRev,
            startByte: 100,
            startLine: 5,
            observedPostReadSize: UInt64(BoundedFileReader.documentLimit) + 1024
        )
        vc.prepareFileReaderForTesting = { _, _, _ in bigSnap }
        vc.asyncScriptRunnerForTesting = { _, done in
            DispatchQueue.main.async { done(.success(["status": ["status": "completed"]])) }
        }
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(["paused": true, "selected": false, "copying": false], nil)
            } else {
                done(nil, nil)
            }
        }

        let prepExp = expectation(description: "prepare oversized")
        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        pumpMainRunLoop(until: 0.5) { vc.hasCommittedPreviewForTesting }

        // Put Follow into paused state while file is observed > 32 MiB.
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in bigSnap }
        vc.startFollowingForTesting()
        pumpMainRunLoop(until: 0.3)
        vc.triggerPollForChangesForTesting()
        pumpMainRunLoop(until: 0.5) { vc.isFollowPausedForTesting }
        XCTAssertTrue(vc.isFollowPausedForTesting)

        let probeLock = NSLock()
        var probeCallCount = 0
        let releaseFirstProbe = DispatchSemaphore(value: 0)
        vc.searchSizeRecheckForTesting = { _ in
            probeLock.lock()
            probeCallCount += 1
            probeLock.unlock()
            _ = releaseFirstProbe.wait(timeout: .now() + 5.0)
            return 1024 // file shrank under 32 MiB!
        }

        var hostSearchOpens = 0
        vc.searchDocumentOutcomeOpener = { _, completion in
            hostSearchOpens += 1
            completion(.confirmed)
        }

        // Burst of 5 Find requests while > 32 MiB -> MUST coalesce into ONE lookup!
        for _ in 0..<5 {
            vc.triggerSearchRequestForTesting()
        }
        pumpMainRunLoop(until: 0.04)
        probeLock.lock()
        let countDuringBurst = probeCallCount
        probeLock.unlock()
        XCTAssertEqual(countDuringBurst, 1, "Equivalent paused-Follow Find requests must coalesce even when last observation exceeded 32 MiB")

        // Let the first UI deadline pass; retry Find for the SAME revision -> must attach to the
        // existing blocked physical worker instead of spawning a second blocked thread!
        pumpMainRunLoop(until: 0.14)
        vc.triggerSearchRequestForTesting()
        pumpMainRunLoop(until: 0.02)
        probeLock.lock()
        let countAfterRetry = probeCallCount
        probeLock.unlock()
        XCTAssertEqual(countAfterRetry, 1, "Retrying Find for the same revision while physical probe is blocked must reuse the physical worker")
        XCTAssertLessThanOrEqual(vc.activePhysicalSearchSizeProbeCountForTesting, 2)

        // Release the blocked probe returning shrunk size -> launches host Search ONCE!
        releaseFirstProbe.signal()
        pumpMainRunLoop(until: 1.0) { hostSearchOpens == 1 }
        XCTAssertEqual(hostSearchOpens, 1, "Current shrunk result must open FluxMarkdown Search exactly once")
        vc.viewWillDisappear()
    }

    // MARK: - Q26-05: Open in FluxMarkdown must never act on an obsolete in-range file size

    func testQ26_05_OpenInAppRejectsObsoleteInRangeSizeAfterOversizedReplacementOrEpochChurn() throws {
        let vc = makeIsolatedPreviewController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)
        vc.fileReadTimeoutIntervalForTesting = 1.0

        let docURL = isolation.rootDirectory.appendingPathComponent("q26-05.md")
        try "Initial\n".write(to: docURL, atomically: true, encoding: .utf8)
        let baseRev = try PreviewFileReader.revision(at: docURL)
        // Initial snapshot is unstable & under 32 MiB (so Open in FluxMarkdown runs a size recheck).
        let unstableSmall = PreviewFileReader.Snapshot(
            content: "Initial\n",
            isTruncated: false,
            revision: baseRev,
            changedDuringRead: true
        )
        vc.prepareFileReaderForTesting = { _, _, _ in unstableSmall }
        vc.asyncScriptRunnerForTesting = { _, done in
            DispatchQueue.main.async { done(.success(["status": ["status": "completed"]])) }
        }

        let prepExp = expectation(description: "prepare unstable small")
        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        pumpMainRunLoop(until: 0.5) { vc.hasCommittedPreviewForTesting }

        var hostOpens = 0
        vc.readingDocumentOutcomeOpener = { _, done in
            hostOpens += 1
            done(.confirmed)
        }

        let probeEntered = DispatchSemaphore(value: 0)
        let releaseOldProbe = DispatchSemaphore(value: 0)
        vc.readingLimitRecheckForTesting = { _ in
            probeEntered.signal()
            _ = releaseOldProbe.wait(timeout: .now() + 5.0)
            return 2048 // obsolete in-range size!
        }

        // Click Open in FluxMarkdown from a link notice -> blocks in readingLimitRecheckForTesting.
        vc.triggerOpenInAppFromLinkFailureForTesting()
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 2.0), .success)

        // While the probe is in flight, a Follow reload detects an oversized replacement (>32 MiB)!
        let oversizedReplacement = PreviewFileReader.Snapshot(
            content: "Huge\n",
            isTruncated: false,
            revision: baseRev,
            changedDuringRead: true,
            tailTruncatedOrReplaced: true,
            observedPostReadSize: UInt64(BoundedFileReader.documentLimit) + 4096
        )
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in oversizedReplacement }
        vc.triggerAutoPollReloadForTesting()
        pumpMainRunLoop(until: 0.03)

        // Release old in-range lookup BEFORE resample fires -> MUST NOT open host!
        releaseOldProbe.signal()
        pumpMainRunLoop(until: 0.25)
        XCTAssertEqual(hostOpens, 0, "Obsolete in-range lookup must never open FluxMarkdown after oversized replacement")

        // Part 2: 3 consecutive epoch changes while lookup is in flight -> retry budget runs out,
        // still ZERO host opens (shows Finder/size-check recovery instead of falling through).
        let vc2 = makeIsolatedPreviewController()
        _ = vc2.view
        vc2.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc2.setWebViewLoadedForTesting(true)
        vc2.prepareFileReaderForTesting = { _, _, _ in unstableSmall }
        vc2.asyncScriptRunnerForTesting = { _, done in
            DispatchQueue.main.async { done(.success(["status": ["status": "completed"]])) }
        }
        var hostOpens2 = 0
        vc2.readingDocumentOutcomeOpener = { _, done in
            hostOpens2 += 1
            done(.confirmed)
        }
        let prep2 = expectation(description: "prepare vc2")
        vc2.preparePreviewOfFile(at: docURL) { err in XCTAssertNil(err); prep2.fulfill() }
        wait(for: [prep2], timeout: 5.0)
        pumpMainRunLoop(until: 0.5) { vc2.hasCommittedPreviewForTesting }

        // Start Follow on vc2 so growing appends pass through `applyWindow` and advance BOTH
        // `previewReadEpoch` and `previewSizeObservationEpoch` on every probe (3 consecutive epoch changes).
        vc2.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in unstableSmall }
        vc2.startFollowingForTesting()
        pumpMainRunLoop(until: 0.2)

        var attempt = 0
        vc2.readingLimitRecheckForTesting = { _ in
            attempt += 1
            let nextSize: UInt64 = attempt >= 3
                ? UInt64(BoundedFileReader.documentLimit) + 8192
                : UInt64(2048 * attempt)
            let nextSnap = PreviewFileReader.Snapshot(
                content: "Changing \(attempt)\n",
                isTruncated: false,
                revision: baseRev,
                changedDuringRead: true,
                observedPostReadSize: nextSize
            )
            let appliedOnMain = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                vc2.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in nextSnap }
                vc2.triggerManualReloadForTesting { _ in
                    appliedOnMain.signal()
                }
            }
            _ = appliedOnMain.wait(timeout: .now() + 2.0)
            return 512 // obsolete small size
        }
        vc2.triggerOpenInAppFromLinkFailureForTesting()
        pumpMainRunLoop(until: 0.5)
        XCTAssertGreaterThanOrEqual(attempt, 2, "Must exercise consecutive epoch-change retries")
        XCTAssertEqual(hostOpens2, 0, "Exhausted epoch retries must never fall through to launchHost with obsolete size")
        vc.viewWillDisappear()
        vc2.viewWillDisappear()
    }

    // MARK: - Q26-06 & Q26-09: Direct reporting resolves preference off-main under deadline & preserves opt-out on failure

    func testQ26_06_And_Q26_09_DirectReportNonBlockingAndUnreadableColdPlistDisablesTracking() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = 0.08

        // Part A (Q26-06): Blocked plist read after fingerprint change must NOT block main queue,
        // must settle ONCE on timeout with trackReplies=false, and releasing the read cannot launch a duplicate!
        let plistURL = isolation.rootDirectory.appendingPathComponent("q26-06-prefs.plist")
        let initialData = try PropertyListSerialization.data(
            fromPropertyList: ["feedbackFollowRepliesEnabled": true],
            format: .xml,
            options: 0
        )
        try initialData.write(to: plistURL, options: .atomic)
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true, deferInitialDiskLoad: false)
        let prefs = AppearancePreference(sharedStore: store, localStore: makeIsolatedDefaults(), migrateFromAppGroup: false, reportSaveFailures: false)
        ErrorFeedback.preferenceProvider = { prefs }

        // Mutate file on disk so fingerprint changes, then block diskDataReaderForTesting!
        let updatedData = try PropertyListSerialization.data(
            fromPropertyList: ["feedbackFollowRepliesEnabled": false],
            format: .xml,
            options: 0
        )
        try updatedData.write(to: plistURL, options: .atomic)
        let readerBlocked = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        store.diskDataReaderForTesting = { url in
            readerBlocked.signal()
            _ = releaseReader.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }

        var sentRequests: [IncidentFeedbackRequest] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            XCTAssertEqual(transport, .directGitHub)
            if let req = IncidentFeedbackRequest.decode(data) {
                sentRequests.append(req)
            }
            finish(.confirmed)
        }

        let incident = ErrorIncident(kind: .renderer, source: .quicklook, stage: "q26-06")
        let draft = IncidentDraft(incident)

        // Start report on main thread — MUST return immediately without waiting for blocked plist read!
        let start = ProcessInfo.processInfo.systemUptime
        ErrorFeedback.report(draft, review: false)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(elapsed, 0.05, "ErrorFeedback.report must never block the main thread on preference I/O")

        // Verify main-queue sentinel runs while plist read is blocked.
        var sentinelRan = false
        DispatchQueue.main.async { sentinelRan = true }
        XCTAssertEqual(readerBlocked.wait(timeout: .now() + 2.0), .success)
        pumpMainRunLoop(until: 0.04) { sentinelRan }
        XCTAssertTrue(sentinelRan, "Main queue must stay responsive while preference read is blocked")

        // Let the 80ms preference timeout settle -> sends ONCE with trackReplies=false.
        pumpMainRunLoop(until: 0.5) { sentRequests.count == 1 }
        XCTAssertEqual(sentRequests.count, 1)
        XCTAssertEqual(sentRequests[0].trackReplies, false, "Timed-out preference verification must default to trackReplies=false")

        // Release blocked disk read -> MUST NOT launch a duplicate form!
        releaseReader.signal()
        pumpMainRunLoop(until: 0.15)
        XCTAssertEqual(sentRequests.count, 1, "Releasing a late blocked preference read must not launch a duplicate form")

        // Part B (Q26-09): Cold deferred store with persisted false + transient read failure ->
        // trackReplies=false and ZERO tracking marker writes; compare verified-missing & known-enabled!
        let coldPlist = isolation.rootDirectory.appendingPathComponent("q26-09-cold.plist")
        try updatedData.write(to: coldPlist, options: .atomic)
        let coldStore = SharedPreferenceStore(fileURL: coldPlist, alwaysReload: true, deferInitialDiskLoad: true)
        coldStore.diskDataReaderForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        let coldPrefs = AppearancePreference(sharedStore: coldStore, localStore: makeIsolatedDefaults(), migrateFromAppGroup: false, reportSaveFailures: false, useCachedInitialRead: true)
        ErrorFeedback.preferenceProvider = { coldPrefs }

        let markerDir = isolation.rootDirectory.appendingPathComponent("q26-09-markers", isDirectory: true)
        try FileManager.default.createDirectory(at: markerDir, withIntermediateDirectories: true)
        let launcher = DirectFeedbackIssueLauncher(coordinator: FeedbackHandoffBrokerCoordinator(ttl: 60))
        var markerWrites = 0
        var coldTrackValue: Bool? = nil
        let coldExp = expectation(description: "cold transient read settled")
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, _, finish in
            coldTrackValue = IncidentFeedbackRequest.decode(data)?.trackReplies
            launcher.launchWithStatus(
                requestData: data,
                opener: { _ in true },
                persistMarker: { reg in
                    markerWrites += 1
                    return (try? reg.persist(in: markerDir)) != nil
                },
                reply: { status in
                    finish(status == .confirmed ? .confirmed : .failed)
                    coldExp.fulfill()
                }
            )
        }
        ErrorFeedback.report(IncidentDraft(ErrorIncident(kind: .mermaid, source: .quicklook, stage: "q26-09")), review: false)
        wait(for: [coldExp], timeout: 3.0)
        XCTAssertEqual(coldTrackValue, false, "Cold transient read failure must not override opt-out")
        XCTAssertEqual(markerWrites, 0, "Zero tracking markers may be written when preference read failed")

        // Control: verified missing plist file -> default true; explicit true -> true.
        let missingPlist = isolation.rootDirectory.appendingPathComponent("q26-09-absent.plist")
        let absentStore = SharedPreferenceStore(fileURL: missingPlist, alwaysReload: true, deferInitialDiskLoad: true)
        let absentPrefs = AppearancePreference(sharedStore: absentStore, localStore: makeIsolatedDefaults(), migrateFromAppGroup: false, reportSaveFailures: false, useCachedInitialRead: true)
        ErrorFeedback.preferenceProvider = { absentPrefs }
        var absentTrack: Bool? = nil
        let absentExp = expectation(description: "verified missing settled")
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, _, finish in
            absentTrack = IncidentFeedbackRequest.decode(data)?.trackReplies
            finish(.confirmed)
            absentExp.fulfill()
        }
        ErrorFeedback.report(IncidentDraft(ErrorIncident(kind: .mermaid, source: .quicklook, stage: "q26-09-absent")), review: false)
        wait(for: [absentExp], timeout: 3.0)
        XCTAssertEqual(absentTrack, true, "Verified-missing preference file preserves default tracking=true")
    }

    // MARK: - Q26-07: Cold preparation before first view access binds document token for renderer feedback overlays

    func testQ26_07_ColdPrepareBindsDocumentTokenForRendererFeedbackFailuresAndTrackingWarnings() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = { true }

        let vc = makeIsolatedPreviewController()
        // Intentionally do NOT access `vc.view` before calling `preparePreviewOfFile`!
        XCTAssertFalse(vc.isViewLoaded)

        let docA = isolation.rootDirectory.appendingPathComponent("q26-07-a.md")
        try "```mermaid\ngraph TD\n```\n".write(to: docA, atomically: true, encoding: .utf8)
        let prepA = expectation(description: "cold prepare A")
        vc.preparePreviewOfFile(at: docA) { err in
            XCTAssertNil(err)
            prepA.fulfill()
        }
        wait(for: [prepA], timeout: 5.0)
        XCTAssertTrue(vc.isViewLoaded)
        XCTAssertNotNil(IncidentNotice.documentToken(for: vc.view), "Cold preparation must bind document token on view load")

        let genA = vc.currentFeedbackScopeForTesting
        // Record an inline mermaid error on document A.
        vc.handleErrorFeedbackForTesting([
            "action": "record",
            "kind": "mermaid",
            "generation": genA,
            "id": "1",
        ])

        // 1. Report fails -> fallback overlay MUST mount on vc.view!
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in finish(.failed) }
        vc.handleErrorFeedbackForTesting(["action": "report", "kind": "mermaid", "generation": genA, "id": "1"])
        pumpMainRunLoop(until: 0.3) { vc.currentAllNoticesForTesting().contains { $0.isFallbackOverlay } }
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.isFallbackOverlay }, "Failed inline report on cold-prepared doc must mount fallback overlay")

        // 2. Review times out -> fallback overlay MUST mount!
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in finish(.unconfirmedTimeout) }
        vc.handleErrorFeedbackForTesting(["action": "inspect", "kind": "mermaid", "generation": genA, "id": "1"])
        pumpMainRunLoop(until: 0.3) { vc.currentAllNoticesForTesting().contains { $0.isFallbackOverlay } }
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.isFallbackOverlay })

        // 3. Report returns confirmedTrackingPending -> tracking-pending warning overlay MUST mount!
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in finish(.confirmedTrackingPending) }
        vc.handleErrorFeedbackForTesting(["action": "report", "kind": "mermaid", "generation": genA, "id": "1"])
        pumpMainRunLoop(until: 0.3) { vc.currentAllNoticesForTesting().contains { $0.isFallbackOverlay } }
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.isFallbackOverlay })

        // 4. Switch to document B and fire a delayed failure callback from document A -> MUST NOT mount on B!
        var delayedCallback: ((SearchLaunchOutcome) -> Void)? = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, finish in delayedCallback = finish }
        vc.handleErrorFeedbackForTesting(["action": "report", "kind": "mermaid", "generation": genA, "id": "1"])
        XCTAssertNotNil(delayedCallback)

        let docB = isolation.rootDirectory.appendingPathComponent("q26-07-b.md")
        try "# Doc B\n".write(to: docB, atomically: true, encoding: .utf8)
        let prepB = expectation(description: "prepare B")
        vc.preparePreviewOfFile(at: docB) { err in
            XCTAssertNil(err)
            prepB.fulfill()
        }
        wait(for: [prepB], timeout: 5.0)
        delayedCallback?(.failed)
        pumpMainRunLoop(until: 0.1)
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains { $0.isFallbackOverlay }, "Old document callback must not mount on new document")
        vc.viewWillDisappear()
    }

    // MARK: - Q26-08: Unchanged materials retry shares operationID; diagnostics toggle mints fresh ID

    func testQ26_08_MaterialsRetryPreservesOperationIDWhenUnchangedAndUpdatesOnDiagnosticsToggle() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.confirmPrepareMaterialsForTesting = { true }

        let incident = ErrorIncident(kind: .fileRead, source: .quicklook, stage: "open")
        let draft = IncidentDraft(incident)
        // Fresh draft starts with empty notes!
        XCTAssertEqual(draft.notes, "")
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: "# snippet", originalURL: nil, provenance: "test", mode: "sample")

        var capturedRequests: [IncidentFeedbackRequest] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            XCTAssertEqual(transport, .hostMaterials)
            if let req = IncidentFeedbackRequest.decode(data) {
                capturedRequests.append(req)
            }
            finish(.unconfirmedTimeout)
        }

        // First attempt (notes start empty -> frozen default notes before first attempt).
        ErrorFeedback.prepareMaterials(draft)
        let win = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(win)
        XCTAssertEqual(capturedRequests.count, 1)
        let opID1 = try XCTUnwrap(capturedRequests[0].operationID)

        // Click Continue in FluxMarkdown WITHOUT editing anything -> MUST share exact same opID1!
        win.clickHostHandoffRetryForTesting()
        XCTAssertEqual(capturedRequests.count, 2)
        XCTAssertEqual(capturedRequests[1].operationID, opID1, "Unchanged materials retry must share one operationID")
        XCTAssertEqual(capturedRequests[1].notes, capturedRequests[0].notes)
        XCTAssertEqual(capturedRequests[1].includeDiagnostics, true)

        // Toggle ONLY Include diagnostics checkbox -> MUST mint a NEW opID2 with includeDiagnostics=false!
        win.setIncludeDiagnosticsForTesting(false)
        win.clickHostHandoffRetryForTesting()
        XCTAssertEqual(capturedRequests.count, 3)
        XCTAssertNotEqual(capturedRequests[2].operationID, opID1, "Diagnostics-only toggle must mint a fresh operationID")
        XCTAssertEqual(capturedRequests[2].includeDiagnostics, false)
    }

    // MARK: - Q26-10: Shortening notes after 8,000-byte error restores Continue in FluxMarkdown

    func testQ26_10_ShorteningNotesRestoresContinueInFluxMarkdownForHostMaterials() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.confirmPrepareMaterialsForTesting = { true }

        let incident = ErrorIncident(kind: .renderer, source: .quicklook, stage: "display")
        let draft = IncidentDraft(incident)
        draft.notes = "Initial"
        draft.materialContext = FeedbackMaterialContext(document: nil, sample: "# sample", originalURL: nil, provenance: "test", mode: "sample")

        var sentCount = 0
        var nextOutcome: SearchLaunchOutcome = .failed
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, finish in
            XCTAssertEqual(transport, .hostMaterials)
            sentCount += 1
            finish(nextOutcome)
        }

        // Trigger initial failed hostMaterials handoff -> opens fallback editor with Continue in FluxMarkdown.
        ErrorFeedback.prepareMaterials(draft)
        let win = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: incident.id))
        openedWindows.append(win)
        XCTAssertEqual(sentCount, 1)
        XCTAssertFalse(win.hostHandoffRetryButtonForTesting.isHidden)

        // Enter 8,001 ASCII chars and click Continue in FluxMarkdown -> rejected locally, sends NOTHING.
        win.simulateNotesEditForTesting(String(repeating: "a", count: 8001))
        win.clickHostHandoffRetryForTesting()
        XCTAssertEqual(sentCount, 1, "Over-limit local validation must not send anything")
        XCTAssertTrue(win.statusTextForTesting.contains("8,000"))

        // Shorten text back within limit -> Continue in FluxMarkdown MUST reappear and send ONCE to .hostMaterials!
        win.simulateNotesEditForTesting("Shortened valid description")
        XCTAssertFalse(win.hostHandoffRetryButtonForTesting.isHidden, "Shortening notes must restore Continue in FluxMarkdown")
        nextOutcome = .confirmed
        win.clickHostHandoffRetryForTesting()
        XCTAssertEqual(sentCount, 2, "Corrected draft must dispatch once to .hostMaterials")
        XCTAssertTrue(win.hostHandoffRetryButtonForTesting.isHidden, "Confirmed retry clears host failure banner")
    }

    // MARK: - Q26-11: Partial zero-origin Follow capture is classified as leading excerpt (.head), not .full

    func testQ26_11_PartialZeroOriginFollowCaptureReportsHeadScopeInsteadOfFull() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let docURL = isolation.rootDirectory.appendingPathComponent("q26-11-grow.md")
        let initialBody = "```mermaid\ngraph TD\n```\n"
        try initialBody.write(to: docURL, atomically: true, encoding: .utf8)

        // 1. Append to file right after the verified small-file read completes (before final post-read
        //    fstat stability check) so `observedPostReadSize > displayedEndByte` on a zero-origin capture.
        let grownSnap = try PreviewFileReader.readTail(
            docURL,
            window: 2 * 1024 * 1024,
            beforePostReadStabilityCheckForTesting: {
                if let handle = try? FileHandle(forWritingTo: docURL) {
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: Data("\nAppended after open\n".utf8))
                    try? handle.close()
                }
            }
        )
        XCTAssertEqual(grownSnap.startByte, 0)
        XCTAssertNotNil(grownSnap.observedPostReadSize)
        XCTAssertLessThan(grownSnap.displayedEndByte, grownSnap.observedPostReadSize ?? 0)

        let vc = makeIsolatedPreviewController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)
        vc.prepareFileReaderForTesting = { _, _, _ in grownSnap }
        vc.asyncScriptRunnerForTesting = { _, done in
            DispatchQueue.main.async { done(.success(["status": ["status": "completed"]])) }
        }

        let prepExp = expectation(description: "prepare grown follow snap")
        vc.preparePreviewOfFile(at: docURL) { err in XCTAssertNil(err); prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        pumpMainRunLoop(until: 1.0) { vc.hasCommittedPreviewForTesting }

        var transferred: IncidentDocumentTransfer? = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            XCTAssertEqual(transport, .hostDocumentReview)
            transferred = IncidentDocumentTransfer.decode(data)
            finish(.confirmed)
        }
        let gen = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "mermaid", "generation": gen, "id": "1"])
        vc.handleErrorFeedbackForTesting(["action": "inspect", "kind": "mermaid", "generation": gen, "id": "1"])
        let transfer = try XCTUnwrap(transferred)
        XCTAssertEqual(transfer.windowScope, .head, "Zero-origin Follow capture ending before observed file size must be .head, not .full")

        // Verify host draft title and ZIP manifest both carry `.head`!
        let hostDraft = IncidentDraft(transfer.request.incident)
        hostDraft.materialContext = FeedbackMaterialContext(
            document: transfer.document,
            sample: transfer.sample,
            originalURL: nil,
            provenance: "captured-quicklook-render-input",
            displayName: transfer.displayName,
            startLineOffset: transfer.startLineOffset ?? 0,
            sourceFormat: transfer.sourceFormat ?? .markdown,
            windowScope: transfer.windowScope ?? .full,
            startLineUnknown: transfer.startLineUnknown ?? false
        )
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        let win = IncidentReportWindow(draft: hostDraft)
        openedWindows.append(win)
        XCTAssertEqual(win.includeDocumentTitleForTesting, ErrorFeedback.text("Include captured preview excerpt (beginning)"))

        // 2. Trimmed partial UTF-8 trailing scalar at zero origin -> ALSO `.head`!
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let utf8PartialURL = isolation.rootDirectory.appendingPathComponent("q26-11-utf8.md")
        try (Data("Hello ".utf8) + Data([0xE4, 0xB8])).write(to: utf8PartialURL) // incomplete 3-byte UTF-8 sequence
        let utf8PartialSnap = try PreviewFileReader.readTail(utf8PartialURL, window: 2 * 1024 * 1024, preferredEncoding: .utf8)
        XCTAssertTrue(utf8PartialSnap.hasIncompleteTrailingSequence)
        XCTAssertEqual(utf8PartialSnap.startByte, 0)

        vc.prepareFileReaderForTesting = { _, _, _ in utf8PartialSnap }
        let prepPartial = expectation(description: "prepare partial utf8")
        vc.preparePreviewOfFile(at: utf8PartialURL) { err in XCTAssertNil(err); prepPartial.fulfill() }
        wait(for: [prepPartial], timeout: 5.0)
        pumpMainRunLoop(until: 1.0) { vc.hasCommittedPreviewForTesting }
        transferred = nil
        let genPartial = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "mermaid", "generation": genPartial, "id": "2"])
        vc.handleErrorFeedbackForTesting(["action": "inspect", "kind": "mermaid", "generation": genPartial, "id": "2"])
        XCTAssertEqual(transferred?.windowScope, .head, "Zero-origin capture with trimmed partial UTF-8 scalar must be .head")

        // 3. Complete control file -> `.full`!
        let completeURL = isolation.rootDirectory.appendingPathComponent("q26-11-complete.md")
        try "# Complete\n".write(to: completeURL, atomically: true, encoding: .utf8)
        let completeSnap = try PreviewFileReader.readTail(completeURL, window: 2 * 1024 * 1024)
        vc.prepareFileReaderForTesting = { _, _, _ in completeSnap }
        let prepComplete = expectation(description: "prepare complete")
        vc.preparePreviewOfFile(at: completeURL) { err in XCTAssertNil(err); prepComplete.fulfill() }
        wait(for: [prepComplete], timeout: 5.0)
        pumpMainRunLoop(until: 1.0) { vc.hasCommittedPreviewForTesting }
        transferred = nil
        let genComplete = vc.currentFeedbackScopeForTesting
        vc.handleErrorFeedbackForTesting(["action": "record", "kind": "mermaid", "generation": genComplete, "id": "3"])
        vc.handleErrorFeedbackForTesting(["action": "inspect", "kind": "mermaid", "generation": genComplete, "id": "3"])
        XCTAssertEqual(transferred?.windowScope, .full, "Complete control file must stay .full")
        vc.viewWillDisappear()
    }

    // MARK: - Q26-12: GitHub repository link distinguishes unconfirmed timeout from definite failure

    func testQ26_12_GitHubLinkDistinguishesUnconfirmedTimeoutFromFailureAndSettlesOnce() throws {
        let vc = makeIsolatedPreviewController()
        _ = vc.view
        let docURL = isolation.rootDirectory.appendingPathComponent("q26-12.md")
        try "# Link test\n".write(to: docURL, atomically: true, encoding: .utf8)
        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: docURL) { err in XCTAssertNil(err); prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)

        // 1. Unconfirmed timeout + late duplicate callback -> ONE unconfirmed presentation, Copy Link preserved.
        vc.githubRepositoryOutcomeOpenerForTesting = { done in
            done(.unconfirmedTimeout)
            done(.failed) // late second callback must be ignored!
        }
        vc.triggerLinkClickForTesting(GitHubStar.repository.absoluteString)
        pumpMainRunLoop(until: 0.2)
        XCTAssertEqual(vc.lastToastMessageForTesting, NSLocalizedString("Opening GitHub was not confirmed", comment: ""))
        let browserNotices = vc.currentAllNoticesForTesting().filter { $0.failureKind == .browser }
        XCTAssertEqual(browserNotices.count, 1)
        XCTAssertEqual(browserNotices[0].primaryRecoveryTitleForTesting, ErrorFeedback.text("Copy Link"))
        XCTAssertEqual(browserNotices[0].incidentForTesting.stage, "github-open")

        // 2. Definite failure -> shows "Could not open GitHub".
        vc.githubRepositoryOutcomeOpenerForTesting = { done in done(.failed) }
        vc.triggerLinkClickForTesting(GitHubStar.repository.absoluteString)
        pumpMainRunLoop(until: 0.2)
        XCTAssertEqual(vc.lastToastMessageForTesting, NSLocalizedString("Could not open GitHub", comment: ""))

        // 3. Confirmed success -> mounts no new browser notice.
        let doc2 = isolation.rootDirectory.appendingPathComponent("q26-12-ok.md")
        try "# OK\n".write(to: doc2, atomically: true, encoding: .utf8)
        let prep2 = expectation(description: "prepare 2")
        vc.preparePreviewOfFile(at: doc2) { err in XCTAssertNil(err); prep2.fulfill() }
        wait(for: [prep2], timeout: 5.0)
        vc.githubRepositoryOutcomeOpenerForTesting = { done in done(.confirmed) }
        vc.triggerLinkClickForTesting(GitHubStar.repository.absoluteString)
        pumpMainRunLoop(until: 0.1)
        XCTAssertTrue(vc.currentAllNoticesForTesting().filter { $0.failureKind == .browser }.isEmpty)
        vc.viewWillDisappear()
    }

    // MARK: - Q26-13: Broker coalesces duplicate reply-tracking drains during slow storage

    func testQ26_13_BrokerCoalescesDuplicateReplyTrackingDrainsAndRevalidatesOnSerialQueue() throws {
        let launcher = DirectFeedbackIssueLauncher(
            coordinator: FeedbackHandoffBrokerCoordinator(ttl: 60),
            maxPendingRegistrations: 4
        )
        launcher.markerWaitTimeoutForTesting = 0.05
        launcher.maxAutoRetryAttempts = 0 // disable background timer so we test opportunistic drains deterministically

        let incA = ErrorIncident(kind: .mermaid, source: .quicklook, stage: "q26-13-a")
        var reqA = IncidentFeedbackRequest(incident: incA, includeDiagnostics: false, notes: "A")
        reqA.operationID = UUID()
        reqA.trackReplies = true
        let dataA = try JSONEncoder().encode(reqA)

        // 1. Let marker A fail once so it enters `failedRegistrations`.
        let failAExp = expectation(description: "initial A fail")
        launcher.launchWithStatus(
            requestData: dataA,
            opener: { _ in true },
            persistMarker: { _ in false },
            onMarkerPersistenceFinished: { ok in
                XCTAssertFalse(ok)
                failAExp.fulfill()
            },
            reply: { _ in }
        )
        wait(for: [failAExp], timeout: 2.0)
        XCTAssertEqual(launcher.pendingFailedRegistrationCount, 1)

        // 2. Gate the first retry of A on registrationIOQueue; enqueue 5 extra drains + fresh report B while blocked!
        let gateEntered = DispatchSemaphore(value: 0)
        let releaseGate = DispatchSemaphore(value: 0)
        let countLock = NSLock()
        var writesForA = 0
        var writesForB = 0

        let firstDrainExp = expectation(description: "first drain done")
        launcher.retryPendingRegistrations(persistMarker: { reg in
            if reg.incidentID == incA.id {
                countLock.lock(); writesForA += 1; countLock.unlock()
                gateEntered.signal()
                _ = releaseGate.wait(timeout: .now() + 5.0)
                return true
            }
            return true
        }, completion: { persisted, remaining in
            XCTAssertEqual(persisted, 1)
            XCTAssertEqual(remaining, 0)
            firstDrainExp.fulfill()
        })

        XCTAssertEqual(gateEntered.wait(timeout: .now() + 2.0), .success)

        // Enqueue 5 more drains while A's retry is still blocked -> MUST coalesce with ZERO duplicate writes!
        var extraDrainCompletions = 0
        let extraGroup = DispatchGroup()
        for _ in 0..<5 {
            extraGroup.enter()
            launcher.retryPendingRegistrations(persistMarker: { reg in
                if reg.incidentID == incA.id {
                    countLock.lock(); writesForA += 1; countLock.unlock()
                }
                return true
            }, completion: { _, _ in
                countLock.lock(); extraDrainCompletions += 1; countLock.unlock()
                extraGroup.leave()
            })
        }

        // Launch a fresh registration B while A is finishing -> must complete promptly once A releases!
        let incB = ErrorIncident(kind: .math, source: .quicklook, stage: "q26-13-b")
        var reqB = IncidentFeedbackRequest(incident: incB, includeDiagnostics: false, notes: "B")
        reqB.operationID = UUID()
        reqB.trackReplies = true
        let dataB = try JSONEncoder().encode(reqB)
        let persistedBExp = expectation(description: "fresh B persisted")
        launcher.launchWithStatus(
            requestData: dataB,
            opener: { _ in true },
            persistMarker: { reg in
                if reg.incidentID == incB.id {
                    countLock.lock(); writesForB += 1; countLock.unlock()
                }
                return true
            },
            onMarkerPersistenceFinished: { ok in
                XCTAssertTrue(ok)
                persistedBExp.fulfill()
            },
            reply: { _ in }
        )

        // Release A's single retry returning true.
        releaseGate.signal()
        wait(for: [firstDrainExp, persistedBExp], timeout: 3.0)
        XCTAssertEqual(extraGroup.wait(timeout: .now() + 3.0), .success)

        countLock.lock()
        let finalA = writesForA
        let finalB = writesForB
        let finalDrains = extraDrainCompletions
        countLock.unlock()
        XCTAssertEqual(finalA, 1, "Marker A must be written strictly ONCE even after 5 overlapping drains")
        XCTAssertEqual(finalB, 1, "Fresh registration B must process promptly and persist once")
        XCTAssertEqual(finalDrains, 5, "All coalesced drain waiters must settle cleanly")
        XCTAssertEqual(launcher.trackingState(for: incA.id), .persisted)
        XCTAssertEqual(launcher.trackingState(for: incB.id), .persisted)
    }

    // MARK: - Q26-14: Partial AXChildren fetch after positive count yields inconclusive-scan (exit 5)

    func testQ26_14_PartialAXChildrenFetchAfterPositiveCountYieldsInconclusiveScan() {
        let validID = QuickLookShortcutIdentity.identifier(for: UUID())
        let authOK: (pid_t) -> (Bool, String, Bool) = { _ in (true, "com.xykong.Markdown.QuickLook", true) }

        func runWithSliceResult(
            sliceError: Int32,
            sliceElements: [Int]?
        ) -> QuickLookShortcutProbeScanner.ScanReport {
            QuickLookShortcutProbeScanner.scanWithBudget(
                rootID: 0,
                maxNodes: 64,
                maxDepth: 6,
                finderPID: 100,
                permissionGranted: true,
                isDeadlineExceeded: { false },
                isFocusUnchanged: { true },
                inspectNode: { nodeID, budget in
                    if nodeID == 0 {
                        // Root has two children: child 1 is the verified button, child 2 is a mutating group.
                        return .init(role: "AXWindow", children: [1, 2])
                    }
                    if nodeID == 1 {
                        return .init(role: "AXButton", identifier: validID, hasPressAction: true, pid: 200)
                    }
                    // Node 2 reports positive childCount=2, then slice returns the test error/short array.
                    let resolved = QuickLookShortcutProbeScanner.resolveChildrenSlice(
                        countErrorCode: 0,
                        childCount: 2,
                        budget: budget,
                        fetchSlice: { _ in (sliceError, sliceElements) }
                    )
                    return .init(
                        role: "AXGroup",
                        children: resolved.children,
                        childrenTruncatedByNodeCap: resolved.truncatedByNodeCap,
                        childrenTruncatedByDepthCap: resolved.truncatedByDepthCap,
                        axErrorOccurred: resolved.axErrorOccurred
                    )
                },
                authenticatePID: authOK
            )
        }

        // 1. `.noValue` (-25212) after positive child count -> inconclusive-scan (exit 5).
        let noValueReport = runWithSliceResult(sliceError: -25212, sliceElements: nil)
        XCTAssertEqual(noValueReport.status, "inconclusive-scan")
        XCTAssertEqual(noValueReport.exitCode, 5)
        XCTAssertGreaterThan(noValueReport.axErrorCount, 0)

        // 2. `.success` (0) with missing/non-typed nil array -> inconclusive-scan (exit 5).
        let nilArrayReport = runWithSliceResult(sliceError: 0, sliceElements: nil)
        XCTAssertEqual(nilArrayReport.status, "inconclusive-scan")
        XCTAssertEqual(nilArrayReport.exitCode, 5)

        // 3. `.success` (0) returning only 1 child when 2 were requested -> inconclusive-scan (exit 5).
        let shortArrayReport = runWithSliceResult(sliceError: 0, sliceElements: [3])
        XCTAssertEqual(shortArrayReport.status, "inconclusive-scan")
        XCTAssertEqual(shortArrayReport.exitCode, 5)

        // 4. Control: complete 2-child slice with no errors -> verified-target (exit 0).
        let completeReport = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 0,
            maxNodes: 64,
            maxDepth: 6,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            isFocusUnchanged: { true },
            inspectNode: { nodeID, budget in
                if nodeID == 0 { return .init(role: "AXWindow", children: [1, 2]) }
                if nodeID == 1 { return .init(role: "AXButton", identifier: validID, hasPressAction: true, pid: 200) }
                if nodeID == 2 {
                    let resolved = QuickLookShortcutProbeScanner.resolveChildrenSlice(
                        countErrorCode: 0,
                        childCount: 2,
                        budget: budget,
                        fetchSlice: { _ in (0, [3, 4]) }
                    )
                    return .init(role: "AXGroup", children: resolved.children, axErrorOccurred: resolved.axErrorOccurred)
                }
                // Leaf nodes with childCount == 0 stay valid!
                let leaf = QuickLookShortcutProbeScanner.resolveChildrenSlice(
                    countErrorCode: 0,
                    childCount: 0,
                    budget: budget,
                    fetchSlice: { _ in (0, [] as [Int]) }
                )
                return .init(role: "AXStaticText", children: leaf.children, axErrorOccurred: leaf.axErrorOccurred)
            },
            authenticatePID: authOK
        )
        XCTAssertEqual(completeReport.status, "verified-target")
        XCTAssertEqual(completeReport.exitCode, 0)
        XCTAssertEqual(completeReport.axErrorCount, 0)
    }

    // MARK: - Q26-15: Reading time resumes after a selection-deferred update is cancelled

    private final class OfflineTelemetryURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
        override func stopLoading() {}
    }

    func testQ26_15_ReadingTimeResumesAfterSelectionDeferredCancellationWithoutRecountingView() throws {
        let telemetryDir = isolation.rootDirectory.appendingPathComponent("q26-15-telemetry", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineTelemetryURLProtocol.self]
        let telemetry = UsageTelemetry(directory: telemetryDir, configuration: config)
        let enabledExp = expectation(description: "enable telemetry")
        telemetry.setEnabledAsync(true) { ok in
            XCTAssertTrue(ok)
            enabledExp.fulfill()
        }
        wait(for: [enabledExp], timeout: 3.0)
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        var initialInstallID = ""
        let primeExp = expectation(description: "prime cached snapshot")
        telemetry.readSnapshotAsync { snap in
            initialInstallID = snap?.installationID ?? ""
            primeExp.fulfill()
        }
        wait(for: [primeExp], timeout: 3.0)
        XCTAssertFalse(initialInstallID.isEmpty)
        telemetry.markDisclosed(for: initialInstallID)
        telemetry.drainQueueForTesting()
        let primeExp2 = expectation(description: "prime disclosed snapshot")
        telemetry.readSnapshotAsync { _ in primeExp2.fulfill() }
        wait(for: [primeExp2], timeout: 3.0)

        let vc = makeIsolatedPreviewController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.injectUsageTelemetryForTesting(telemetry, clock: { baseNow })
        vc.setUsageHostVisibleForTesting(true)
        vc.setWebViewLoadedForTesting(true)
        vc.renderTimeoutIntervalForTesting = 0.06
        vc.selectionProbeTimeoutForTesting = 0.2
        vc.maxSelectionDeferralCyclesForTesting = 1

        let docURL = isolation.rootDirectory.appendingPathComponent("q26-15.md")
        try "# Original\n".write(to: docURL, atomically: true, encoding: .utf8)

        var renderCount = 0
        vc.asyncScriptRunnerForTesting = { _, done in
            renderCount += 1
            if renderCount == 1 {
                DispatchQueue.main.async { done(.success(["status": ["status": "completed"]])) }
            }
            // Render #2 stays deferred while user holds selection.
        }
        vc.evalScriptRunnerForTesting = { script, done in
            if script.contains("quickLookFollowStatus") {
                done(["paused": false, "selected": true, "copying": false], nil)
            } else if script.contains("cancelPendingRender") {
                done(["cancelled": true, "committed": false], nil)
            } else {
                done(nil, nil)
            }
        }

        let prepExp = expectation(description: "prepare doc")
        vc.preparePreviewOfFile(at: docURL) { err in XCTAssertNil(err); prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        pumpMainRunLoop(until: 1.0) { vc.hasCommittedPreviewForTesting && vc.isUsageReadyForTesting }
        XCTAssertTrue(vc.isUsageReadyForTesting)

        // Count initial reading second.
        vc.simulateUsageTickForTesting(seconds: 1, now: baseNow.addingTimeInterval(1))
        telemetry.drainQueueForTesting()
        let countersURL = telemetryDir.appendingPathComponent("counters.json")
        let beforeState = try JSONDecoder().decode(UsageTelemetryState.self, from: try Data(contentsOf: countersURL))
        let viewsBeforeCancel = beforeState.buckets.reduce(0) { $0 + $1.documents_viewed }
        XCTAssertEqual(viewsBeforeCancel, 1)

        // Externally modify file -> triggers selection-deferred replacement -> cancels non-destructively.
        try "# Modified externally\n".write(to: docURL, atomically: true, encoding: .utf8)
        vc.triggerAutoPollReloadForTesting()
        pumpMainRunLoop(until: 1.5) {
            vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "selection-deferred" }
        }
        XCTAssertTrue(vc.isUsageReadyForTesting, "Non-destructive selection-deferred cancellation must restore usage readiness on retained visible page")

        // Dismiss the reload notice and deliver unchanged poll + reading ticks -> seconds MUST resume with ZERO extra views!
        for notice in vc.currentAllNoticesForTesting() {
            notice.triggerCloseForTesting()
        }
        vc.triggerPollUnchangedCheckForTesting()
        pumpMainRunLoop(until: 0.1)
        for offset in 2...17 {
            vc.simulateUsageTickForTesting(seconds: 1, now: baseNow.addingTimeInterval(Double(offset)))
        }
        vc.setUsageHostVisibleForTesting(false) // flushes pending seconds
        telemetry.drainQueueForTesting()
        let decodedState = try JSONDecoder().decode(UsageTelemetryState.self, from: try Data(contentsOf: countersURL))
        let totalSeconds = decodedState.buckets.reduce(0) { $0 + $1.active_seconds }
        let totalViews = decodedState.buckets.reduce(0) { $0 + $1.documents_viewed }
        XCTAssertGreaterThanOrEqual(totalSeconds, 16, "Reading seconds must continue accumulating after selection-deferred cancellation")
        XCTAssertEqual(totalViews, 1, "Restoring readiness on retained page must NOT double-count a view")
        vc.viewWillDisappear()
    }

    // MARK: - Q26-16: Swift collector strips fragment consistently for percent-encoded SVG extensions

    func testQ26_16_CollectorStripsFragmentForPercentEncodedSVGExtensionsWhileKeepingEncodedHash() throws {
        XCTAssertEqual(MarkdownImageDataCollector.stripLocalImageSuffix("map.svg#detail"), "map.svg")
        XCTAssertEqual(MarkdownImageDataCollector.stripLocalImageSuffix("map%2Esvg#detail"), "map%2Esvg")
        XCTAssertEqual(MarkdownImageDataCollector.stripLocalImageSuffix("map.%73vg#detail"), "map.%73vg")
        XCTAssertEqual(MarkdownImageDataCollector.stripLocalImageSuffix("chart%231%2Esvg#detail"), "chart%231%2Esvg")
        XCTAssertEqual(MarkdownImageDataCollector.stripLocalImageSuffix("chart%231.png"), "chart%231.png")
        // Multi-byte UTF-8 prefix where the 15-byte tail slice lands mid-escape must STILL strip `#detail`!
        XCTAssertEqual(MarkdownImageDataCollector.stripLocalImageSuffix("%E5%9B%BE%E8%A1%A8%2Esvg#detail"), "%E5%9B%BE%E8%A1%A8%2Esvg")

        let dir = isolation.rootDirectory.appendingPathComponent("q26-16", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let svgURL = dir.appendingPathComponent("map.svg")
        try "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 100 100\"><view id=\"detail\" viewBox=\"10 10 20 20\"/></svg>".write(to: svgURL, atomically: true, encoding: .utf8)
        let mdURL = dir.appendingPathComponent("doc.md")
        let md = "<img src=\"map%2Esvg#detail\">\n<img src=\"map.%73vg#detail\">\n"
        try md.write(to: mdURL, atomically: true, encoding: .utf8)

        let analysis = MarkdownImageDataCollector.analyze(from: mdURL, content: md, readableRoots: [dir])
        XCTAssertEqual(analysis.inlinePayload.assets.count, 1)
        XCTAssertNotNil(analysis.inlinePayload.aliases["map%2Esvg#detail"])
        XCTAssertNotNil(analysis.inlinePayload.aliases["map%2Esvg"])
        XCTAssertNotNil(analysis.inlinePayload.aliases["map.%73vg#detail"])
        XCTAssertNotNil(analysis.inlinePayload.aliases["map.%73vg"])
    }

    // MARK: - Q26-17: Open Recent removes replaced alias from overflow during concurrent rename

    func testQ26_17_RecentHistoryRemovesReplacedAliasFromOverflowDuringConcurrentRename() {
        let defaults = makeIsolatedDefaults()
        let history = RecentDocumentHistory(defaults: defaults, limit: 3)
        let urlA = URL(fileURLWithPath: "/tmp/r26-a.md")
        let urlAPrime = URL(fileURLWithPath: "/tmp/r26-a-prime.md")
        let urlB = URL(fileURLWithPath: "/tmp/r26-b.md")
        let urlAliasT = URL(fileURLWithPath: "/tmp/r26-alias-t.md")

        history.record(urlAliasT)
        history.record(urlB)
        history.record(urlA)
        XCTAssertEqual(history.urls, [urlA, urlB, urlAliasT])

        let probeEntered = DispatchSemaphore(value: 0)
        let releaseMoveProbe = DispatchSemaphore(value: 0)
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            probeEntered.signal()
            _ = releaseMoveProbe.wait(timeout: .now() + 5.0)
            return true
        }

        // Start mounted rename A -> A' (displaces T into overflow).
        let moveDone = expectation(description: "rename probe finished")
        history.recordMountedDocumentURLChange(from: urlA, to: urlAPrime) {
            moveDone.fulfill()
        }
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(history.urls, [urlAPrime, urlA, urlB])

        // Finish alias open replacing T with B BEFORE rename probe returns!
        history.record(urlB, replacing: urlAliasT)

        // Complete rename probe as true -> removes A; T MUST NOT be promoted back from overflow!
        releaseMoveProbe.signal()
        wait(for: [moveDone], timeout: 3.0)
        XCTAssertEqual(history.urls, [urlB, urlAPrime], "Replaced alias T must never return from overflow after concurrent rename")

        // Control: unrelated displaced item U MUST still return when NOT replaced!
        let history2 = RecentDocumentHistory(defaults: makeIsolatedDefaults(), limit: 3)
        let urlU = URL(fileURLWithPath: "/tmp/r26-u.md")
        history2.record(urlU)
        history2.record(urlB)
        history2.record(urlA)
        let probe2Entered = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            probe2Entered.signal()
            _ = release2.wait(timeout: .now() + 5.0)
            return true
        }
        let move2Done = expectation(description: "control rename done")
        history2.recordMountedDocumentURLChange(from: urlA, to: urlAPrime) {
            move2Done.fulfill()
        }
        XCTAssertEqual(probe2Entered.wait(timeout: .now() + 2.0), .success)
        history2.record(urlB) // NOT replacing U
        release2.signal()
        wait(for: [move2Done], timeout: 3.0)
        XCTAssertEqual(history2.urls, [urlB, urlAPrime, urlU], "Unrelated displaced item U must still backfill in order")
    }

    // MARK: - Q26-18: Unrelated feedback edit must not resurrect a finished comment cursor cleared on disk

    func testQ26_18_UnrelatedSessionEditDoesNotResurrectClearedCommentCursor() throws {
        let id1 = UUID()
        let id2 = UUID()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let tLater = Date(timeIntervalSince1970: 1_750_003_600)
        let sinceT0 = ISO8601DateFormatter().string(from: t0)

        var initial = FeedbackFollowUpState()
        initial.register(incident: id1, date: t0)
        initial.register(incident: id2, date: t0)
        try initial.associate(
            incident: id1,
            candidates: [FeedbackIssue(number: 101, title: "Issue 101", body: "", author: "alice", createdAt: t0)],
            manual: true
        )
        try initial.associate(
            incident: id2,
            candidates: [FeedbackIssue(number: 102, title: "Issue 102", body: "", author: "alice", createdAt: t0)],
            manual: true
        )
        let page3Cursor = FeedbackCommentCursor(
            sinceISO: sinceT0,
            nextPage: 3,
            maxScannedDate: t0.addingTimeInterval(600),
            maxScannedID: 55,
            lastPageLastCommentID: 55,
            scanGeneration: 1,
            overLimit: false,
            perPage: 100
        )
        initial.updateCommentCursor(incident: id1, issueNumber: 101, cursor: page3Cursor)

        let followFile = isolation.rootDirectory.appendingPathComponent("q26-18-follow.json")
        let initialData = try JSONEncoder().encode(initial)
        try initialData.write(to: followFile, options: .atomic)

        // Clone A and Clone B both load `initial` (with baseline `loadedCommentCursorsFromDisk[id1] = page3Cursor`).
        var cloneA = try XCTUnwrap(FeedbackFollowUpState.loadIfPresent(from: followFile))
        var cloneB = try XCTUnwrap(FeedbackFollowUpState.loadIfPresent(from: followFile))
        let loadedIDs: Set<UUID> = [id1, id2]
        let loadedPrimaries: [UUID: Int] = [id1: 101, id2: 102]
        let loadedCursors: [UUID: FeedbackCommentCursor] = [id1: page3Cursor]

        // Session A finishes page 3 of id1, clears cursor, and advances watermark to tLater.
        cloneA.updateCommentCursor(incident: id1, issueNumber: 101, cursor: nil)
        cloneA.advanceCommentScanWatermark(number: 101, maxDate: tLater, maxID: 99)
        let clearedMarker = FeedbackClearedCursorMarker(sinceISO: sinceT0, observedScanGeneration: 1)
        _ = try FeedbackFollowUpState.updateAtomically(at: followFile) { disk in
            try disk.mergeAtomicDelta(
                from: cloneA,
                loadedFromDisk: loadedIDs,
                untracked: [],
                loadedPrimariesFromDisk: loadedPrimaries,
                loadedCommentCursorsFromDisk: loadedCursors,
                clearedCommentCursors: [id1: clearedMarker],
                compact: false
            )
        }

        // Session B edits ONLY unrelated report id2 (e.g. merges a reply on #102) while still holding
        // the old loaded page3Cursor on id1 in memory!
        cloneB.merge(
            number: 102,
            replies: [FeedbackReply(id: 777, author: "maintainer", body: "Fixed", createdAt: tLater)],
            compact: false
        )
        _ = try FeedbackFollowUpState.updateAtomically(at: followFile) { disk in
            try disk.mergeAtomicDelta(
                from: cloneB,
                loadedFromDisk: loadedIDs,
                untracked: [],
                loadedPrimariesFromDisk: loadedPrimaries,
                loadedCommentCursorsFromDisk: loadedCursors,
                compact: false
            )
        }

        // Round-trip from disk: id1 MUST keep nil commentCursor AND later watermark tLater!
        let persisted = try XCTUnwrap(FeedbackFollowUpState.loadIfPresent(from: followFile))
        let rep1 = try XCTUnwrap(persisted.reports.first { $0.incident == id1 })
        let rep2 = try XCTUnwrap(persisted.reports.first { $0.incident == id2 })
        XCTAssertNil(rep1.commentCursor, "Unrelated session edit must not resurrect a finished comment cursor")
        XCTAssertEqual(rep1.lastScannedCommentDate, tLater)
        XCTAssertEqual(rep1.lastScannedCommentID, 99)
        XCTAssertEqual(rep2.replies.map(\.id), [777])

        // Verify next incremental comment request derives page=1 from `tLater - 1s`, NOT page 3 / `sinceT0`!
        let expectedSince = ISO8601DateFormatter().string(from: (rep1.effectiveLastReplyDate ?? t0).addingTimeInterval(-1))
        XCTAssertEqual(expectedSince, ISO8601DateFormatter().string(from: tLater.addingTimeInterval(-1)))
        XCTAssertNotEqual(expectedSince, sinceT0)
    }
}
