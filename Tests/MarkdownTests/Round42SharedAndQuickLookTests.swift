import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class QS42MockSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private let lock = NSLock()
    var responses: [URLResponse] = []
    var receivedData = Data()
    var finished = false
    var failedError: Error?

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    func didReceive(_ response: URLResponse) {
        lock.withLock { responses.append(response) }
    }

    func didReceive(_ data: Data) {
        lock.withLock { receivedData.append(data) }
    }

    func didFinish() {
        lock.withLock { finished = true }
    }

    func didFailWithError(_ error: Error) {
        lock.withLock { failedError = error }
    }
}

/// Isolated regression tests for Round 42 Wave R42-2 (Quick Look & Shared Core: F-01..F-21).
final class Round42SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []
    private var openedReportWindows: [IncidentReportWindow] = []
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r42-shared")
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.savePreservedConflictHookForTesting = nil
        PreviewFileReader.headChunkReaderForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.replacementConfirmationProviderForTesting = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.detachedSaveFailurePresenterForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        FeedbackMaterialContext.LineIndex.scanCountForTesting = 0
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for rwin in openedReportWindows {
            rwin.window?.isReleasedWhenClosed = false
            rwin.close()
        }
        openedReportWindows.removeAll()
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.savePreservedConflictHookForTesting = nil
        PreviewFileReader.headChunkReaderForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.replacementConfirmationProviderForTesting = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.detachedSaveFailurePresenterForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        FeedbackMaterialContext.LineIndex.scanCountForTesting = 0
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    private func makeIsolatedController() -> PreviewViewController {
        let vc = PreviewViewController()
        vc.appearancePreferences = isolation.preference
        vc.suppressRendererReadyForTesting = true
        return vc
    }

    private func makeRevision(size: UInt64 = 32, ino: ino_t = 100, sec: Int = 1000) -> PreviewFileRevision {
        PreviewFileRevision.syntheticForTesting(size: size, modifiedSec: sec, inode: ino)
    }

    // MARK: - F-01: Symlink retarget between metadata lookup and open binds canonical path to opened descriptor

    @MainActor
    func testF01_SymlinkRetargetDuringPrepareBindsCanonicalPathAndDocumentIDToOpenedTarget() throws {
        let fileA = isolation.rootDirectory.appendingPathComponent("f01-a.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("f01-b.md")
        let linkURL = isolation.rootDirectory.appendingPathComponent("f01-link.md")
        try "# Document A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# Document B\n".write(to: fileB, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileA)

        let canonicalA = fileA.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalB = fileB.standardizedFileURL.resolvingSymlinksInPath().path

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        var renderedDocumentID: String?
        vc.asyncScriptRunnerForTesting = { script, cb in
            if let range = script.range(of: "\"documentId\":\""),
               let end = script[range.upperBound...].firstIndex(of: "\"") {
                renderedDocumentID = String(script[range.upperBound..<end])
            }
            cb(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { _, cb in cb(nil, nil) }

        // Retarget `link.md` from A -> B right after metadata lookup and right before opening!
        vc.prepareFileReaderWithPolicyForTesting = { url, limit, rejectSymlink, shouldCancel in
            try? FileManager.default.removeItem(at: linkURL)
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileB)
            return try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSymlink, shouldCancel: shouldCancel)
        }

        let prepDone = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: linkURL) { _ in prepDone.fulfill() }
        wait(for: [prepDone], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting && renderedDocumentID != nil })

        XCTAssertEqual(vc.currentDocumentCanonicalPathForTesting, canonicalB,
                       "Canonical path must bind to opened target B rather than pre-open lookup target A")
        XCTAssertEqual(vc.committedDocumentCanonicalPathForTesting, canonicalB)
        XCTAssertNotEqual(vc.committedDocumentCanonicalPathForTesting, canonicalA)
        XCTAssertEqual(renderedDocumentID, ReadingJourneyStore.documentID(canonicalPath: canonicalB),
                       "Renderer documentId must match opened target B")
    }

    // MARK: - F-02: Cancelling a Follow render clears proposed canonical path before Source commit

    @MainActor
    func testF02_CancellingFollowRenderClearsPendingRenderCanonicalPathBeforeSourceSwitch() throws {
        let fileA = isolation.rootDirectory.appendingPathComponent("f02-a.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("f02-b.md")
        let img = isolation.rootDirectory.appendingPathComponent("f02-pic.png")
        let linkURL = isolation.rootDirectory.appendingPathComponent("f02-link.md")
        try "# Alpha\n".write(to: fileA, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)
        try "# Beta\n\n![pic](f02-pic.png)\n".write(to: fileB, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileA)

        let canonicalA = fileA.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalB = fileB.standardizedFileURL.resolvingSymlinksInPath().path

        let vc = makeIsolatedController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 650)
        vc.setPreviewModeForTesting(.expanded)
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        var completedRenders = 0
        vc.asyncScriptRunnerForTesting = { _, cb in
            completedRenders += 1
            cb(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb(["active": true, "paused": false, "selected": false, "copying": false], nil)
            } else {
                cb(nil, nil)
            }
        }

        let prep = expectation(description: "prep A")
        vc.preparePreviewOfFile(at: linkURL) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.committedDocumentCanonicalPathForTesting == canonicalA && completedRenders == 1 })

        // Start Follow, wait for its initial tail read & render to finish cleanly, then retarget link -> B!
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { vc.isFollowEnabledForTesting && completedRenders >= 2 && !vc.isFileReadInFlightForTesting })

        let analysisStateLock = NSLock()
        var analysisEnteredFlag = false
        let releaseAnalysis = DispatchSemaphore(value: 0)
        defer { releaseAnalysis.signal() }
        let baseDir = isolation.rootDirectory
        vc.imageAnalysisRunnerForTesting = { _, _, _ in
            analysisStateLock.withLock { analysisEnteredFlag = true }
            _ = releaseAnalysis.wait(timeout: .now() + 5.0)
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: baseDir,
                prefixAliases: []
            )
        }

        // Also gate the forced head reread triggered by switching to Source so Source renders retained A first.
        let releaseHeadReread = DispatchSemaphore(value: 0)
        defer { releaseHeadReread.signal() }
        var inSourceMode = false
        vc.reloadFileReaderForTesting = { url, limit, _, _, prevTail, following, rejectSym, shouldCancel in
            if !following && inSourceMode {
                _ = releaseHeadReread.wait(timeout: .now() + 5.0)
            }
            return following
                ? try PreviewFileReader.readTail(url, window: limit, previous: prevTail, rejectSymlink: rejectSym, shouldCancel: shouldCancel)
                : try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSym, shouldCancel: shouldCancel)
        }

        try FileManager.default.removeItem(at: linkURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileB)
        vc.triggerAutoPollReloadForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { analysisStateLock.withLock { analysisEnteredFlag } },
                      "Follow reload of retargeted file B must enter image analysis")
        XCTAssertEqual(vc.pendingRenderCanonicalPathForTesting, canonicalB)

        inSourceMode = true
        vc.toggleViewModeForTesting()
        XCTAssertNil(vc.pendingRenderCanonicalPathForTesting,
                     "Cancelling a Follow render must clear proposed canonical path B before Source renders retained text A")
        XCTAssertEqual(vc.committedDocumentCanonicalPathForTesting, canonicalA)
        XCTAssertEqual(vc.currentDocumentCanonicalPathForTesting, canonicalA)
        releaseAnalysis.signal()
        releaseHeadReread.signal()
    }

    // MARK: - F-03: Prepare timeout before metadata lookup leaves symlink reloadable while regular->symlink stays rejected

    @MainActor
    func testF03_PrepareTimeoutBeforeMetadataLookupRecoversSymlinkOnReloadWhileRegularSwapStillRejected() throws {
        let target = isolation.rootDirectory.appendingPathComponent("f03-target.md")
        let linkURL = isolation.rootDirectory.appendingPathComponent("f03-link.md")
        try "# Symlink Target\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: target)

        let vc = makeIsolatedController()
        vc.physicalPrepareTracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 4, maxPerPathSlots: 1)
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.fileReadTimeoutIntervalForTesting = 0.08
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(nil, nil) }

        // Starve all 4 prepare slots so prepare times out BEFORE metadataLookup runs!
        let dummyKeys = (0..<4).map { "/tmp/r42-f03-starve-\($0).md" }
        for k in dummyKeys {
            XCTAssertTrue(vc.physicalPrepareTracker.tryAcquire(pathKey: k))
        }
        defer {
            for k in dummyKeys { vc.physicalPrepareTracker.release(pathKey: k) }
        }

        let prepTimeout = expectation(description: "prepare timed out")
        vc.preparePreviewOfFile(at: linkURL) { _ in prepTimeout.fulfill() }
        wait(for: [prepTimeout], timeout: 5.0)
        XCTAssertNil(vc.currentURLOriginallySymlinkForTesting,
                     "Symlink classification must remain unknown until metadata lookup actually runs")

        // Release prepare slots and perform explicit Reload (⌘R): symlink must recover cleanly!
        for k in dummyKeys { vc.physicalPrepareTracker.release(pathKey: k) }
        vc.fileReadTimeoutIntervalForTesting = 2.0
        let reloadDone = expectation(description: "reload succeeds")
        var reloadOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { outcome in
            reloadOutcome = outcome
            reloadDone.fulfill()
        }
        wait(for: [reloadDone], timeout: 5.0)
        XCTAssertEqual(reloadOutcome, .succeeded, "Originally selected symlink must reload cleanly after pre-metadata prepare timeout")
        XCTAssertEqual(vc.currentURLOriginallySymlinkForTesting, true)

        // Contrast: confirmed regular file later replaced with a symlink must STILL be rejected!
        let regularURL = isolation.rootDirectory.appendingPathComponent("f03-regular.md")
        try "# Regular\n".write(to: regularURL, atomically: true, encoding: .utf8)
        let prepReg = expectation(description: "prep regular")
        vc.preparePreviewOfFile(at: regularURL) { _ in prepReg.fulfill() }
        wait(for: [prepReg], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.currentURLOriginallySymlinkForTesting == false })

        try FileManager.default.removeItem(at: regularURL)
        try FileManager.default.createSymbolicLink(at: regularURL, withDestinationURL: target)
        let swappedReload = expectation(description: "regular->symlink reload rejected")
        var swappedOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { outcome in
            swappedOutcome = outcome
            swappedReload.fulfill()
        }
        wait(for: [swappedReload], timeout: 5.0)
        XCTAssertEqual(swappedOutcome, .failed, "Replacing a confirmed regular file with a symlink must remain rejected")
    }

    // MARK: - F-04: Cancelled/suspended Follow request cannot restart disk updates when old read releases slot

    @MainActor
    func testF04_SuspendedFollowWaiterDoesNotDrainCoalescedReloadWhenStalledReadReleases() throws {
        let file = isolation.rootDirectory.appendingPathComponent("f04.md")
        try "# Initial\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        vc.physicalReloadTracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 4, maxPerPathSlots: 1)
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb("invalid-non-dict-reply", nil)
            } else {
                cb(nil, nil)
            }
        }

        let prep = expectation(description: "prep")
        vc.preparePreviewOfFile(at: file) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Block one head read past its logical timeout while holding the physical slot.
        let stalledEntered = DispatchSemaphore(value: 0)
        let releaseStalled = DispatchSemaphore(value: 0)
        defer { releaseStalled.signal() }
        var readCalls = 0
        let lock = NSLock()
        vc.fileReadTimeoutIntervalForTesting = 0.08
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            let idx = lock.withLock { () -> Int in
                readCalls += 1
                return readCalls
            }
            if idx == 1 {
                stalledEntered.signal()
                _ = releaseStalled.wait(timeout: .now() + 5.0)
                return PreviewFileReader.Snapshot(content: "# Stale\n", isTruncated: false, revision: self.makeRevision(size: 8, sec: 2000))
            }
            return PreviewFileReader.Snapshot(content: "# Unwanted\n", isTruncated: false, revision: self.makeRevision(size: 11, sec: 3000))
        }

        vc.triggerAutoPollReloadForTesting()
        XCTAssertEqual(stalledEntered.wait(timeout: .now() + 3.0), .success)
        // Wait for logical timeout on read #1 while physical slot stays held.
        XCTAssertTrue(waitUntil { !vc.isFileReadInFlightForTesting })

        // Start Follow (queues behind held slot with long wait timeout) and trip 3 invalid status replies.
        vc.fileReadTimeoutIntervalForTesting = 5.0
        vc.startFollowingForTesting()
        for _ in 0..<3 {
            vc.triggerPollForChangesForTesting()
            _ = waitUntil(timeout: 0.15) { false }
        }
        XCTAssertTrue(vc.followSuspendedByStatusProbeFailureForTesting,
                      "3 invalid status replies must suspend Follow")

        // Now release stalled read #1: suspended Follow's coalesced marker MUST NOT run read #2 or clear suspension!
        releaseStalled.signal()
        _ = waitUntil(timeout: 0.35) { false }

        XCTAssertEqual(lock.withLock { readCalls }, 1,
                       "Releasing the stalled read must not drain a cancelled/suspended Follow coalesced reload")
        XCTAssertTrue(vc.followSuspendedByStatusProbeFailureForTesting,
                      "Status-probe suspension flag must remain active until explicit user recovery")
    }

    // MARK: - F-05: Report save conflicts preserve competing file across ReportWindow, IncidentNotice fallback, and detached saves

    @MainActor
    func testF05_ReportSavesSurfacePreservedConflictRecoveryAcrossWindowFallbackAndDetachedPaths() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f05")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Live IncidentReportWindow path (hidden conflict fallback when rollback & sibling preservation fail)
        let dest1 = dir.appendingPathComponent("report-window.md")
        try "original-1".write(to: dest1, atomically: true, encoding: .utf8)
        let competing1 = "COMPETING-USER-EDITS-WINDOW"
        let rescue1 = dir.appendingPathComponent("rescued-window.md")

        let inc1 = ErrorIncident(kind: .renderer, source: .app, phase: .failed, scope: UUID(), environment: [:], settings: [:])
        let draft1 = IncidentDraft(inc1)
        let rwin = IncidentReportWindow(draft: draft1)
        openedReportWindows.append(rwin)
        rwin.saveReportDestinationProviderForTesting = { dest1 }
        rwin.replacementConfirmationProviderForTesting = { _, _ in true }
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { url in
            guard url.standardizedFileURL == dest1.standardizedFileURL else { return }
            try? competing1.write(to: url, atomically: true, encoding: .utf8)
        }
        PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in EIO }
        PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }

        var windowCaptured: (url: URL, hidden: Bool, title: String, action: () -> Void)?
        rwin.preservedConflictObserverForTesting = { url, hidden, title, action in
            windowCaptured = (url, hidden, title, action)
        }
        rwin.saveReportForTesting()
        XCTAssertTrue(waitUntil { windowCaptured != nil }, "Report window must surface preserved conflict recovery")
        let capturedWin = try XCTUnwrap(windowCaptured)
        XCTAssertEqual(capturedWin.hidden, true)
        XCTAssertEqual(capturedWin.title, "Save Preserved Copy…")

        let rescue1Recovery = IncidentNotice.makePreservedConflictRecovery(
            preservedURL: capturedWin.url,
            isHidden: true,
            destinationProvider: { rescue1 }
        )
        rescue1Recovery.action()
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: rescue1.path) })
        XCTAssertEqual(try String(contentsOf: rescue1, encoding: .utf8), competing1)

        // 2. Fallback IncidentNotice path
        let dest2 = dir.appendingPathComponent("report-fallback.md")
        try "original-2".write(to: dest2, atomically: true, encoding: .utf8)
        let competing2 = "COMPETING-USER-EDITS-FALLBACK"
        let rescue2 = dir.appendingPathComponent("rescued-fallback.md")

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        IncidentNotice.copyReportWriter = { _ in false }
        var provideDest2First = true
        IncidentNotice.saveReportDestinationProvider = {
            if provideDest2First {
                provideDest2First = false
                return dest2
            }
            return rescue2
        }
        IncidentNotice.replacementConfirmationProviderForTesting = { _, _ in true }
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { url in
            guard url.standardizedFileURL == dest2.standardizedFileURL else { return }
            try? competing2.write(to: url, atomically: true, encoding: .utf8)
        }
        var fallbackCaptured: (url: URL, hidden: Bool, title: String, action: () -> Void)?
        IncidentNotice.preservedConflictObserverForTesting = { url, hidden, title, action in
            fallbackCaptured = (url, hidden, title, action)
        }
        IncidentNotice.fallback(in: hostView, draft: IncidentDraft(inc1))
        let notice = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.first)
        notice.performPrimaryRecoveryForTesting() // Copy fails -> exposes Save Report… button
        let saveBtn = try XCTUnwrap(
            notice.contentStackForTesting.arrangedSubviews
                .compactMap { $0 as? NSStackView }
                .flatMap { $0.arrangedSubviews }
                .compactMap { $0 as? NSButton }
                .first { $0.title == ErrorFeedback.text("Save Report…") }
        )
        saveBtn.performClick(nil)
        XCTAssertTrue(waitUntil { fallbackCaptured != nil }, "Fallback notice must surface preserved conflict recovery")
        XCTAssertEqual(notice.preservedConflictTitleKeyForTesting, "Save Preserved Copy…")
        fallbackCaptured?.action()
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: rescue2.path) })
        XCTAssertEqual(try String(contentsOf: rescue2, encoding: .utf8), competing2)

        // 3. Detached report save failure path
        let hiddenDetached = dir.appendingPathComponent(".flux-detached-hidden.tmp")
        let competing3 = "COMPETING-USER-EDITS-DETACHED"
        let rescue3 = dir.appendingPathComponent("rescued-detached.md")
        try competing3.write(to: hiddenDetached, atomically: true, encoding: .utf8)
        var detachedAction: (() -> Void)?
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.presentDetachedSaveReportFailure(
            draft: IncidentDraft(inc1),
            reportText: "My Report",
            destination: dir.appendingPathComponent("detached.md"),
            error: DestinationPublicationError.destinationChangedPreservingFile(hiddenDetached, isHiddenStaging: true),
            destinationProvider: { rescue3 },
            detachedPresenterOverride: { _, _, _, _, action in detachedAction = action }
        )
        XCTAssertNotNil(detachedAction)
        detachedAction?()
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: rescue3.path) })
        XCTAssertEqual(try String(contentsOf: rescue3, encoding: .utf8), competing3)
    }

    // MARK: - F-06: Preserved conflict rescue streams off-main without blocking AppKit and preserves source on failure

    @MainActor
    func testF06_SavePreservedConflictFileAsyncRunsOffMainKeepsSourceOnFailureAndStreamsAcrossVolumes() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hiddenSrc = dir.appendingPathComponent(".flux-preserved-src.tmp")
        let payload = Data(repeating: 0x41, count: 600_000) // > 256 KiB multi-chunk streaming
        try payload.write(to: hiddenSrc)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        PrivateFileWriter.savePreservedConflictHookForTesting = { _, _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 5.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }

        let failedDst = dir.appendingPathComponent("failed-copy.png")
        var firstResult: Result<Void, Error>?
        PrivateFileWriter.savePreservedConflictFileAsync(from: hiddenSrc, to: failedDst) { res in
            firstResult = res
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 3.0), .success)

        // Main-queue heartbeat must tick immediately while background rescue is blocked!
        var heartbeatRan = false
        DispatchQueue.main.async { heartbeatRan = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { heartbeatRan }, "Main thread must remain responsive during preserved-copy save")

        release.signal()
        XCTAssertTrue(waitUntil { firstResult != nil })
        if case .failure = firstResult! {
            // Expected failure
        } else {
            XCTFail("Expected first rescue attempt to fail")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: hiddenSrc.path),
                      "Interrupted/failed rescue must preserve the hidden source file intact for retry")

        PrivateFileWriter.savePreservedConflictHookForTesting = nil
        let goodDst = dir.appendingPathComponent("rescued-copy.png")
        var secondResult: Result<Void, Error>?
        PrivateFileWriter.savePreservedConflictFileAsync(from: hiddenSrc, to: goodDst) { res in
            secondResult = res
        }
        XCTAssertTrue(waitUntil { secondResult != nil })
        if case .success = secondResult! {
            XCTAssertEqual(try Data(contentsOf: goodDst), payload)
        } else {
            XCTFail("Expected second rescue attempt to succeed")
        }
    }

    // MARK: - F-07: Editor & diagram failure presentation uses cached preferences without blocking main

    @MainActor
    func testF07_EditorAndDiagramFailuresDoNotBlockMainOnDelayedPreferenceDiskRead() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("f07-prefs.plist")
        let initialData = try PropertyListSerialization.data(fromPropertyList: ["uiLanguage": "en"], format: .binary, options: 0)
        try initialData.write(to: plistURL)
        let store = SharedPreferenceStore(fileURL: plistURL)
        let pref = AppearancePreference(sharedStore: store, localStore: isolation.defaults, migrateFromAppGroup: false)
        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { pref }
        defer { ErrorFeedback.preferenceProvider = prevProvider }

        // Force a disk change so an uncached read would hit diskDataReaderForTesting and stall!
        let updatedData = try PropertyListSerialization.data(fromPropertyList: ["uiLanguage": "de"], format: .binary, options: 0)
        try updatedData.write(to: plistURL)

        let releaseDiskRead = DispatchSemaphore(value: 0)
        defer { releaseDiskRead.signal() }
        var syncDiskReadsOnMain = 0
        store.diskDataReaderForTesting = { _ in
            if Thread.isMainThread { syncDiskReadsOnMain += 1 }
            _ = releaseDiskRead.wait(timeout: .now() + 3.0)
            return updatedData
        }

        // 1. DocumentOpenSupport external editor failure
        let missingURL = isolation.rootDirectory.appendingPathComponent("f07-nonexistent-for-open.md")
        var editorAlertPresented = false
        ErrorFeedback.alertPresenterForTesting = { incident, _, _, _ in
            if incident.stage == "external-editor" {
                editorAlertPresented = true
            }
        }
        let oversizedInc = ErrorIncident(kind: .fileTooLarge, source: .app, phase: .failed, scope: UUID(), environment: [:], settings: [:])
        let rec = DocumentOpenSupport.recoveryAction(for: oversizedInc, targetURL: missingURL, chooseAnotherFile: {})
        XCTAssertEqual(rec.title, "Open in External Editor")
        rec.action()
        XCTAssertTrue(waitUntil(timeout: 3.0) { editorAlertPresented },
                      "External editor failure must present immediately using cached preferences")

        // 2. DiagramExportBridge host-app failure (`quickLook: false`)
        let mdURL = isolation.rootDirectory.appendingPathComponent("f07.md")
        try "# Hello\n".write(to: mdURL, atomically: true, encoding: .utf8)
        let bridge = DiagramExportBridge()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let dst = isolation.rootDirectory.appendingPathComponent("f07-diagram.svg")
        bridge.saveDestinationProviderForTesting = { _ in dst }
        bridge.fileWriter = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }
        let gen = UUID().uuidString
        let req = DiagramExportRequest(
            id: "1",
            generation: gen,
            action: "svg",
            svg: "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'><rect width='10' height='10'/></svg>"
        )
        let diagHost = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        bridge.handleRequest(
            req,
            webView: webView,
            generation: gen,
            fileURL: mdURL,
            quickLook: false,
            canOpenInHostApp: true,
            noticeHostView: diagHost,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { !diagHost.subviews.isEmpty },
                      "Host diagram failure notice must mount immediately without waiting on preference disk I/O")
        XCTAssertEqual(syncDiskReadsOnMain, 0, "Neither failure presenter may synchronously reread preferences on main")
        releaseDiskRead.signal()
    }

    // MARK: - F-08: Physical slot contention preserves unstable-file resample attempt count

    @MainActor
    func testF08_SlotContentionPreservesUnstableResampleAttemptCountAtThreeSamples() throws {
        let file = isolation.rootDirectory.appendingPathComponent("f08.md")
        try "# Stable\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        vc.physicalReloadTracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 4, maxPerPathSlots: 1)
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(nil, nil) }

        let prep = expectation(description: "prep")
        vc.preparePreviewOfFile(at: file) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        let pathKey = file.standardizedFileURL.resolvingSymlinksInPath().path
        var physicalSamples = 0
        let lock = NSLock()
        var injectedContention = false
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            let count = lock.withLock { () -> Int in
                physicalSamples += 1
                return physicalSamples
            }
            return PreviewFileReader.Snapshot(
                content: "# Unstable \(count)\n",
                isTruncated: false,
                revision: self.makeRevision(size: 32, sec: 1000 + count),
                changedDuringRead: true,
                observedPostReadSize: 64
            )
        }

        let done = expectation(description: "terminal completion")
        var outcomes: [QuickLookReloadOutcome] = []
        vc.triggerManualReloadForTesting { outcome in
            outcomes.append(outcome)
            done.fulfill()
        }

        XCTAssertTrue(waitUntil {
            if lock.withLock({ physicalSamples }) == 1 && !injectedContention {
                if vc.physicalReloadTracker.tryAcquire(pathKey: pathKey) {
                    injectedContention = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        vc.physicalReloadTracker.release(pathKey: pathKey)
                    }
                    return true
                }
            }
            return injectedContention
        })

        wait(for: [done], timeout: 5.0)
        XCTAssertEqual(lock.withLock { physicalSamples }, 3,
                       "Slot contention must preserve resample attempt count (1 initial + 2 resamples = 3 total)")
        XCTAssertEqual(outcomes, [.failed], "Terminal exhaustion must settle the user reload exactly once with .failed")
    }

    // MARK: - F-09: Replacing a file between reads grants the newly opened revision its own single bounded retry

    @MainActor
    func testF09_ReplacementRevisionOpenedDuringRecoveryRetryGetsItsOwnBoundedRetry() throws {
        let file = isolation.rootDirectory.appendingPathComponent("f09.md")
        try "# Initial Baseline\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(nil, nil) }

        let prep = expectation(description: "prep")
        vc.preparePreviewOfFile(at: file) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        try "# Revision A Content\n".write(to: file, atomically: true, encoding: .utf8)

        let lock = NSLock()
        var failedFirstReadForRev: Set<String> = []
        PreviewFileReader.headChunkReaderForTesting = { handle, maxBytes in
            var st = stat()
            Darwin.fstat(handle.fileDescriptor, &st)
            let key = "\(st.st_ino):\(st.st_size)"
            let shouldFail: Bool = lock.withLock {
                if !failedFirstReadForRev.contains(key) {
                    failedFirstReadForRev.insert(key)
                    return true
                }
                return false
            }
            if shouldFail {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try handle.read(upToCount: maxBytes) ?? Data()
        }

        // Poll 1: opens A and fails chunk read -> records A, grants 1 retry.
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil { !vc.isFileReadInFlightForTesting && lock.withLock { failedFirstReadForRev.count == 1 } })

        // Replace A with B atomically (new inode + new size) BEFORE retry runs!
        let tmpB = isolation.rootDirectory.appendingPathComponent("f09-b.tmp")
        try "# Revision B Replaced Content Successfully\n".write(to: tmpB, atomically: true, encoding: .utf8)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: tmpB)

        // Poll 2 (A's retry): opens B, B's first chunk read fails -> B is a brand-new revision, so B gets its own 1 retry!
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil { !vc.isFileReadInFlightForTesting && lock.withLock { failedFirstReadForRev.count == 2 } })

        // Poll 3 (B's own bounded retry): opens B again -> succeeds and displays B!
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            vc.pendingMarkdownForTesting == "# Revision B Replaced Content Successfully\n"
        }, "Replacement revision B must receive its own bounded retry and render once transient error clears")
    }

    // MARK: - F-10: Status-probe suspension revalidates live file size for Find & Open in both directions

    @MainActor
    func testF10_StatusProbeSuspensionRevalidatesLiveSizeForFindAndOpenBothDirections() throws {
        let file = isolation.rootDirectory.appendingPathComponent("f10.md")
        try "# Small\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb("malformed-status", nil)
            } else {
                cb(nil, nil)
            }
        }

        let prep = expectation(description: "prep")
        vc.preparePreviewOfFile(at: file) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { vc.isFollowEnabledForTesting && !vc.isFileReadInFlightForTesting && !vc.hasActiveRenderOwnerForTesting })
        for _ in 0..<3 {
            vc.triggerPollForChangesForTesting()
            _ = waitUntil(timeout: 0.1) { vc.followSuspendedByStatusProbeFailureForTesting }
        }
        XCTAssertTrue(waitUntil { vc.followSuspendedByStatusProbeFailureForTesting })

        // Case 1: Was small (.stable), now grew > 32 MiB on disk -> Find must recheck & refuse host launch!
        var hostSearchCalls = 0
        vc.searchDocumentOutcomeOpener = { _, cb in
            hostSearchCalls += 1
            cb(.confirmed)
        }
        var sizeProbeCalls = 0
        vc.searchSizeRecheckForTesting = { _ in
            sizeProbeCalls += 1
            return UInt64(BoundedFileReader.documentLimit) + 4096
        }
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil { sizeProbeCalls == 1 && vc.hasVisibleFailureNoticeForTesting(kind: .search) })
        XCTAssertEqual(hostSearchCalls, 0, "Grown file after Follow suspension must not launch host Search")

        // Case 2: Observed size is now > 32 MiB, then shrinks <= 32 MiB -> Find & Open must recheck and allow host launch!
        vc.searchSizeRecheckForTesting = { _ in 1024 }
        vc.readingLimitRecheckForTesting = { _ in 1024 }
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil { hostSearchCalls == 1 },
                      "Shrunk file after Follow suspension must recheck live size and launch host Search")

        var hostOpenCalls = 0
        vc.readingDocumentOutcomeOpener = { _, cb in
            hostOpenCalls += 1
            cb(.confirmed)
        }
        vc.recordObservedFileSizeForTesting(UInt64(BoundedFileReader.documentLimit) + 8192)
        // 2a. Local link click during Follow suspension rechecks shrunk size -> mounts Open in FluxMarkdown -> opens host app!
        vc.simulateLinkClickForTesting("other.md")
        XCTAssertTrue(waitUntil {
            vc.currentAllNoticesForTesting().contains { $0.failureKind == .link && $0.recoveryTitleKeyForTesting == "Open in FluxMarkdown" }
        }, "Link recovery after Follow suspension must recheck shrunk size and offer Open in FluxMarkdown")
        vc.currentAllNoticesForTesting().first { $0.failureKind == .link }?.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil { hostOpenCalls == 1 },
                      "Open in FluxMarkdown after Follow suspension must recheck shrunk size and launch host app")

        // 2b. Diagram preflight after Follow suspension checks both grown (>32 MiB) and shrunk (<=32 MiB) sizes!
        vc.setPreviewFileSizeStableForTesting(1024)
        vc.readingLimitRecheckForTesting = { _ in UInt64(BoundedFileReader.documentLimit) + 4096 }
        var grownDiagramOutcome: DiagramOpenPreflightOutcome?
        vc.runDiagramPreflightForTesting { grownDiagramOutcome = $0 }
        XCTAssertTrue(waitUntil { grownDiagramOutcome != nil })
        if case .oversized = grownDiagramOutcome! {
            // Expected
        } else {
            XCTFail("Diagram preflight after Follow suspension must detect grown >32 MiB file")
        }
        vc.readingLimitRecheckForTesting = { _ in 2048 }
        var shrunkDiagramOutcome: DiagramOpenPreflightOutcome?
        vc.runDiagramPreflightForTesting { shrunkDiagramOutcome = $0 }
        XCTAssertTrue(waitUntil { shrunkDiagramOutcome != nil })
        if case .allowHost = shrunkDiagramOutcome! {
            // Expected
        } else {
            XCTFail("Diagram preflight after Follow suspension must detect shrunk <=32 MiB file")
        }
    }

    // MARK: - F-11: Legacy scroll restoration does not bleed across retargeted symlink targets

    @MainActor
    func testF11_LegacyScrollRestorationKeysSymlinksByCanonicalTargetAndDoesNotBleedToRetargetedFile() throws {
        let fileA = isolation.rootDirectory.appendingPathComponent("f11-a.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("f11-b.md")
        let linkURL = isolation.rootDirectory.appendingPathComponent("f11-link.md")
        try "# File A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# File B\n".write(to: fileB, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileA)

        let canonicalA = fileA.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalB = fileB.standardizedFileURL.resolvingSymlinksInPath().path

        let vc1 = makeIsolatedController()
        _ = vc1.view
        vc1.webView?.stopLoading()
        vc1.setWebViewLoadedForTesting(true)
        vc1.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc1.evalScriptRunnerForTesting = { script, cb in
            if script.contains("scrollY") { cb(540.0, nil) } else { cb(nil, nil) }
        }
        let prep1 = expectation(description: "prep1")
        vc1.preparePreviewOfFile(at: linkURL) { _ in prep1.fulfill() }
        wait(for: [prep1], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc1.hasCommittedUsableRenderForTesting })
        vc1.viewWillDisappear()

        XCTAssertEqual(vc1.appearancePreferences.getScrollPosition(for: canonicalA), 540.0,
                       "Symlink legacy scroll must be persisted under canonical target A")
        XCTAssertNil(vc1.appearancePreferences.getScrollPosition(for: linkURL.path),
                     "Symlink legacy scroll must not be saved under raw symlink alias path")

        try FileManager.default.removeItem(at: linkURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileB)
        XCTAssertNil(vc1.appearancePreferences.getScrollPosition(for: canonicalB))
        XCTAssertEqual(vc1.appearancePreferences.getScrollPosition(for: canonicalA), 540.0)
    }

    // MARK: - F-12: Late didFinish after handshake timeout does not re-arm deadline or re-show dismissed error

    @MainActor
    func testF12_LateDidFinishAfterHandshakeTimeoutDoesNotRearmDeadlineOrReshowError() throws {
        let vc = makeIsolatedController()
        vc.handshakeTimeoutIntervalForTesting = 0.06
        _ = vc.view
        let wv = try XCTUnwrap(vc.webView)

        XCTAssertTrue(waitUntil(timeout: 2.0) { vc.hasVisibleFailureNoticeForTesting(kind: .renderer) })
        let notices = vc.currentAllNoticesForTesting().filter { $0.failureKind == .renderer }
        XCTAssertEqual(notices.count, 1)

        notices.first?.triggerCloseForTesting()
        XCTAssertFalse(vc.hasVisibleFailureNoticeForTesting(kind: .renderer))
        XCTAssertFalse(vc.isHandshakeTimerArmedForTesting)

        vc.webView(wv, didFinish: nil)
        XCTAssertFalse(vc.isHandshakeTimerArmedForTesting,
                       "Late didFinish for a timed-out navigation must not re-arm handshake timeout")
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertFalse(vc.hasVisibleFailureNoticeForTesting(kind: .renderer),
                       "Dismissed timeout notice must not reappear from a late didFinish")
    }

    // MARK: - F-13: Stopped bundle scheme tasks cancel before dispatch and cap holds across handler rebuilds

    func testF13_RendererBundleSchemeHandlerCancelsPendingTasksAndSharesCapAcrossRebuilds() throws {
        let root = isolation.rootDirectory.appendingPathComponent("f13-dist")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for i in 0..<8 {
            try "console.log(\(i));".write(to: root.appendingPathComponent("chunk\(i).js"), atomically: true, encoding: .utf8)
        }
        try "<html></html>".write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        let h1 = RendererBundleSchemeHandler(rootDirectory: root)
        let h2 = RendererBundleSchemeHandler(rootDirectory: root)
        let lock = NSLock()
        var startedCount = 0
        var maxConcurrent = 0
        var activeNow = 0
        let fourStarted = DispatchSemaphore(value: 0)
        let releaseFirstFour = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { releaseFirstFour.signal() } }

        let reader: (URL, @escaping () -> Bool) throws -> Data = { url, _ in
            let current = lock.withLock { () -> Int in
                startedCount += 1
                activeNow += 1
                maxConcurrent = max(maxConcurrent, activeNow)
                return startedCount
            }
            if current == 4 { fourStarted.signal() }
            if current <= 4 {
                _ = releaseFirstFour.wait(timeout: .now() + 5.0)
            }
            lock.withLock { activeNow -= 1 }
            return try Data(contentsOf: url)
        }
        h1.fileReaderForTesting = reader
        h2.fileReaderForTesting = reader

        let webView = WKWebView(frame: .zero)
        var activeTasks: [QS42MockSchemeTask] = []
        for i in 0..<4 {
            let t = QS42MockSchemeTask(url: URL(string: "flux-renderer://app/chunk\(i).js")!)
            activeTasks.append(t)
            h1.webView(webView, start: t)
        }
        XCTAssertEqual(fourStarted.wait(timeout: .now() + 3.0), .success)

        let cancelledTask = QS42MockSchemeTask(url: URL(string: "flux-renderer://app/chunk4.js")!)
        h1.webView(webView, start: cancelledTask)
        let h2Task = QS42MockSchemeTask(url: URL(string: "flux-renderer://app/chunk5.js")!)
        h2.webView(webView, start: h2Task)

        h1.webView(webView, stop: cancelledTask)

        XCTAssertEqual(lock.withLock { maxConcurrent }, 4,
                       "Replacement handler h2 must share physical bundle read cap (4) with blocked h1")

        for _ in 0..<4 { releaseFirstFour.signal() }
        XCTAssertTrue(waitUntil(timeout: 3.0) { h2Task.finished })
        XCTAssertEqual(lock.withLock { startedCount }, 5,
                       "Stopped queued task must be dropped before dispatch (4 initial + 1 h2 = 5 total)")
    }

    // MARK: - F-14: Shared startup admission pool bounds blocked startups and closes returned descriptors once

    func testF14_FileChangeMonitorSharesStartupCapAndClosesStaleReturnedDescriptors() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f14")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let urls = try (0..<5).map { i -> URL in
            let u = dir.appendingPathComponent("doc\(i).md")
            try "# Doc \(i)\n".write(to: u, atomically: true, encoding: .utf8)
            return u
        }

        let lock = NSLock()
        var activeOpens = 0
        var maxActiveOpens = 0
        var openedOrder: [URL] = []
        var closedFDs: [Int32] = []
        let twoBlocked = DispatchSemaphore(value: 0)
        let releaseOpens = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { releaseOpens.signal() } }

        func makeMonitor() -> HostFileMonitor {
            HostFileMonitor(
                revisionProvider: { _ in nil },
                openDescriptor: { url in
                    let nowActive = lock.withLock { () -> Int in
                        activeOpens += 1
                        maxActiveOpens = max(maxActiveOpens, activeOpens)
                        openedOrder.append(url)
                        return activeOpens
                    }
                    if nowActive == 2 { twoBlocked.signal() }
                    if url == urls[0] || url == urls[1] {
                        _ = releaseOpens.wait(timeout: .now() + 5.0)
                    }
                    lock.withLock { activeOpens -= 1 }
                    return Darwin.open(url.path, O_RDONLY | O_EVTONLY)
                },
                closeDescriptor: { fd in
                    lock.withLock { closedFDs.append(fd) }
                    Darwin.close(fd)
                }
            )
        }
        // Hold both active startup slots with two live un-stopped monitors so urls[2..4] queue
        // deterministically without retiring urls[0..1] into stalled quarantine (R53 Q-09).
        let holder0 = makeMonitor()
        let holder1 = makeMonitor()
        let monitor = makeMonitor()
        defer {
            holder0.stop()
            holder1.stop()
            monitor.stop()
        }

        func startMon(_ target: HostFileMonitor, _ u: URL) {
            target.start(
                url: u,
                isStillActive: { true },
                onInitialRevision: { _ in },
                onPollRevision: { _ in },
                onWriteEvent: {},
                onRenameOrDelete: {}
            )
        }

        startMon(holder0, urls[0])
        XCTAssertTrue(waitUntil { lock.withLock { openedOrder.count >= 1 } })
        startMon(holder1, urls[1])
        XCTAssertEqual(twoBlocked.wait(timeout: .now() + 3.0), .success)
        startMon(monitor, urls[2])
        startMon(monitor, urls[3])
        startMon(monitor, urls[4])

        XCTAssertLessThanOrEqual(lock.withLock { maxActiveOpens }, 2,
                                 "Shared startup pool must bound concurrent blocking startup opens to 2")

        // Cancel the two holders right before releasing their blocked opens so their returned FDs
        // are recognized as stale and closed deterministically.
        holder0.stop()
        holder1.stop()
        releaseOpens.signal()
        releaseOpens.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { lock.withLock { openedOrder.contains(urls[4]) } })
        XCTAssertFalse(lock.withLock { openedOrder.contains(urls[2]) },
                       "Superseded pending startup for urls[2] must be replaced before dispatch")
        XCTAssertFalse(lock.withLock { openedOrder.contains(urls[3]) },
                       "Superseded pending startup for urls[3] must be replaced before dispatch")
        XCTAssertTrue(waitUntil(timeout: 2.0) { lock.withLock { closedFDs.count >= 2 } },
                      "Returned stale descriptors from superseded startups must each be closed exactly once")
        monitor.stop()
    }

    // MARK: - F-15: 21 chained renames while move classifier is held preserve all 19 unrelated recent files

    func testF15_BurstOf21RenamesPreservesAll19UnrelatedRecentDocuments() {
        let suite = "com.fluxmarkdown.r42.f15.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let history = RecentDocumentHistory(defaults: defaults, limit: 20)

        let unrelated = (1...19).map { URL(fileURLWithPath: "/tmp/r42-f15-unrelated-\($0).md") }
        for u in unrelated {
            history.record(u)
        }
        var current = URL(fileURLWithPath: "/tmp/r42-f15-chain-0.md")
        history.record(current)
        XCTAssertEqual(history.urls.count, 20)

        let firstEntered = DispatchSemaphore(value: 0)
        let releaseProbes = DispatchSemaphore(value: 0)
        defer { releaseProbes.signal() }
        var firstProbe = true
        let lock = NSLock()
        let prevClassifier = RecentDocumentHistory.mountedMoveClassifierForTesting
        defer { RecentDocumentHistory.mountedMoveClassifierForTesting = prevClassifier }
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            let shouldWait = lock.withLock { () -> Bool in
                if firstProbe {
                    firstProbe = false
                    return true
                }
                return false
            }
            if shouldWait {
                firstEntered.signal()
                _ = releaseProbes.wait(timeout: .now() + 5.0)
            }
            return true
        }

        var completedProbes = 0
        for step in 1...21 {
            let next = URL(fileURLWithPath: "/tmp/r42-f15-chain-\(step).md")
            history.recordMountedDocumentURLChange(from: current, to: next) {
                completedProbes += 1
            }
            current = next
        }
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 3.0), .success)
        releaseProbes.signal()

        XCTAssertTrue(waitUntil(timeout: 4.0) {
            completedProbes == 21 && history.urls.count == 20 && history.urls.first == current
        }, "All 19 unrelated entries plus the final renamed path must survive 21 chained renames")
        for u in unrelated {
            XCTAssertTrue(history.urls.contains(u), "Unrelated recent document \(u.lastPathComponent) must not be evicted")
        }
    }

    // MARK: - F-16: Second failed report preserves distinct incident's copy fallback underneath

    @MainActor
    func testF16_DistinctFailedReportsKeepBothCopyFallbacksReachableInOrder() throws {
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        let inc1 = ErrorIncident(kind: .renderer, source: .quicklook, phase: .failed, scope: UUID(), environment: [:], settings: [:], stage: "katex")
        let inc2 = ErrorIncident(kind: .renderer, source: .quicklook, phase: .failed, scope: UUID(), environment: [:], settings: [:], stage: "mermaid")
        let draft1 = IncidentDraft(inc1)
        draft1.notes = "FIRST-INCIDENT-UNIQUE-NOTES"
        let draft2 = IncidentDraft(inc2)
        draft2.notes = "SECOND-INCIDENT-UNIQUE-NOTES"

        var copiedTexts: [String] = []
        IncidentNotice.copyReportWriter = { text in
            copiedTexts.append(text)
            return true
        }

        IncidentNotice.fallback(in: hostView, draft: draft1)
        IncidentNotice.fallback(in: hostView, draft: draft2)

        let fallbacks = hostView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.isFallbackOverlay }
        XCTAssertEqual(fallbacks.count, 2, "Both distinct incident fallbacks must remain mounted")
        let top = try XCTUnwrap(fallbacks.first { !$0.isHidden })
        XCTAssertEqual(top.incidentForTesting.id, inc2.id)

        top.triggerCloseForTesting()
        let revealed = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.first { !$0.isHidden })
        XCTAssertEqual(revealed.incidentForTesting.id, inc1.id)
        revealed.performPrimaryRecoveryForTesting()
        XCTAssertEqual(copiedTexts.count, 1)
        XCTAssertTrue(copiedTexts[0].contains("FIRST-INCIDENT-UNIQUE-NOTES"))
    }

    // MARK: - F-17: Recording 90 renderer errors near EOF reuses one cached LineIndex instead of 90 full scans

    func testF17_Recording90RendererErrorsNearEOFReusesCachedLineIndexWithExactExcerpts() {
        var lines: [String] = []
        lines.reserveCapacity(12_000)
        for i in 1...12_000 {
            lines.append("Line \(i): ordinary markdown content padding for realistic preview size")
        }
        let doc = lines.joined(separator: "\n")
        let url = isolation.rootDirectory.appendingPathComponent("f17-large.md")

        let registry = RendererErrorRegistry()
        _ = registry.beginDocument()
        registry.sourceContext = { (doc, url) }

        FeedbackMaterialContext.LineIndex.scanCountForTesting = 0
        var capturedExcerpts: [String] = []
        for idx in 0..<90 {
            let lineNum = 11_900 + idx
            let errID = "\(idx + 1)"
            let rec = registry.receive([
                "action": "record",
                "id": errID,
                "kind": "math",
                "generation": registry.scope.uuidString,
                "lineStart": lineNum,
                "lineEnd": lineNum
            ])
            XCTAssertNotNil(rec)
            if let excerpt = registry.materialContextForTesting(id: errID)?.sample {
                capturedExcerpts.append(excerpt)
            }
        }

        XCTAssertEqual(FeedbackMaterialContext.LineIndex.scanCountForTesting, 1,
                       "All 90 errors on the same immutable snapshot must share a single LineIndex build")
        XCTAssertEqual(capturedExcerpts.count, 90)
        XCTAssertTrue(capturedExcerpts.first?.contains("Line 11900:") == true)
        XCTAssertTrue(capturedExcerpts.last?.contains("Line 11989:") == true)
    }

    // MARK: - F-18: Third distinct issue association rejects with conflictChanged instead of silently dropping B

    func testF18_ThirdDistinctIssueAssociationRejectsWithConflictChangedPreservingLockedPair() throws {
        let incidentID = UUID()
        let created = Date(timeIntervalSince1970: 1000)
        let issueA = FeedbackIssue(number: 101, title: "A", body: "", author: "Alice", createdAt: created)
        let issueB = FeedbackIssue(number: 202, title: "B", body: "", author: "Alice", createdAt: created)
        let issueC = FeedbackIssue(number: 303, title: "C", body: "", author: "Alice", createdAt: created)

        let unlinkedReport = FeedbackTrackedReport(incident: incidentID, date: created, issue: nil)
        var diskState = FeedbackFollowUpState(reports: [unlinkedReport])

        // Session 1 associates A (#101)
        let sessionA = FeedbackFollowUpState(reports: [FeedbackTrackedReport(incident: incidentID, date: created, issue: issueA)])
        try diskState.mergeAtomicDelta(from: sessionA, loadedFromDisk: [incidentID], untracked: [])
        XCTAssertEqual(diskState.reports.first?.issue?.number, 101)

        // Session 2 associates B (#202) -> creates unresolved conflict (primary 101, conflict 202)
        let sessionB = FeedbackFollowUpState(reports: [FeedbackTrackedReport(incident: incidentID, date: created, issue: issueB)])
        try diskState.mergeAtomicDelta(from: sessionB, loadedFromDisk: [incidentID], untracked: [])
        XCTAssertEqual(diskState.reports.first?.issue?.number, 101)
        XCTAssertEqual(diskState.reports.first?.conflictingIssue?.number, 202)

        // Session 3 associates C (#303) from unlinked baseline -> MUST throw conflictChanged and keep (101, 202)!
        let sessionC = FeedbackFollowUpState(reports: [FeedbackTrackedReport(incident: incidentID, date: created, issue: issueC)])
        var threwConflictChanged = false
        do {
            try diskState.mergeAtomicDelta(from: sessionC, loadedFromDisk: [incidentID], untracked: [])
        } catch FeedbackStateError.conflictChanged(let failedID, let latestDisk) {
            threwConflictChanged = (failedID == incidentID
                && latestDisk.reports.first?.issue?.number == 101
                && latestDisk.reports.first?.conflictingIssue?.number == 202)
        }
        XCTAssertTrue(threwConflictChanged,
                      "Third distinct candidate C must throw conflictChanged instead of overwriting unresolved conflict B")
        XCTAssertEqual(diskState.reports.first?.issue?.number, 101)
        XCTAssertEqual(diskState.reports.first?.conflictingIssue?.number, 202)
        _ = sessionA
    }

    // MARK: - F-19: Unread self-reply is purged when unknown author resolves to issue author; third-party author updates across reload

    func testF19_ReconcilingUnknownReplyAuthorPurgesSelfReplyAndUpdatesThirdPartyAcrossReload() throws {
        let incidentID = UUID()
        let created = Date(timeIntervalSince1970: 1000)
        let issue = FeedbackIssue(number: 55, title: "Issue 55", body: "", author: "Alice", createdAt: created)
        var state = FeedbackFollowUpState(reports: [FeedbackTrackedReport(incident: incidentID, date: created, issue: issue)])

        // Poll 1: comments 10 and 20 arrive with empty author login -> retained as unread.
        let c10Unknown = FeedbackReply(id: 10, author: "", body: "Alice self comment", createdAt: Date(timeIntervalSince1970: 1100))
        let c20Unknown = FeedbackReply(id: 20, author: "", body: "Bob maintainer comment", createdAt: Date(timeIntervalSince1970: 1200))
        state.merge(number: 55, replies: [c10Unknown, c20Unknown])
        XCTAssertEqual(state.reports[0].replies.map(\.id), [10, 20])
        let staleDiskSnapshot = state

        // Poll 2: GitHub returns corrected authors (10 -> "alice" self-reply, 20 -> "Bob" third-party)!
        let c10Self = FeedbackReply(id: 10, author: "alice", body: "Alice self comment", createdAt: Date(timeIntervalSince1970: 1100))
        let c20Bob = FeedbackReply(id: 20, author: "Bob", body: "Bob maintainer comment", createdAt: Date(timeIntervalSince1970: 1200))
        state.merge(number: 55, replies: [c10Self, c20Bob])
        XCTAssertEqual(state.reports[0].replies.map(\.id), [20],
                       "Comment 10 identified as issue author Alice must be purged instead of staying unread")
        XCTAssertEqual(state.reports[0].replies.first?.author, "Bob",
                       "Third-party reply author must update from empty to Bob")

        // Round-trip through JSON encoding and atomic merge against stale disk snapshot containing unknown c10!
        var diskAfterMerge = staleDiskSnapshot
        try diskAfterMerge.mergeAtomicDelta(
            from: state,
            loadedFromDisk: [incidentID],
            untracked: [],
            loadedPrimariesFromDisk: [incidentID: 55]
        )
        let encoded = try JSONEncoder().encode(diskAfterMerge)
        let reloaded = try JSONDecoder().decode(FeedbackFollowUpState.self, from: encoded)
        XCTAssertEqual(reloaded.reports[0].replies.map(\.id), [20],
                       "Purged self-reply must stay purged after atomic disk merge and JSON reload")
        XCTAssertEqual(reloaded.reports[0].replies.first?.author, "Bob")
    }

    // MARK: - F-20: Unconfirmed timeouts announce unconfirmed titles, accessibility labels, and timeout phase in all 6 locales

    @MainActor
    func testF20_UnconfirmedOpenSearchAndGitHubAnnounceUnconfirmedTitlesAndTimeoutPhaseAcrossSixLocales() throws {
        let file = isolation.rootDirectory.appendingPathComponent("f20.md")
        try "# Test\n".write(to: file, atomically: true, encoding: .utf8)

        let locales = ["en", "zh-Hans", "de", "es", "fr", "ar"]
        for locale in locales {
            LocalizationManager.bootstrapInProcess(initialPreference: locale)
            let vc = makeIsolatedController()
            _ = vc.view
            vc.webView?.stopLoading()
            vc.setWebViewLoadedForTesting(true)
            vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
            vc.evalScriptRunnerForTesting = { _, cb in cb(nil, nil) }

            let prep = expectation(description: "prep-\(locale)")
            vc.preparePreviewOfFile(at: file) { _ in prep.fulfill() }
            wait(for: [prep], timeout: 5.0)
            XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

            // 1. Unconfirmed Search launch
            vc.searchDocumentOutcomeOpener = { _, cb in cb(.unconfirmedTimeout) }
            vc.triggerSearchRequestForTesting()
            XCTAssertTrue(waitUntil { vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "search-open" } })
            let searchNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.incidentForTesting.stage == "search-open" })
            XCTAssertEqual(searchNotice.incidentForTesting.phase, .timeout)
            XCTAssertEqual(searchNotice.incidentForTesting.displayTitle, "Opening search was not confirmed")
            XCTAssertEqual(searchNotice.accessibilityLabel(), ErrorFeedback.text("Opening search was not confirmed"))
            XCTAssertNotEqual(searchNotice.accessibilityLabel(), ErrorFeedback.text(FailureKind.search.title))

            // 2. Unconfirmed Open Document launch
            vc.readingDocumentOutcomeOpener = { _, cb in cb(.unconfirmedTimeout) }
            vc.triggerOpenInAppFromLinkFailureForTesting()
            XCTAssertTrue(waitUntil { vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "open-document" } })
            let openNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.incidentForTesting.stage == "open-document" })
            XCTAssertEqual(openNotice.incidentForTesting.phase, .timeout)
            XCTAssertEqual(openNotice.incidentForTesting.displayTitle, "Opening document was not confirmed")
            XCTAssertEqual(openNotice.accessibilityLabel(), ErrorFeedback.text("Opening document was not confirmed"))
            XCTAssertNotEqual(openNotice.accessibilityLabel(), ErrorFeedback.text(FailureKind.fileRead.title))

            // 3. Unconfirmed GitHub launch
            vc.githubRepositoryOutcomeOpenerForTesting = { cb in cb(.unconfirmedTimeout) }
            vc.simulateLinkClickForTesting(GitHubStar.repository.absoluteString)
            XCTAssertTrue(waitUntil { vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "github-open" } })
            let ghNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.incidentForTesting.stage == "github-open" })
            XCTAssertEqual(ghNotice.incidentForTesting.phase, .timeout)
            XCTAssertEqual(ghNotice.incidentForTesting.displayTitle, "Opening GitHub was not confirmed")
            XCTAssertEqual(ghNotice.accessibilityLabel(), ErrorFeedback.text("Opening GitHub was not confirmed"))
            XCTAssertNotEqual(ghNotice.accessibilityLabel(), ErrorFeedback.text(FailureKind.browser.title))
        }
    }

    // MARK: - F-21: Review Feedback preview matches GitHub prefilled report header with diagnostics on and off

    @MainActor
    func testF21_ReviewFeedbackPreviewMatchesGitHubPrefilledIncidentHeaderWithDiagnosticsOnAndOff() throws {
        let opIncident = ErrorIncident(
            kind: .exportPDF,
            source: .app,
            phase: .failed,
            scope: UUID(),
            environment: ["app": "1.0.0"],
            settings: ["theme": "system"],
            stage: "load-renderer"
        )
        let draftOff = IncidentDraft(opIncident)
        draftOff.includeDiagnostics = false
        let controlsOff = IncidentFeedbackControls(draft: draftOff)
        let previewOff = controlsOff.previewedReviewReportForTesting()
        let urlOff = opIncident.feedbackURLWithMetadata(includeDiagnostics: false, notes: draftOff.notes).url
        let bodyOff = try XCTUnwrap(URLComponents(url: urlOff, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "body" }?.value)

        XCTAssertTrue(previewOff.contains(opIncident.id.uuidString),
                      "Review Feedback preview must show the exact Incident UUID that GitHub prefills even when diagnostics are off")
        XCTAssertTrue(bodyOff.contains(opIncident.id.uuidString))
        XCTAssertEqual(previewOff, draftOff.finalReportText)

        let draftOn = IncidentDraft(opIncident)
        draftOn.includeDiagnostics = true
        let controlsOn = IncidentFeedbackControls(draft: draftOn)
        let previewOn = controlsOn.previewedReviewReportForTesting()
        XCTAssertTrue(previewOn.contains(opIncident.id.uuidString))
        XCTAssertTrue(previewOn.contains("exportPDF"))
        XCTAssertTrue(previewOn.contains("load-renderer"))
    }
}
