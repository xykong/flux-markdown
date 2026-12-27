import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class QS43MockSchemeTask: NSObject, WKURLSchemeTask {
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

/// Isolated regression tests for Round 43 Wave R43-2 (Quick Look & Shared Core: F-01..F-10).
final class Round43SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var savedJourneySnapshot: Data?

    override func setUp() {
        super.setUp()
        isolation = TestEnvironmentIsolationGuard(label: "r43-shared")
        savedJourneySnapshot = UserDefaults.standard.data(forKey: "ReadingJourneyRecordsV1")
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        PDFPrintOperationRunner.stagingCleanupWaitTimeoutForTesting = nil
        PDFPrintOperationRunner.beforeMainDeliveryAfterFinishCommitHookForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        if let savedJourneySnapshot {
            UserDefaults.standard.set(savedJourneySnapshot, forKey: "ReadingJourneyRecordsV1")
        } else {
            UserDefaults.standard.removeObject(forKey: "ReadingJourneyRecordsV1")
        }
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        PDFPrintOperationRunner.stagingCleanupWaitTimeoutForTesting = nil
        PDFPrintOperationRunner.beforeMainDeliveryAfterFinishCommitHookForTesting = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        isolation.tearDown()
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

    private func makeTinyPNG(marker: UInt8) -> Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, marker, marker, marker, marker])
    }

    // MARK: - F-01: PDFPublicationArbiter preserves displaced-file conflict metadata across deadline races

    func testF01_PDFArbiterPreservesHiddenAndVisibleConflictAcrossDeadlineBeforeMainDelivery() throws {
        for isHiddenScenario in [true, false] {
            let dir = isolation.rootDirectory.appendingPathComponent("f01-\(isHiddenScenario ? "hidden" : "visible")")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent("report.pdf")
            let staging = dir.appendingPathComponent(".flux-pdf-\(UUID().uuidString).pdf")
            try Data("original-pdf".utf8).write(to: dest)
            let expectedRev = try XCTUnwrap(BoundedFileReader.revision(at: dest))
            try Data("%PDF-1.7 new-export".utf8).write(to: staging)

            PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
                let tmp = dir.appendingPathComponent("competing-\(UUID().uuidString).tmp")
                try? Data("competing-user-bytes".utf8).write(to: tmp)
                _ = Darwin.rename(tmp.path, target.path)
            }
            PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in EIO }
            if isHiddenScenario {
                PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }
            } else {
                PrivateFileWriter.preserveDisplacedHookForTesting = nil
            }

            let arbiter = PDFPublicationArbiter()
            let queue = DestinationPublicationQueue()
            let ticket = queue.reserveTicket(for: dest)
            let ioQueue = DispatchQueue(label: "r43.f01.io.\(isHiddenScenario)")

            var offMainResult: PDFPublicationArbiter.TerminalResult?
            var deadlineOutcome: PDFPublicationArbiter.ExternalInterruptOutcome?
            var mainPreserved: (URL, Bool)?
            var mainCompleted: Bool?

            PDFPrintOperationRunner.beforeMainDeliveryAfterFinishCommitHookForTesting = {
                // Simulate the GUI deadline running AFTER `finishCommit` and BEFORE main-queue delivery!
                deadlineOutcome = arbiter.resolveExternalInterruptWithResult()
            }

            let runner = PDFPrintOperationRunner(
                stagingURL: staging,
                destinationURL: dest,
                protectedInputURLs: [],
                protectedInputIdentity: nil,
                ioQueue: ioQueue,
                arbiter: arbiter,
                destinationTicket: ticket,
                destinationExpectation: .replaceExisting(expectedRev),
                publicationQueue: queue,
                beginCommit: nil,
                onCommitResultSettledOffMain: { result in
                    offMainResult = result
                },
                onPreservedConflict: { url, hidden in
                    mainPreserved = (url, hidden)
                },
                completion: { ok in
                    mainCompleted = ok
                }
            )

            let dummyOp = NSPrintOperation(view: NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100)))
            runner.printOperationDidRun(dummyOp, success: true, contextInfo: nil)

            XCTAssertTrue(waitUntil(timeout: 5.0) { mainCompleted != nil })
            XCTAssertEqual(mainCompleted, false)

            let expectedConflict = try XCTUnwrap(offMainResult?.preservedConflict)
            XCTAssertEqual(offMainResult?.succeeded, false)
            XCTAssertEqual(expectedConflict.isHidden, isHiddenScenario)
            XCTAssertTrue(FileManager.default.fileExists(atPath: expectedConflict.url.path))
            let survivingBytes = try Data(contentsOf: expectedConflict.url)
            XCTAssertEqual(survivingBytes, Data("competing-user-bytes".utf8))

            XCTAssertEqual(deadlineOutcome, .alreadyCompleted(PDFPublicationArbiter.TerminalResult(
                succeeded: false,
                preservedConflict: expectedConflict
            )))
            XCTAssertEqual(arbiter.completedResult, offMainResult)
            XCTAssertEqual(mainPreserved?.0.standardizedFileURL, expectedConflict.url.standardizedFileURL)
            XCTAssertEqual(mainPreserved?.1, isHiddenScenario)
        }
    }

    // MARK: - F-02: Stale writer cannot replace unresolved unlinked conflict candidate

    func testF02_StaleWriterCannotOverwriteUnresolvedUnlinkedConflictCandidate() throws {
        let storeURL = isolation.rootDirectory.appendingPathComponent("f02-follow-up.json")
        let idX = UUID()
        let idY = UUID()
        let idZ = UUID()
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        var initial = FeedbackFollowUpState()
        initial.register(incident: idX, date: now)
        initial.register(incident: idY, date: now)
        initial.register(incident: idZ, date: now)
        try FeedbackFollowUpState.updateAtomically(at: storeURL) { disk in
            disk = initial
        }
        let loadedIDs: Set<UUID> = [idX, idY, idZ]

        let issue1 = FeedbackIssue(number: 1, title: "Issue 1", body: "", author: "alice", createdAt: now)
        let issue2 = FeedbackIssue(number: 2, title: "Issue 2", body: "", author: "bob", createdAt: now)

        // Instance 1 saves Y -> #1 and Z -> #2.
        var inst1 = initial
        try inst1.associate(incident: idY, candidates: [issue1], manual: true)
        try inst1.associate(incident: idZ, candidates: [issue2], manual: true)
        try FeedbackFollowUpState.updateAtomically(at: storeURL) { disk in
            try disk.mergeAtomicDelta(from: inst1, loadedFromDisk: loadedIDs, untracked: [])
        }

        // Instance 2 (stale snapshot) manually links X -> #1; since Y owns #1, X stays unlinked with conflictingIssue = #1.
        var inst2 = initial
        try inst2.associate(incident: idX, candidates: [issue1], manual: true)
        try FeedbackFollowUpState.updateAtomically(at: storeURL) { disk in
            try disk.mergeAtomicDelta(from: inst2, loadedFromDisk: loadedIDs, untracked: [])
        }

        let afterInst2 = try FeedbackFollowUpState.load(from: storeURL)
        XCTAssertNil(afterInst2.reports.first(where: { $0.incident == idX })?.issue)
        XCTAssertEqual(afterInst2.reports.first(where: { $0.incident == idX })?.conflictingIssue?.number, 1)

        // Instance 3 (stale, never saw or cleared X's conflict #1) tries to link X -> #2 (owned by Z).
        var inst3 = initial
        try inst3.associate(incident: idX, candidates: [issue2], manual: true)
        var threwConflict = false
        do {
            try FeedbackFollowUpState.updateAtomically(at: storeURL) { disk in
                try disk.mergeAtomicDelta(from: inst3, loadedFromDisk: loadedIDs, untracked: [])
            }
        } catch FeedbackStateError.conflictChanged(let incidentID, let latestDisk) {
            threwConflict = true
            XCTAssertEqual(incidentID, idX)
            XCTAssertEqual(latestDisk.reports.first(where: { $0.incident == idX })?.conflictingIssue?.number, 1)
        }
        XCTAssertTrue(threwConflict, "Stale writer must get conflictChanged instead of overwriting #1 with #2")

        let afterRejected = try FeedbackFollowUpState.load(from: storeURL)
        XCTAssertNil(afterRejected.reports.first(where: { $0.incident == idX })?.issue)
        XCTAssertEqual(afterRejected.reports.first(where: { $0.incident == idX })?.conflictingIssue?.number, 1)
        XCTAssertEqual(afterRejected.reports.first(where: { $0.incident == idY })?.issue?.number, 1)
        XCTAssertEqual(afterRejected.reports.first(where: { $0.incident == idZ })?.issue?.number, 2)

        // Same-number retry (X -> #1) remains idempotent without throwing conflictChanged.
        try FeedbackFollowUpState.updateAtomically(at: storeURL) { disk in
            try disk.mergeAtomicDelta(from: inst2, loadedFromDisk: loadedIDs, untracked: [])
        }
        XCTAssertEqual(try FeedbackFollowUpState.load(from: storeURL).reports.first(where: { $0.incident == idX })?.conflictingIssue?.number, 1)

        // Direct mergeRecoveredDiskHistory defense-in-depth also preserves #1 without explicit clear marker.
        var direct = inst3
        direct.mergeRecoveredDiskHistory(afterRejected, compact: true)
        XCTAssertEqual(direct.reports.first(where: { $0.incident == idX })?.conflictingIssue?.number, 1)

        // Explicit clear marker for exact disk conflict #1 authorizes recording #2.
        try FeedbackFollowUpState.updateAtomically(at: storeURL) { disk in
            try disk.mergeAtomicDelta(
                from: inst3,
                loadedFromDisk: loadedIDs,
                untracked: [],
                clearedUnlinkedConflicts: [idX: 1]
            )
        }
        let afterExplicitClear = try FeedbackFollowUpState.load(from: storeURL)
        XCTAssertNil(afterExplicitClear.reports.first(where: { $0.incident == idX })?.issue)
        XCTAssertEqual(afterExplicitClear.reports.first(where: { $0.incident == idX })?.conflictingIssue?.number, 2)
    }

    // MARK: - F-03: Late rendererReady and navigation failures cannot revive an expired Quick Look load

    @MainActor
    func testF03_LateRendererReadyAndNavigationFailuresIgnoredAfterHandshakeTimeout() throws {
        let mdFile = isolation.rootDirectory.appendingPathComponent("f03.md")
        try "# Hello F-03\n".write(to: mdFile, atomically: true, encoding: .utf8)

        let vc = PreviewViewController()
        vc.appearancePreferences = isolation.preference
        vc.suppressRendererReadyForTesting = true
        vc.handshakeTimeoutIntervalForTesting = 0.08
        _ = vc.view

        var renderCount = 0
        vc.asyncScriptRunnerForTesting = { _, cb in
            renderCount += 1
            cb(.success(["status": ["status": "completed"]]))
        }

        let prep = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: mdFile) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            vc.isRendererReloadNeededForTesting && vc.hasVisibleFailureNoticeForTesting(kind: .renderer)
        })
        let expiredWebView = try XCTUnwrap(vc.webView)
        XCTAssertFalse(vc.isWebViewLoadedForTesting)
        XCTAssertEqual(renderCount, 0)

        for notice in vc.currentAllNoticesForTesting() {
            notice.triggerCloseForTesting()
        }
        XCTAssertEqual(vc.currentAllNoticesForTesting().count, 0)

        // Allow genuine logger messages through and deliver a late `rendererReady` from the SAME expired WebView!
        vc.suppressRendererReadyForTesting = false
        let lateMessageDelivered = expectation(description: "late rendererReady evaluated")
        expiredWebView.evaluateJavaScript("window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.logger && window.webkit.messageHandlers.logger.postMessage('rendererReady');") { _, _ in
            lateMessageDelivered.fulfill()
        }
        wait(for: [lateMessageDelivered], timeout: 5.0)

        let lateNavErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        vc.webView(expiredWebView, didFail: nil, withError: lateNavErr)
        vc.webView(expiredWebView, didFailProvisionalNavigation: nil, withError: lateNavErr)

        _ = waitUntil(timeout: 0.25) { false }
        XCTAssertFalse(vc.isWebViewLoadedForTesting, "Expired generation must reject late rendererReady")
        XCTAssertEqual(renderCount, 0, "Expired generation must not trigger a render")
        XCTAssertEqual(vc.currentAllNoticesForTesting().count, 0, "Late navigation failures on expired generation must not re-present notices")

        // Start a fresh generation via forced manual reload: replacement WebView handshake must succeed.
        vc.handshakeTimeoutIntervalForTesting = 5.0
        let reloadDone = expectation(description: "fresh generation reload")
        vc.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            reloadDone.fulfill()
        }
        wait(for: [reloadDone], timeout: 10.0)
        XCTAssertNotIdentical(vc.webView, expiredWebView)
        XCTAssertTrue(vc.isWebViewLoadedForTesting)
        XCTAssertEqual(renderCount, 1)
    }

    // MARK: - F-04: Stopping Follow or status-probe suspension detaches and cancels queued manual reloads

    @MainActor
    func testF04_StopFollowDoesNotLeakQueuedManualReloadOntoNextHeadRead() throws {
        let mdFile = isolation.rootDirectory.appendingPathComponent("f04-stop.md")
        try "line 1\nline 2\n".write(to: mdFile, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { _, cb in cb(nil, nil) }

        let prep = expectation(description: "prep")
        vc.preparePreviewOfFile(at: mdFile) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        let lock = NSLock()
        var tailReadEntered = false
        var headReadCount = 0
        let releaseTail = DispatchSemaphore(value: 0)
        defer { releaseTail.signal() }

        vc.reloadFileReaderForTesting = { url, limit, _, _, prevTail, following, rejectSym, shouldCancel in
            if following {
                lock.withLock { tailReadEntered = true }
                _ = releaseTail.wait(timeout: .now() + 5.0)
                return try PreviewFileReader.readTail(url, window: limit, previous: prevTail, rejectSymlink: rejectSym, shouldCancel: shouldCancel)
            } else {
                lock.withLock { headReadCount += 1 }
                return try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSym, shouldCancel: shouldCancel)
            }
        }

        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { lock.withLock { tailReadEntered } })

        var queuedOutcomes: [QuickLookReloadOutcome] = []
        vc.triggerManualReloadForTesting { outcome in
            queuedOutcomes.append(outcome)
        }
        vc.triggerReloadFileManuallyActionForTesting()

        vc.userStopsFollowingForTesting()
        XCTAssertEqual(queuedOutcomes, [.cancelled], "Stopping Follow must immediately settle Follow-era queued reload once as cancelled")

        releaseTail.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            lock.withLock { headReadCount >= 1 } && !vc.isFileReadInFlightForTesting
        })
        _ = waitUntil(timeout: 0.2) { false }

        XCTAssertEqual(lock.withLock { headReadCount }, 1, "Stopping Follow must perform exactly one head read")
        XCTAssertEqual(queuedOutcomes, [.cancelled], "Queued manual reload must settle exactly once")
        XCTAssertNotEqual(vc.lastToastMessageForTesting, NSLocalizedString("Document reloaded", comment: ""),
                          "Cancelled Follow-era reload must not display a stale reload toast")
    }

    @MainActor
    func testF04_StatusProbeSuspensionCancelsQueuedManualReloadPromptlyWithoutInheritedWork() throws {
        let mdFile = isolation.rootDirectory.appendingPathComponent("f04-suspend.md")
        try "line 1\nline 2\n".write(to: mdFile, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb("malformed-status", nil)
            } else {
                cb(nil, nil)
            }
        }

        let prep = expectation(description: "prep")
        vc.preparePreviewOfFile(at: mdFile) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        let lock = NSLock()
        var tailReadCount = 0
        var headReadCount = 0
        let releaseFirstTail = DispatchSemaphore(value: 0)
        defer { releaseFirstTail.signal() }

        vc.reloadFileReaderForTesting = { url, limit, _, _, prevTail, following, rejectSym, shouldCancel in
            if following {
                let n = lock.withLock { () -> Int in
                    tailReadCount += 1
                    return tailReadCount
                }
                if n == 1 {
                    _ = releaseFirstTail.wait(timeout: .now() + 5.0)
                }
                return try PreviewFileReader.readTail(url, window: limit, previous: prevTail, rejectSymlink: rejectSym, shouldCancel: shouldCancel)
            } else {
                lock.withLock { headReadCount += 1 }
                return try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSym, shouldCancel: shouldCancel)
            }
        }

        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { lock.withLock { tailReadCount == 1 } })

        var queuedOutcomes: [QuickLookReloadOutcome] = []
        vc.triggerManualReloadForTesting { outcome in
            queuedOutcomes.append(outcome)
        }

        vc.triggerFollowPollTickForTesting()
        vc.triggerFollowPollTickForTesting()
        vc.triggerFollowPollTickForTesting()

        XCTAssertTrue(vc.followSuspendedByStatusProbeFailureForTesting)
        XCTAssertEqual(queuedOutcomes, [.cancelled], "Status-probe suspension must cancel queued manual reload promptly while tail reader is still blocked")

        releaseFirstTail.signal()
        _ = waitUntil(timeout: 0.25) { false }
        XCTAssertEqual(lock.withLock { headReadCount }, 0)
        XCTAssertEqual(lock.withLock { tailReadCount }, 1)
        XCTAssertEqual(queuedOutcomes, [.cancelled])

        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb(["active": true, "paused": false, "selected": false, "copying": false], nil)
            } else {
                cb(nil, nil)
            }
        }
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { lock.withLock { tailReadCount == 2 } && !vc.isFileReadInFlightForTesting })
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(lock.withLock { tailReadCount }, 2)
        XCTAssertEqual(lock.withLock { headReadCount }, 0)
        XCTAssertEqual(queuedOutcomes, [.cancelled])
    }

    // MARK: - F-05: Directory symlink retarget after read cannot mix dir A's text with dir B's images

    @MainActor
    func testF05_DirectorySymlinkRetargetAfterReadPinsImagesBaseAndDocumentIDToReadDirectory() throws {
        let dirA = isolation.rootDirectory.appendingPathComponent("f05-dirA")
        let dirB = isolation.rootDirectory.appendingPathComponent("f05-dirB")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let pngA = makeTinyPNG(marker: 0xAA)
        let pngB = makeTinyPNG(marker: 0xBB)
        let noteA = dirA.appendingPathComponent("note.md")
        let noteB = dirB.appendingPathComponent("note.md")
        let logoA = dirA.appendingPathComponent("logo.png")
        let logoB = dirB.appendingPathComponent("logo.png")
        try "# Doc A\n\n![Logo](logo.png)\n".write(to: noteA, atomically: true, encoding: .utf8)
        try "# Doc B\n\n![Logo](logo.png)\n".write(to: noteB, atomically: true, encoding: .utf8)
        try pngA.write(to: logoA)
        try pngB.write(to: logoB)

        let currentLink = isolation.rootDirectory.appendingPathComponent("f05-current")
        try FileManager.default.createSymbolicLink(at: currentLink, withDestinationURL: dirA)
        let noteURL = currentLink.appendingPathComponent("note.md")

        let canonicalDirA = dirA.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalNoteA = noteA.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalDirB = dirB.standardizedFileURL.resolvingSymlinksInPath().path
        let expectedBase64A = pngA.base64EncodedString()
        let unexpectedBase64B = pngB.base64EncodedString()

        let vc = makeIsolatedController()
        _ = vc.view
        vc.webView?.stopLoading()
        vc.setWebViewLoadedForTesting(true)

        var capturedScript: String?
        vc.asyncScriptRunnerForTesting = { script, cb in
            capturedScript = script
            cb(.success(["status": ["status": "completed"]]))
        }
        vc.evalScriptRunnerForTesting = { _, cb in cb(nil, nil) }

        vc.prepareFileReaderWithPolicyForTesting = { url, limit, rejectSymlink, shouldCancel in
            let snap = try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSymlink, shouldCancel: shouldCancel)
            try? FileManager.default.removeItem(at: currentLink)
            try FileManager.default.createSymbolicLink(at: currentLink, withDestinationURL: dirB)
            return snap
        }

        let prep = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: noteURL) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil(timeout: 5.0) { vc.hasCommittedUsableRenderForTesting && capturedScript != nil })

        let script = try XCTUnwrap(capturedScript)
        let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: canonicalNoteA)
        XCTAssertTrue(script.contains(expectedDocID), "documentId must match directory A")
        XCTAssertTrue(script.contains(canonicalDirA.replacingOccurrences(of: "/", with: "\\/")) || script.contains(canonicalDirA),
                      "baseUrl must stay pinned to directory A")
        XCTAssertFalse(script.contains(canonicalDirB.replacingOccurrences(of: "/", with: "\\/")) || script.contains(canonicalDirB),
                       "baseUrl must not drift to directory B")
        XCTAssertTrue(script.contains(expectedBase64A), "Inline image payload must carry directory A's logo.png")
        XCTAssertFalse(script.contains(unexpectedBase64B), "Inline image payload must never mix directory B's logo.png into directory A's document")
        XCTAssertEqual(vc.committedDocumentCanonicalBaseDirectoryForTesting?.path, canonicalDirA)

        let scheme = try XCTUnwrap(vc.localSchemeHandlerForTesting)
        let rv = vc.currentRenderVersionForTesting
        let canonicalLogoA = logoA.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalLogoB = logoB.standardizedFileURL.resolvingSymlinksInPath().path
        let taskA = QS43MockSchemeTask(url: URL(string: "local-md://\(canonicalLogoA)?v=\(rv)")!)
        let taskB = QS43MockSchemeTask(url: URL(string: "local-md://\(canonicalLogoB)?v=\(rv)")!)
        let webView = try XCTUnwrap(vc.webView)
        scheme.webView(webView, start: taskA)
        scheme.webView(webView, start: taskB)
        XCTAssertTrue(waitUntil(timeout: 3.0) { taskA.finished && taskB.failedError != nil })
        XCTAssertEqual(taskA.receivedData, pngA)
        XCTAssertNotNil(taskB.failedError)
    }

    // MARK: - F-06: Nested image tokens inside outer image alt text do not consume Quick Look's 32-image allowance

    func testF06_NestedImagesInAltTextSuppressedWhilePreservingLinkedAndFailedOuterImages() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06-alt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        for i in 0..<32 {
            try makeTinyPNG(marker: UInt8(i)).write(to: dir.appendingPathComponent("inner\(i).png"))
        }
        for (name, byte): (String, UInt8) in [
            ("outer.png", 0xE0),
            ("end.png", 0xE1),
            ("icon.png", 0xE2),
            ("kept.png", 0xE3),
            ("ghost.png", 0xE4),
        ] {
            try makeTinyPNG(marker: byte).write(to: dir.appendingPathComponent(name))
        }

        let innerTokens = (0..<32).map { "![i\($0)](inner\($0).png)" }.joined(separator: " ")
        let markdown = """
        ![\(innerTokens) <img src="ghost.png">](outer.png)

        ![end](end.png)

        [![icon](icon.png)](page.md)

        ![![kept](kept.png) unfinished outer
        """
        let docURL = dir.appendingPathComponent("doc.md")
        try markdown.write(to: docURL, atomically: true, encoding: .utf8)

        let analysis = MarkdownImageDataCollector.analyze(
            from: docURL,
            content: markdown,
            limits: .default,
            includeInlinePayload: true
        )
        let authorizedNames = Set(analysis.authorizedResources.map { $0.canonicalURL.lastPathComponent })
        XCTAssertEqual(authorizedNames, Set(["outer.png", "end.png", "icon.png", "kept.png"]),
                       "Outer image alt tokens and raw HTML inside alt must be suppressed while preserving visible, linked, and failed-outer images")
        XCTAssertEqual(analysis.inlinePayload.assets.values.count, 4)

        // Verify FeedbackReproduction reference scanner matches the exact same 4 real image destinations.
        let reproRefs = FeedbackReproduction.references(markdown)
        XCTAssertEqual(Set(reproRefs), Set(["outer.png", "end.png", "icon.png", "kept.png"]))
        XCTAssertFalse(reproRefs.contains("inner0.png"))
        XCTAssertFalse(reproRefs.contains("inner31.png"))
        XCTAssertFalse(reproRefs.contains("ghost.png"))
    }

    // MARK: - F-07: Superseded PDF after confirmation waits boundedly for staging cleanup before queue drains

    func testF07_SupersededPDFPostConfirmationWaitsForStagingCleanupBeforeFlushDrains() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-pdf")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("out.pdf")
        try Data("existing-dest".utf8).write(to: dest)

        let stagingA = dir.appendingPathComponent(".flux-pdf-A.pdf")
        let stagingB = dir.appendingPathComponent(".flux-pdf-B.pdf")
        try Data("%PDF-1.7 export-A".utf8).write(to: stagingA)
        try Data("%PDF-1.7 export-B".utf8).write(to: stagingB)

        let queue = DestinationPublicationQueue()
        let ticketA = queue.reserveTicket(for: dest)
        let arbiterA = PDFPublicationArbiter()
        let arbiterB = PDFPublicationArbiter()

        let allowApproveA = DispatchSemaphore(value: 0)
        let releaseCleanupA = DispatchSemaphore(value: 0)
        defer {
            allowApproveA.signal()
            releaseCleanupA.signal()
        }

        let lock = NSLock()
        var confirmEnteredA = false
        var cleanupEnteredA = false
        var cleanupFinishedA = false
        var flushReturnedBeforeCleanup = false
        var flushSummary: DestinationPublicationQueue.FlushSummary?
        var completionsA = 0
        var completionsB = 0
        var outcomeB: Bool?

        PDFPrintOperationRunner.stagingCleanupWaitTimeoutForTesting = 1.5
        PDFPrintOperationRunner.removeStagingItemForTesting = { url in
            if url.lastPathComponent == stagingA.lastPathComponent {
                lock.withLock { cleanupEnteredA = true }
                _ = releaseCleanupA.wait(timeout: .now() + 3.0)
                try? FileManager.default.removeItem(at: url)
                lock.withLock { cleanupFinishedA = true }
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let runnerA = PDFPrintOperationRunner(
            stagingURL: stagingA,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "r43.f07.ioA"),
            arbiter: arbiterA,
            destinationTicket: ticketA,
            destinationExpectation: nil,
            publicationQueue: queue,
            replaceConfirmationProvider: { _, _ in
                lock.withLock { confirmEnteredA = true }
                _ = allowApproveA.wait(timeout: .now() + 5.0)
                return true
            },
            beginCommit: nil,
            completion: { _ in
                completionsA += 1
            }
        )

        let dummyOpA = NSPrintOperation(view: NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100)))
        runnerA.printOperationDidRun(dummyOpA, success: true, contextInfo: nil)
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { confirmEnteredA } })

        let ticketB = queue.reserveTicket(for: dest)
        let runnerB = PDFPrintOperationRunner(
            stagingURL: stagingB,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "r43.f07.ioB"),
            arbiter: arbiterB,
            destinationTicket: ticketB,
            destinationExpectation: nil,
            publicationQueue: queue,
            replaceConfirmationProvider: { _, _ in true },
            beginCommit: nil,
            completion: { ok in
                completionsB += 1
                outcomeB = ok
            }
        )
        let dummyOpB = NSPrintOperation(view: NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100)))
        runnerB.printOperationDidRun(dummyOpB, success: true, contextInfo: nil)

        allowApproveA.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { cleanupEnteredA } })

        queue.flushPendingWritesWithSummaryAsync(timeout: 3.0) { summary in
            let doneNow = lock.withLock { cleanupFinishedA }
            if !doneNow {
                lock.withLock { flushReturnedBeforeCleanup = true }
            }
            flushSummary = summary
        }

        _ = waitUntil(timeout: 0.12) { flushSummary != nil }
        XCTAssertNil(flushSummary, "Destination queue flush must not drain before superseded staging removal finishes")

        releaseCleanupA.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            flushSummary != nil && completionsA == 1 && completionsB == 1
        })

        XCTAssertFalse(lock.withLock { flushReturnedBeforeCleanup })
        XCTAssertEqual(flushSummary?.drained, true)
        XCTAssertEqual(outcomeB, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingA.path), "Superseded A staging PDF must be removed")
        XCTAssertEqual(try Data(contentsOf: dest), Data("%PDF-1.7 export-B".utf8))
    }

    // MARK: - F-08: Reused HostFileMonitor ignores prior document's revision during fallback descriptor adoption

    func testF08_ReusedHostFileMonitorAdoptsLateDescriptorForDocumentBAndRejectsRealInodeMismatch() throws {
        let fileA = isolation.rootDirectory.appendingPathComponent("f08-a.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("f08-b.md")
        try "A initial\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "B initial\n".write(to: fileB, atomically: true, encoding: .utf8)

        let lock = NSLock()
        var blockBOpen = false
        var bRevisionCallCount = 0
        var openBEntered = false
        var pollBEntered = false
        let releaseBOpen = DispatchSemaphore(value: 0)
        let releaseBPoll = DispatchSemaphore(value: 0)
        defer {
            releaseBOpen.signal()
            releaseBPoll.signal()
        }

        let monitor = HostFileMonitor(
            startupTimeout: 0.08,
            pollTimeout: 3.0,
            revisionProvider: { url in
                if url == fileB {
                    let callNum = lock.withLock { () -> Int in
                        bRevisionCallCount += 1
                        return bRevisionCallCount
                    }
                    // Call 1 is the startup `initialRev` before `openDescriptor`; call 2 is the
                    // fallback poll that must remain blocked while the late descriptor arrives.
                    if callNum >= 2 {
                        lock.withLock { pollBEntered = true }
                        _ = releaseBPoll.wait(timeout: .now() + 5.0)
                    }
                }
                return BoundedFileReader.revision(at: url)
            },
            openDescriptor: { url in
                if url == fileB && lock.withLock({ blockBOpen }) {
                    lock.withLock { openBEntered = true }
                    _ = releaseBOpen.wait(timeout: .now() + 5.0)
                }
                return Darwin.open(url.path, O_EVTONLY)
            }
        )
        defer { monitor.stop() }

        var initialA: BoundedFileReader.FileRevisionSnapshot?
        monitor.start(
            url: fileA,
            pollingInterval: 60.0,
            isStillActive: { true },
            onInitialRevision: { initialA = $0 },
            onPollRevision: { _ in },
            onWriteEvent: {},
            onRenameOrDelete: {}
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { initialA != nil })
        XCTAssertEqual(monitor.lastObservedDiskRevision, initialA)

        lock.withLock {
            blockBOpen = true
        }
        var writeEventsB = 0
        monitor.start(
            url: fileB,
            pollingInterval: 60.0,
            isStillActive: { true },
            onInitialRevision: { _ in },
            onPollRevision: { _ in },
            onWriteEvent: { writeEventsB += 1 },
            onRenameOrDelete: {}
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { lock.withLock { openBEntered && pollBEntered } })

        releaseBOpen.signal()
        _ = waitUntil(timeout: 0.15) { false }

        let handle = try FileHandle(forWritingTo: fileB)
        handle.seekToEndOfFile()
        handle.write(Data("live write\n".utf8))
        handle.closeFile()
        XCTAssertTrue(waitUntil(timeout: 3.0) { writeEventsB > 0 },
                      "Late descriptor for B must be adopted so live kernel write events fire before fallback poll finishes")
        releaseBPoll.signal()

        // Negative control: genuine inode mismatch observed in B's OWN generation still closes the late FD.
        let fileB2 = isolation.rootDirectory.appendingPathComponent("f08-b2.md")
        try "B2 replacement\n".write(to: fileB2, atomically: true, encoding: .utf8)
        let revB2 = try XCTUnwrap(BoundedFileReader.revision(at: fileB2))
        let mismatchLock = NSLock()
        var mismatchEntered = false
        let releaseMismatch = DispatchSemaphore(value: 0)
        defer { releaseMismatch.signal() }
        var closedLateFD = false
        var mismatchWriteEvents = 0
        let monitor2 = HostFileMonitor(
            startupTimeout: 0.08,
            pollTimeout: 3.0,
            revisionProvider: { _ in revB2 },
            openDescriptor: { url in
                mismatchLock.withLock { mismatchEntered = true }
                _ = releaseMismatch.wait(timeout: .now() + 5.0)
                return Darwin.open(url.path, O_EVTONLY)
            },
            closeDescriptor: { fd in
                closedLateFD = true
                _ = Darwin.close(fd)
            }
        )
        defer { monitor2.stop() }
        var observedB2Poll = false
        monitor2.start(
            url: fileB,
            pollingInterval: 60.0,
            isStillActive: { true },
            onInitialRevision: { _ in },
            onPollRevision: { _ in observedB2Poll = true },
            onWriteEvent: { mismatchWriteEvents += 1 },
            onRenameOrDelete: {}
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { mismatchLock.withLock { mismatchEntered } && observedB2Poll })
        releaseMismatch.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { closedLateFD },
                      "A late descriptor whose inode genuinely mismatches the current generation's observed revision must still be closed")
        XCTAssertEqual(mismatchWriteEvents, 0)
    }

    // MARK: - F-09: Review Feedback retry confirmation retires/updates failed review fallback and keeps tracking warning

    @MainActor
    func testF09_ReviewFeedbackRetryConfirmationClearsStaleReviewFallbackAndPreservesTrackingWarning() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 480))
        IncidentNotice.setDocumentToken(UUID(), for: hostView)

        let incident = ErrorFeedback.capture(.renderer, stage: "f09-test", useCachedPreferences: true)
        let draft = IncidentDraft(incident)

        IncidentNotice.trackingPendingWarning(in: hostView, draft: draft)
        XCTAssertEqual(hostView.subviews.compactMap { $0 as? IncidentNotice }.filter(\.isTrackingPendingOverlay).count, 1)

        var failNextReview = true
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, completion in
            if transport == .hostReview || transport == .hostDocumentReview {
                completion(failNextReview ? .failed : .confirmed)
            } else {
                completion(.confirmed)
            }
        }
        let trackingWarning = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.first(where: \.isTrackingPendingOverlay))
        trackingWarning.triggerReviewForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.isFallbackOverlay && !$0.isTrackingPendingOverlay }
        })
        let reviewFallback = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.first {
            $0.isFallbackOverlay && !$0.isTrackingPendingOverlay
        })
        XCTAssertTrue(reviewFallback.allTextFieldStringsForTesting.contains { $0.contains("Could not open FluxMarkdown to review this report.") })

        failNextReview = false
        reviewFallback.triggerReviewForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            !hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.isFallbackOverlay && !$0.isTrackingPendingOverlay }
        })

        let remainingAfterConfirm = hostView.subviews.compactMap { $0 as? IncidentNotice }
        let survivingWarning = try XCTUnwrap(remainingAfterConfirm.first(where: \.isTrackingPendingOverlay))
        XCTAssertFalse(survivingWarning.isHidden, "Underlying pending tracking warning must be revealed untouched")

        // Case B: When selectable copy-failure box is open on the review fallback, confirmed retry updates status key and survives relocalization.
        IncidentNotice.copyReportWriter = { _ in false }
        failNextReview = true
        survivingWarning.triggerReviewForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.isFallbackOverlay && !$0.isTrackingPendingOverlay }
        })
        let fallbackWithBox = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.first {
            $0.isFallbackOverlay && !$0.isTrackingPendingOverlay
        })
        fallbackWithBox.triggerRecoveryForTesting()
        failNextReview = false
        fallbackWithBox.triggerReviewForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            fallbackWithBox.allTextFieldStringsForTesting.contains { $0.contains("Opened FluxMarkdown to review this report.") }
        })
        fallbackWithBox.refreshLocalization()
        XCTAssertTrue(fallbackWithBox.allTextFieldStringsForTesting.contains {
            $0.contains("Opened FluxMarkdown to review this report.")
        })
        XCTAssertFalse(fallbackWithBox.allTextFieldStringsForTesting.contains {
            $0.contains("Could not open FluxMarkdown to review this report.")
        })

        // Case C: Negative control — a direct GitHub failure fallback must NOT dismiss on Review Feedback confirmation.
        IncidentNotice.fallback(in: hostView, draft: draft, unconfirmed: false, transport: .directGitHub)
        let githubFallback = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.first {
            $0.isFallbackOverlay && !$0.isTrackingPendingOverlay
        })
        githubFallback.triggerReviewForTesting()
        _ = waitUntil(timeout: 0.15) { false }
        XCTAssertNotNil(githubFallback.superview, "Review Feedback confirmation must not dismiss an unrelated GitHub-launch fallback")
    }

    // MARK: - F-10: DirectFeedbackIssueLauncher evicts retry counters alongside evicted failed registrations

    func testF10_DirectFeedbackLauncherBoundsRetryCountersAndRestoresBudgetAfterEviction() throws {
        let launcher = DirectFeedbackIssueLauncher(
            coordinator: FeedbackHandoffBrokerCoordinator(),
            registrationIOQueue: DispatchQueue(label: "r43.f10.io"),
            openerQueue: .main,
            maxPendingRegistrations: 128
        )
        launcher.maxAutoRetryAttempts = 2
        launcher.autoRetryDelayForTesting = 0.01
        launcher.markerWaitTimeoutForTesting = 0.05

        let lock = NSLock()
        var attemptsByID: [UUID: Int] = [:]
        let persistAlwaysFail: (PendingDirectFeedbackRegistration) -> Bool = { reg in
            lock.withLock { attemptsByID[reg.incidentID, default: 0] += 1 }
            return false
        }

        func makeRequestData(for incident: ErrorIncident) throws -> Data {
            try JSONEncoder().encode(IncidentFeedbackRequest(
                incident: incident,
                includeDiagnostics: false,
                notes: "",
                review: false,
                trackReplies: true
            ))
        }

        let firstIncident = ErrorFeedback.capture(.renderer, stage: "f10-first", useCachedPreferences: true)
        let firstID = firstIncident.id
        let firstData = try makeRequestData(for: firstIncident)

        let firstDone = expectation(description: "first launch")
        launcher.launchWithStatus(
            requestData: firstData,
            opener: { _ in true },
            persistMarker: persistAlwaysFail
        ) { _ in
            firstDone.fulfill()
        }
        wait(for: [firstDone], timeout: 3.0)
        XCTAssertTrue(waitUntil(timeout: 3.0) { lock.withLock { attemptsByID[firstID, default: 0] >= 3 } })
        let attemptsBeforeEviction = lock.withLock { attemptsByID[firstID, default: 0] }
        XCTAssertEqual(attemptsBeforeEviction, 3)

        // Force eviction of firstID by recording 65 distinct failing incidents (> 64 cap).
        for i in 0..<65 {
            let inc = ErrorFeedback.capture(.renderer, stage: "f10-evict-\(i)", useCachedPreferences: true)
            let data = try makeRequestData(for: inc)
            let done = expectation(description: "evict-\(i)")
            launcher.launchWithStatus(
                requestData: data,
                opener: { _ in true },
                persistMarker: persistAlwaysFail
            ) { _ in
                done.fulfill()
            }
            wait(for: [done], timeout: 3.0)
        }

        XCTAssertLessThanOrEqual(launcher.pendingFailedRegistrationCount, 64)
        XCTAssertLessThanOrEqual(launcher.autoRetryAttemptCountForTesting, 64)

        // Reintroducing evicted firstID must receive its full fresh auto-retry budget (1 initial + 2 auto retries).
        let reintroducedDone = expectation(description: "reintroduce firstID")
        launcher.launchWithStatus(
            requestData: firstData,
            opener: { _ in true },
            persistMarker: persistAlwaysFail
        ) { _ in
            reintroducedDone.fulfill()
        }
        wait(for: [reintroducedDone], timeout: 3.0)
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            lock.withLock { attemptsByID[firstID, default: 0] >= attemptsBeforeEviction + 3 }
        }, "Reintroduced previously evicted incident must receive a fresh automatic retry budget")
    }
}
