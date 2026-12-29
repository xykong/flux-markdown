import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R20MockSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private let lock = NSLock()
    private var _responseCount = 0
    private var _data = Data()
    private var _finishCount = 0
    private var _errors: [Error] = []

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    var responseCount: Int { lock.lock(); defer { lock.unlock() }; return _responseCount }
    var receivedData: Data { lock.lock(); defer { lock.unlock() }; return _data }
    var finishCount: Int { lock.lock(); defer { lock.unlock() }; return _finishCount }
    var errorCount: Int { lock.lock(); defer { lock.unlock() }; return _errors.count }
    var lastError: Error? { lock.lock(); defer { lock.unlock() }; return _errors.last }

    func didReceive(_ response: URLResponse) {
        lock.lock(); _responseCount += 1; lock.unlock()
    }

    func didReceive(_ data: Data) {
        lock.lock(); _data.append(data); lock.unlock()
    }

    func didFinish() {
        lock.lock(); _finishCount += 1; lock.unlock()
    }

    func didFailWithError(_ error: Error) {
        lock.lock(); _errors.append(error); lock.unlock()
    }
}

final class Round20SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r20-shared")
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
        let suite = "com.markdownquicklook.r20.\(UUID().uuidString)"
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

    // MARK: - Q20-01: Copy and Save must never reference a superseded upload after diagnostics/notes edits

    func testQ20_01_SupersededUploadReceiptIsInvalidatedOnDiagnosticsOrNotesChangeWhileRemainingDeletable() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q20-01", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docURL = dir.appendingPathComponent("sample.md")
        try "# Sample Document\n".write(to: docURL, atomically: true, encoding: .utf8)

        for sharePublic in [false, true] {
            let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
            let draft = IncidentDraft(incident)
            draft.includeDiagnostics = true
            draft.includeDocument = true
            draft.shareAttachment = sharePublic
            draft.notes = "Initial notes"
            draft.materialContext = FeedbackMaterialContext(
                document: "# Sample Document\n",
                sample: nil,
                originalURL: docURL,
                provenance: "test",
                displayName: "sample.md"
            )

            let win = IncidentReportWindow(draft: draft)
            openedWindows.append(win)
            XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isPreparingForTesting && win.isRevealEnabledForTesting })

            // Simulate confirmed upload of archive A followed by failed browser launch.
            let uploadedFP = try XCTUnwrap(draft.attachmentFingerprint)
            let uploadedURL = "https://t.xykong.cc/a/public-archive-A"
            let uploadedRef = "FM-" + String(repeating: "a", count: 64)
            draft.preparedAttachmentJobKey = "job-key-archive-A"
            draft.uploadedAttachmentFingerprint = uploadedFP
            draft.uploadedAttachmentVisibility = sharePublic ? "public" : "private"
            if sharePublic {
                draft.uploadedAttachment = URL(string: uploadedURL)
                draft.uploadedAttachmentReference = nil
            } else {
                draft.uploadedAttachment = nil
                draft.uploadedAttachmentReference = uploadedRef
            }
            win.updateStatus(failed: true)

            let expectedToken = sharePublic ? uploadedURL : uploadedRef
            XCTAssertTrue(draft.finalReportText.contains(expectedToken), "Matching confirmed package must emit its reference (sharePublic=\(sharePublic))")

            // 1. Toggle diagnostics OFF -> generates local ZIP B without diagnostics.
            win.setIncludeDiagnosticsForTesting(false)
            XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isPreparingForTesting && win.isRevealEnabledForTesting })

            var copiedText: String?
            win.copyToPasteboard = { text in
                copiedText = text
                return true
            }
            win.clickCopyReportForTesting()
            let copiedAfterToggle = try XCTUnwrap(copiedText)
            XCTAssertFalse(copiedAfterToggle.contains(expectedToken), "Copied report after unchecking diagnostics must not point to superseded upload A (sharePublic=\(sharePublic))")
            XCTAssertFalse(copiedAfterToggle.contains("## Diagnostics"), "Copied report must exclude diagnostics")

            let saveDest1 = dir.appendingPathComponent("saved-toggle-\(sharePublic).md")
            win.saveReportDestinationProviderForTesting = { saveDest1 }
            win.saveReportForTesting()
            XCTAssertTrue(waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: saveDest1.path) })
            let savedAfterToggle = try String(contentsOf: saveDest1, encoding: .utf8)
            XCTAssertFalse(savedAfterToggle.contains(expectedToken), "Saved report after unchecking diagnostics must not point to superseded upload A (sharePublic=\(sharePublic))")
            XCTAssertEqual(draft.preparedAttachmentJobKey, "job-key-archive-A", "Previous uploaded job key must stay preserved for deletion")

            // 2. Re-enable diagnostics, simulate confirmed upload of B, then edit included notes -> must invalidate B!
            win.setIncludeDiagnosticsForTesting(true)
            XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isPreparingForTesting && win.isRevealEnabledForTesting })
            let fpB = try XCTUnwrap(draft.attachmentFingerprint)
            let tokenB = sharePublic ? "https://t.xykong.cc/a/public-archive-B" : ("FM-" + String(repeating: "b", count: 64))
            draft.preparedAttachmentJobKey = "job-key-archive-B"
            draft.uploadedAttachmentFingerprint = fpB
            draft.uploadedAttachmentVisibility = sharePublic ? "public" : "private"
            if sharePublic {
                draft.uploadedAttachment = URL(string: tokenB)
                draft.uploadedAttachmentReference = nil
            } else {
                draft.uploadedAttachment = nil
                draft.uploadedAttachmentReference = tokenB
            }
            XCTAssertTrue(draft.finalReportText.contains(tokenB))

            win.simulateNotesEditForTesting("Edited notes after upload B")
            XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isPreparingForTesting && win.isRevealEnabledForTesting })

            copiedText = nil
            win.clickCopyReportForTesting()
            let copiedAfterNotes = try XCTUnwrap(copiedText)
            XCTAssertFalse(copiedAfterNotes.contains(tokenB), "Copied report after editing included notes must not reference superseded upload B")
            XCTAssertTrue(copiedAfterNotes.contains("Edited notes after upload B"))

            let saveDest2 = dir.appendingPathComponent("saved-notes-\(sharePublic).md")
            win.saveReportDestinationProviderForTesting = { saveDest2 }
            win.saveReportForTesting()
            XCTAssertTrue(waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: saveDest2.path) })
            let savedAfterNotes = try String(contentsOf: saveDest2, encoding: .utf8)
            XCTAssertFalse(savedAfterNotes.contains(tokenB), "Saved report after editing included notes must not reference superseded upload B")
            XCTAssertEqual(draft.preparedAttachmentJobKey, "job-key-archive-B", "Previous uploaded job key must stay preserved for deletion after notes edit")
        }
    }

    // MARK: - Q20-02: Compaction preserves exact acknowledgements across gaps without hiding unread replies

    func testQ20_02_PhaseTwoCompactionNeverSynthesizesWatermarkOverUnreadGaps() throws {
        let now = Date()
        let issueNumber = 55
        let incidentID = UUID()
        let issue = FeedbackIssue(
            number: issueNumber,
            title: "Test issue",
            body: "Incident: \(incidentID.uuidString)",
            author: "reporter",
            createdAt: now.addingTimeInterval(-120)
        )

        var stateA = FeedbackFollowUpState()
        stateA.register(incident: incidentID, date: now.addingTimeInterval(-120))
        try stateA.associate(incident: incidentID, candidates: [issue], compact: false)
        stateA.merge(number: issueNumber, replies: [
            FeedbackReply(
                id: 101,
                author: "maintainer",
                body: String(repeating: "Acknowledged reply 101 payload. ", count: 16),
                createdAt: now.addingTimeInterval(-60)
            )
        ], compact: false)
        let item101 = try XCTUnwrap(stateA.unread.first(where: { $0.reply.id == 101 }))
        XCTAssertTrue(stateA.activate(item101, open: { _ in true }, compact: false))

        // Force Phase 2 compaction with a tight byte budget so reply 101's struct is dropped.
        let encodedA = try stateA.compactForStorageAndEncode(maxBytes: 260)
        let compactedA = try JSONDecoder().decode(FeedbackFollowUpState.self, from: encodedA)
        let compactedRecA = try XCTUnwrap(compactedA.reports.first)
        XCTAssertTrue(compactedRecA.replies.isEmpty, "Phase 2 compaction should drop acknowledged reply structs under tight budget")
        XCTAssertTrue(compactedRecA.acknowledged.contains(101), "Exact acknowledged ID 101 must be retained")
        XCTAssertNil(compactedRecA.acknowledgedThroughID, "Phase 2 must not synthesize an upper-bound watermark over unobserved lower IDs")

        var stateB = FeedbackFollowUpState()
        stateB.register(incident: incidentID, date: now.addingTimeInterval(-120))
        try stateB.associate(incident: incidentID, candidates: [issue], compact: false)
        stateB.merge(number: issueNumber, replies: [
            FeedbackReply(
                id: 100,
                author: "maintainer",
                body: "Unread reply 100",
                createdAt: now.addingTimeInterval(-90)
            ),
            FeedbackReply(
                id: 101,
                author: "maintainer",
                body: "Reply 101",
                createdAt: now.addingTimeInterval(-60)
            )
        ], compact: false)

        // Merge both directions, round-trip through JSON, and verify ONLY 100 is unread while 101 stays read!
        var mergedAB = stateB
        mergedAB.mergeRecoveredDiskHistory(compactedA, compact: false)
        var mergedBA = compactedA
        mergedBA.mergeRecoveredDiskHistory(stateB, compact: false)

        for merged in [mergedAB, mergedBA] {
            let encoded = try JSONEncoder().encode(merged)
            let restored = try JSONDecoder().decode(FeedbackFollowUpState.self, from: encoded)
            let rec = try XCTUnwrap(restored.reports.first)
            XCTAssertEqual(restored.unread.map(\.reply.id), [100], "Unread reply 100 must survive compaction & merge in either direction")
            XCTAssertTrue(rec.isAcknowledged(101), "Reply 101 must remain acknowledged")
            XCTAssertFalse(rec.isAcknowledged(100), "Reply 100 must remain unacknowledged")

            // Repeatedly merging 101 back must keep 101 read and 100 unread.
            var remerged = restored
            remerged.merge(number: issueNumber, replies: [
                FeedbackReply(id: 101, author: "maintainer", body: "Reply 101", createdAt: now.addingTimeInterval(-60))
            ], compact: false)
            XCTAssertEqual(remerged.unread.map(\.reply.id), [100])
        }
    }

    // MARK: - Q20-03: Stopping Follow (and restarting before slot release) waits cleanly without false ETIMEDOUT

    func testQ20_03_StoppingAndRestartingFollowWhileTailReadRetiringWaitsCleanly() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q20-03.md")
        let headContent = "# Head Content\n"
        let tailContent = "# Tail Content\n"
        let totalSize = UInt64(MarkdownPreviewPolicy.readLimit(for: fileURL) + 8192)
        try headContent.write(to: fileURL, atomically: true, encoding: .utf8)

        // Sub-case A: Stop alone while tail read is inside reader -> no error banner, 1 successor head read.
        do {
            let vc = makeIsolatedController()
            defer { vc.viewWillDisappear() }
            vc.view.setFrameSize(NSSize(width: 900, height: 700))
            vc.viewDidLayout()
            vc.setWebViewLoadedForTesting(true)
            vc.asyncScriptRunnerForTesting = { _, done in
                done(.success(["status": ["status": "completed"]]))
            }
            vc.prepareFileReaderForTesting = { _, _, _ in
                PreviewFileReader.Snapshot(
                    content: headContent,
                    isTruncated: true,
                    revision: self.makeRevision(size: totalSize, sec: 100),
                    startByte: 0,
                    startLine: 0,
                    changedDuringRead: false
                )
            }
            let prep = expectation(description: "prepare A")
            vc.preparePreviewOfFile(at: fileURL) { _ in prep.fulfill() }
            wait(for: [prep], timeout: 5.0)
            XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

            let tailEntered = expectation(description: "tail entered A")
            let releaseTail = DispatchSemaphore(value: 0)
            let readLock = NSLock()
            var recordedModes: [Bool] = []
            vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
                readLock.lock()
                recordedModes.append(following)
                let callIndex = recordedModes.count
                readLock.unlock()
                if callIndex == 1 {
                    tailEntered.fulfill()
                    _ = releaseTail.wait(timeout: .now() + 5.0)
                    return PreviewFileReader.Snapshot(
                        content: tailContent,
                        isTruncated: false,
                        revision: self.makeRevision(size: totalSize, sec: 100),
                        startByte: 4096,
                        startLine: 100,
                        changedDuringRead: false
                    )
                }
                return PreviewFileReader.Snapshot(
                    content: headContent,
                    isTruncated: true,
                    revision: self.makeRevision(size: totalSize, sec: 100),
                    startByte: 0,
                    startLine: 0,
                    changedDuringRead: false
                )
            }

            vc.startFollowingForTesting()
            wait(for: [tailEntered], timeout: 5.0)

            // User stops Follow while tail read still holds physical slot.
            vc.userStopsFollowingForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertFalse(vc.isFollowEnabledForTesting)
            XCTAssertFalse(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }),
                           "Stopping Follow while retiring tail read must not report immediate ETIMEDOUT")

            releaseTail.signal()
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                readLock.lock(); defer { readLock.unlock() }
                return recordedModes.count == 2
            }, "Releasing retiring tail read must run one successor head read")
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            XCTAssertEqual(recordedModes, [true, false], "Successor read must run in head mode")
            XCTAssertFalse(vc.isFollowEnabledForTesting)
            XCTAssertFalse(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }))
        }

        // Sub-case B: Stop followed by Restart BEFORE retiring tail read returns -> Follow stays ON, 1 successor tail read, no failure banner!
        do {
            let vc = makeIsolatedController()
            defer { vc.viewWillDisappear() }
            vc.view.setFrameSize(NSSize(width: 900, height: 700))
            vc.viewDidLayout()
            vc.setWebViewLoadedForTesting(true)
            vc.asyncScriptRunnerForTesting = { _, done in
                done(.success(["status": ["status": "completed"]]))
            }
            vc.prepareFileReaderForTesting = { _, _, _ in
                PreviewFileReader.Snapshot(
                    content: headContent,
                    isTruncated: true,
                    revision: self.makeRevision(size: totalSize, sec: 100),
                    startByte: 0,
                    startLine: 0,
                    changedDuringRead: false
                )
            }
            let prep = expectation(description: "prepare B")
            vc.preparePreviewOfFile(at: fileURL) { _ in prep.fulfill() }
            wait(for: [prep], timeout: 5.0)
            XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

            let tailEntered = expectation(description: "tail entered B")
            let releaseTail = DispatchSemaphore(value: 0)
            let readLock = NSLock()
            var recordedModes: [Bool] = []
            vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
                readLock.lock()
                recordedModes.append(following)
                let callIndex = recordedModes.count
                readLock.unlock()
                if callIndex == 1 {
                    tailEntered.fulfill()
                    _ = releaseTail.wait(timeout: .now() + 5.0)
                }
                return PreviewFileReader.Snapshot(
                    content: following ? tailContent : headContent,
                    isTruncated: !following,
                    revision: self.makeRevision(size: totalSize, sec: 100),
                    startByte: following ? 4096 : 0,
                    startLine: following ? 100 : 0,
                    changedDuringRead: false
                )
            }

            vc.startFollowingForTesting()
            wait(for: [tailEntered], timeout: 5.0)

            vc.userStopsFollowingForTesting()
            vc.startFollowingForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(vc.isFollowEnabledForTesting, "Restarting Follow before retiring read releases slot must NOT cancel Follow")
            XCTAssertFalse(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }))

            releaseTail.signal()
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                readLock.lock(); defer { readLock.unlock() }
                return recordedModes.count == 2 && vc.pendingMarkdownForTesting == tailContent
            }, "Releasing retiring tail read must execute one successor tail read")
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            XCTAssertEqual(recordedModes, [true, true], "Successor read must honor restarted Follow mode")
            XCTAssertTrue(vc.isFollowEnabledForTesting)
            XCTAssertEqual(vc.followButtonAccessibilityLabelForTesting, ErrorFeedback.text("Stop Following"))
            XCTAssertEqual(vc.followButtonStateForTesting, .on)
            XCTAssertFalse(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }))
        }

        // Sub-case C: When the retiring read actually hangs past the bounded deadline, timeout IS reported!
        do {
            let vc = makeIsolatedController()
            defer { vc.viewWillDisappear() }
            vc.view.setFrameSize(NSSize(width: 900, height: 700))
            vc.viewDidLayout()
            vc.setWebViewLoadedForTesting(true)
            vc.fileReadTimeoutIntervalForTesting = 0.12
            vc.asyncScriptRunnerForTesting = { _, done in
                done(.success(["status": ["status": "completed"]]))
            }
            vc.prepareFileReaderForTesting = { _, _, _ in
                PreviewFileReader.Snapshot(
                    content: headContent,
                    isTruncated: true,
                    revision: self.makeRevision(size: totalSize, sec: 100),
                    startByte: 0,
                    startLine: 0,
                    changedDuringRead: false
                )
            }
            let prep = expectation(description: "prepare C")
            vc.preparePreviewOfFile(at: fileURL) { _ in prep.fulfill() }
            wait(for: [prep], timeout: 5.0)
            XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

            let tailEntered = expectation(description: "tail entered C")
            let releaseTail = DispatchSemaphore(value: 0)
            defer { releaseTail.signal() }
            vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
                if following {
                    tailEntered.fulfill()
                    _ = releaseTail.wait(timeout: .now() + 5.0)
                }
                return PreviewFileReader.Snapshot(
                    content: headContent,
                    isTruncated: true,
                    revision: self.makeRevision(size: totalSize, sec: 100),
                    startByte: 0,
                    startLine: 0,
                    changedDuringRead: false
                )
            }
            vc.startFollowingForTesting()
            wait(for: [tailEntered], timeout: 5.0)
            vc.userStopsFollowingForTesting()
            XCTAssertTrue(waitUntil(timeout: 2.0) {
                vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload })
            }, "Pending transition must report reload timeout once the bounded wait deadline expires")
        }
    }

    // MARK: - Q20-04: Normal head poll preserves displayed tail and follow-status notice until explicit recovery

    func testQ20_04_StatusProbeSuspensionPreservesTailAndNoticeUntilExplicitRecovery() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q20-04.md")
        let headContent = "# Head Only Content\n"
        let tailContent = "# Tail Only Content\n"
        let totalSize = UInt64(MarkdownPreviewPolicy.readLimit(for: fileURL) + 8192)
        try headContent.write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.view.setFrameSize(NSSize(width: 900, height: 700))
        vc.viewDidLayout()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: headContent,
                isTruncated: true,
                revision: self.makeRevision(size: totalSize, sec: 100),
                startByte: 0,
                startLine: 0,
                changedDuringRead: false
            )
        }
        let prep = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        var headReadCalls = 0
        var tailReadCalls = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
            if following {
                tailReadCalls += 1
                return PreviewFileReader.Snapshot(
                    content: tailContent,
                    isTruncated: false,
                    revision: self.makeRevision(size: totalSize, sec: 100),
                    startByte: 4096,
                    startLine: 150,
                    changedDuringRead: false
                )
            }
            headReadCalls += 1
            return PreviewFileReader.Snapshot(
                content: headContent,
                isTruncated: true,
                revision: self.makeRevision(size: totalSize, sec: 100),
                startByte: 0,
                startLine: 0,
                changedDuringRead: false
            )
        }

        // Enter Follow and commit the tail window (windowStartByte = 4096).
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { vc.windowStartByteForTesting == 4096 && vc.pendingMarkdownForTesting == tailContent })
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        // Return 3 consecutive status probe failures (synchronizing each tick instead of blind 30ms sleeps).
        var probeFailures1 = 0
        vc.evalScriptRunnerForTesting = { _, completion in
            probeFailures1 += 1
            completion(nil, NSError(domain: "WKErrorDomain", code: 4))
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            if !vc.isFollowPollBusyForTesting && probeFailures1 < 3 {
                vc.triggerFollowPollTickForTesting()
            }
            return probeFailures1 >= 3 && !vc.isFollowEnabledForTesting
        }, "3 failed status probes must suspend Follow")
        XCTAssertFalse(vc.isFollowEnabledForTesting, "3 failed status probes must suspend Follow")
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains(where: { $0.incidentForTesting.stage == "follow-status" }),
                      "follow-status recovery notice must be presented")

        // Advance normal disabled-mode poll with unchanged revision -> MUST keep tail and notice!
        let headBeforePoll = headReadCalls
        vc.triggerFollowPollTickForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(headReadCalls, headBeforePoll, "Disabled-mode poll must not replace suspended tail with head")
        XCTAssertEqual(vc.windowStartByteForTesting, 4096, "Displayed tail window must remain intact")
        XCTAssertEqual(vc.pendingMarkdownForTesting, tailContent)
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains(where: { $0.incidentForTesting.stage == "follow-status" }),
                      "follow-status notice must survive normal polling")

        // Even an ordinary background render commit must NOT dismiss an unresolved follow-status notice.
        let bgRender = expectation(description: "unrelated render")
        vc.triggerPreviewRenderForTesting { _ in bgRender.fulfill() }
        wait(for: [bgRender], timeout: 5.0)
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains(where: { $0.incidentForTesting.stage == "follow-status" }),
                      "Unrelated render commit must not dismiss unresolved follow-status notice")

        // Explicit successful Follow restart resolves the follow-status notice!
        vc.evalScriptRunnerForTesting = { _, completion in
            completion(["paused": false, "selected": false, "copying": false], nil)
        }
        let tailBeforeRestart = tailReadCalls
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            tailReadCalls > tailBeforeRestart
                && vc.isFollowEnabledForTesting
                && !vc.currentAllNoticesForTesting().contains(where: { $0.incidentForTesting.stage == "follow-status" })
        }, "Explicit successful Follow restart must resolve the follow-status notice")

        // Suspend again, then verify explicit manual Reload resolves the follow-status notice as well.
        var probeFailures2 = 0
        vc.evalScriptRunnerForTesting = { _, completion in
            probeFailures2 += 1
            completion(nil, NSError(domain: "WKErrorDomain", code: 4))
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            if !vc.isFollowPollBusyForTesting && probeFailures2 < 3 {
                vc.triggerFollowPollTickForTesting()
            }
            return probeFailures2 >= 3
                && vc.currentAllNoticesForTesting().contains(where: { $0.incidentForTesting.stage == "follow-status" })
        }, "3 failed status probes after Follow restart must present follow-status notice")
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains(where: { $0.incidentForTesting.stage == "follow-status" }))

        let manualReloadExp = expectation(description: "explicit manual reload")
        vc.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .succeeded)
            manualReloadExp.fulfill()
        }
        wait(for: [manualReloadExp], timeout: 5.0)
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains(where: { $0.incidentForTesting.stage == "follow-status" }),
                       "Explicit successful manual reload must resolve the follow-status notice")
    }

    // MARK: - Q20-05: Delayed Follow status callback must not cancel an owned manual reload retry

    func testQ20_05_DelayedStatusCallbackDoesNotCancelPendingManualReloadRetry() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q20-05.md")
        let otherURL = isolation.rootDirectory.appendingPathComponent("q20-05-other.md")
        let body = "# Same Size Doc\n"
        try body.write(to: fileURL, atomically: true, encoding: .utf8)
        try "# Other Doc\n".write(to: otherURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.view.setFrameSize(NSSize(width: 900, height: 700))
        vc.viewDidLayout()
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let prep = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        let rev = try PreviewFileReader.revision(at: fileURL)
        // Enter Follow cleanly first.
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(content: body, isTruncated: false, revision: rev, changedDuringRead: false)
        }
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { vc.isFollowEnabledForTesting })

        // Hold a Follow status poll callback in flight.
        var heldStatusCallback: ((Any?, Error?) -> Void)?
        vc.evalScriptRunnerForTesting = { _, cb in
            heldStatusCallback = cb
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { heldStatusCallback != nil })

        // Request manual reload whose first read sees a same-size overwrite (`changedDuringRead = true`).
        var readCalls = 0
        var forceFlags: [Bool] = []
        vc.reloadFileReaderForTesting = { _, _, onlyIfChanged, _, _, _, _, _ in
            readCalls += 1
            forceFlags.append(!onlyIfChanged)
            return PreviewFileReader.Snapshot(
                content: body,
                isTruncated: false,
                revision: rev,
                changedDuringRead: readCalls == 1
            )
        }
        var manualOutcomes: [QuickLookReloadOutcome] = []
        vc.triggerManualReloadForTesting { outcome in
            manualOutcomes.append(outcome)
        }

        // Wait until the 50 ms unstable resample retry is scheduled, THEN deliver the delayed status reply!
        XCTAssertTrue(waitUntil(timeout: 2.0) { readCalls == 1 && vc.lastScheduledUnstableResampleWorkItemForTesting != nil })
        heldStatusCallback?(["paused": false, "selected": false, "copying": false], nil)

        // Expect ONE forced retry (readCalls == 2, both non-onlyIfChanged) and exactly ONE `.succeeded` manual completion!
        XCTAssertTrue(waitUntil(timeout: 5.0) { manualOutcomes.count == 1 })
        XCTAssertEqual(manualOutcomes, [.succeeded], "Delayed status callback must not cancel manual reload retry")
        XCTAssertEqual(readCalls, 2)
        XCTAssertEqual(forceFlags, [true, true])

        // Control: switching to a different document while a manual retry is pending MUST still cancel it.
        var secondReadCalls = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            secondReadCalls += 1
            return PreviewFileReader.Snapshot(content: body, isTruncated: false, revision: rev, changedDuringRead: true)
        }
        var cancelledOutcomes: [QuickLookReloadOutcome] = []
        vc.triggerManualReloadForTesting { cancelledOutcomes.append($0) }
        XCTAssertTrue(waitUntil(timeout: 2.0) { secondReadCalls == 1 && vc.lastScheduledUnstableResampleWorkItemForTesting != nil })
        vc.reloadFileReaderForTesting = nil
        let prepOther = expectation(description: "prepare other doc")
        vc.preparePreviewOfFile(at: otherURL) { _ in prepOther.fulfill() }
        wait(for: [prepOther], timeout: 5.0)
        XCTAssertEqual(cancelledOutcomes, [.cancelled], "Switching documents must still cancel pending manual retry")
    }

    // MARK: - Q20-06: Stale standardized->canonical alias mapping is cleared when path becomes canonical

    func testQ20_06_StaleAliasMappingClearedInPositionAndPlacementStores() {
        let dir = isolation.rootDirectory.appendingPathComponent("q20-06", isDirectory: true)
        let urlA = dir.appendingPathComponent("alias-or-regular.md")
        let urlB = dir.appendingPathComponent("target-b.md")
        let canonicalA = urlA.standardizedFileURL.path
        let canonicalB = urlB.standardizedFileURL.path

        // 1. DocumentPositionStore
        let posStore = DocumentPositionStore()
        let idB = posStore.set(.line(4), for: urlA, canonicalPath: canonicalB)
        let idA = posStore.set(.line(42), for: urlA, canonicalPath: canonicalA)

        XCTAssertEqual(posStore.peek(for: urlA, allowBlockingResolve: false)?.id, idA)
        XCTAssertEqual(posStore.peek(for: urlB, allowBlockingResolve: false)?.id, idB)
        // Discarding by older UUID B must NOT remove newer request A!
        posStore.discard(for: urlA, id: idB, allowBlockingResolve: false)
        XCTAssertEqual(posStore.peek(for: urlA, allowBlockingResolve: false)?.id, idA)
        XCTAssertEqual(posStore.consume(for: urlA, allowBlockingResolve: false), .line(42))
        XCTAssertEqual(posStore.consume(for: urlB, allowBlockingResolve: false), .line(4))

        // 2. DocumentWindowPlacementStore
        let placeStore = DocumentWindowPlacementStore()
        let frameB = SearchWindowPlacement(frame: NSRect(x: 10, y: 20, width: 600, height: 400), displayID: 1)!
        let frameA = SearchWindowPlacement(frame: NSRect(x: 100, y: 200, width: 800, height: 600), displayID: 1)!
        let pidB = placeStore.set(frameB, for: urlA, canonicalPath: canonicalB)
        let pidA = placeStore.set(frameA, for: urlA, canonicalPath: canonicalA)

        XCTAssertEqual(placeStore.peekID(for: urlA, allowBlockingResolve: false), pidA)
        XCTAssertEqual(placeStore.peekID(for: urlB, allowBlockingResolve: false), pidB)
        placeStore.discard(for: urlA, id: pidB, allowBlockingResolve: false)
        XCTAssertEqual(placeStore.peekID(for: urlA, allowBlockingResolve: false), pidA)
        XCTAssertEqual(placeStore.consume(for: urlA, allowBlockingResolve: false), frameA)
        XCTAssertEqual(placeStore.consume(for: urlB, allowBlockingResolve: false), frameB)
    }

    // MARK: - Q20-07: Literal <img> inside Markdown link title must not displace real images

    func testQ20_07_HTMLImgInLinkTitleIsIgnoredAndDoesNotDisplaceRealImage() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q20-07", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("doc.md")
        // Make example.png larger than a tight budget, and chart.png + real.png tiny valid PNGs.
        try Data(repeating: 0x41, count: 4096).write(to: dir.appendingPathComponent("example.png"))
        try Data(repeating: 0x42, count: 4096).write(to: dir.appendingPathComponent("example2.png"))
        try tinyPNGData().write(to: dir.appendingPathComponent("chart.png"))
        try tinyPNGData().write(to: dir.appendingPathComponent("real.png"))

        let md = """
        [docs](guide.md '<img src="example.png">')
        [more](other.md "<img src='example2.png'>")
        ![](chart.png)
        <img src="real.png" alt="Real">
        """
        try md.write(to: mdURL, atomically: true, encoding: .utf8)

        let extracted = MarkdownImageDataCollector.extractDocumentImageDestinations(in: md)
        XCTAssertEqual(extracted, ["chart.png", "real.png"], "HTML examples inside link titles must never be extracted")

        // Under a 1-image limit, chart.png MUST be included (never displaced by example.png).
        let tightLimits = MarkdownImageDataCollector.Limits(maxImageCount: 1, maxImageBytes: 2048, maxTotalBytes: 2048)
        let analysis = MarkdownImageDataCollector.analyze(from: mdURL, content: md, limits: tightLimits, includeInlinePayload: true)
        XCTAssertEqual(analysis.authorizedResources.map { $0.canonicalURL.lastPathComponent }, ["chart.png"])
        XCTAssertEqual(analysis.inlinePayload.assets.count, 1)
    }

    // MARK: - Q20-08: Unconfirmed and failed Quick Look host handoffs present honest host actions & retain operationID

    func testQ20_08_QuickLookHostHandoffsDistinguishConfirmedUnconfirmedAndFailedOutcomes() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.confirmPrepareMaterialsForTesting = { true }

        // 1. Host materials: .unconfirmedTimeout -> honest unconfirmed message, host retry button, same operationID, late .confirmed clears failure.
        let matIncident = ErrorIncident(kind: .renderer, source: .quicklook, stage: "display")
        let matDraft = IncidentDraft(matIncident)
        matDraft.notes = "Material notes"
        matDraft.materialContext = FeedbackMaterialContext(document: nil, sample: "# snippet", originalURL: nil, provenance: "test", mode: "sample")

        var matOpIDs: [UUID?] = []
        var matNextOutcome: SearchLaunchOutcome = .unconfirmedTimeout
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            XCTAssertEqual(transport, .hostMaterials)
            let req = IncidentFeedbackRequest.decode(data)
            matOpIDs.append(req?.operationID)
            finish(matNextOutcome)
        }

        ErrorFeedback.prepareMaterials(matDraft)
        let matWindow = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: matIncident.id))
        openedWindows.append(matWindow)
        XCTAssertFalse(matWindow.hostHandoffRetryButtonForTesting.isHidden)
        XCTAssertEqual(matWindow.hostHandoffRetryButtonForTesting.title, ErrorFeedback.text("Continue in FluxMarkdown"))
        XCTAssertEqual(
            matWindow.statusTextForTesting,
            ErrorFeedback.text("FluxMarkdown did not confirm opening to attach materials. It may still open—wait a moment, retry the same request, or copy this report.")
        )
        XCTAssertNotEqual(
            matWindow.statusTextForTesting,
            ErrorFeedback.text("The feedback page could not be opened. Copy or save this report and try again later.")
        )
        XCTAssertEqual(matDraft.materialContext?.sample, "# snippet")

        // Retry while unconfirmed -> MUST reuse exact same operationID and clear host failure when late host confirms!
        matNextOutcome = .confirmed
        matWindow.clickHostHandoffRetryForTesting()
        XCTAssertEqual(matOpIDs.count, 2)
        XCTAssertNotNil(matOpIDs[0])
        XCTAssertEqual(matOpIDs[0], matOpIDs[1], "Retry after unconfirmed host materials handoff must reuse operationID")
        XCTAssertTrue(matWindow.hostHandoffRetryButtonForTesting.isHidden, "Confirmed host handoff must clear host failure banner")

        // Definitive .failed -> honest failed message and clears operationID so next attempt gets fresh ID.
        matNextOutcome = .failed
        ErrorFeedback.prepareMaterials(matDraft, skipConfirmation: true)
        XCTAssertFalse(matWindow.hostHandoffRetryButtonForTesting.isHidden)
        XCTAssertEqual(
            matWindow.statusTextForTesting,
            ErrorFeedback.text("FluxMarkdown could not be opened to attach materials. Copy this report, or try opening FluxMarkdown again.")
        )
        matNextOutcome = .confirmed
        matWindow.clickHostHandoffRetryForTesting()
        XCTAssertEqual(matOpIDs.count, 4)
        XCTAssertNotEqual(matOpIDs[2], matOpIDs[3], "Retry after definitive failure must mint a fresh operationID")

        // 2. Host follow-up: .unconfirmedTimeout -> honest unconfirmed message, "Open My Feedback" retry button, same operationID!
        let fuIncident = ErrorIncident(kind: .renderer, source: .quicklook, stage: "display")
        var fuOpIDs: [UUID?] = []
        var fuNextOutcome: SearchLaunchOutcome = .unconfirmedTimeout
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, finish in
            XCTAssertEqual(transport, .hostFollowUp)
            let req = IncidentFeedbackRequest.decode(data)
            fuOpIDs.append(req?.operationID)
            finish(fuNextOutcome)
        }
        ErrorFeedback.openFollowUp(fuIncident)
        let fuWindow = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: fuIncident.id))
        openedWindows.append(fuWindow)
        XCTAssertFalse(fuWindow.hostHandoffRetryButtonForTesting.isHidden)
        XCTAssertEqual(fuWindow.hostHandoffRetryButtonForTesting.title, ErrorFeedback.text("Open My Feedback"))
        XCTAssertEqual(
            fuWindow.statusTextForTesting,
            ErrorFeedback.text("FluxMarkdown did not confirm opening My Feedback. It may still open—wait a moment or retry the same request.")
        )

        fuNextOutcome = .confirmed
        fuWindow.clickHostHandoffRetryForTesting()
        XCTAssertEqual(fuOpIDs.count, 2)
        XCTAssertNotNil(fuOpIDs[0])
        XCTAssertEqual(fuOpIDs[0], fuOpIDs[1], "Retry after unconfirmed follow-up handoff must reuse operationID")
        XCTAssertTrue(fuWindow.hostHandoffRetryButtonForTesting.isHidden)

        // 3. Verify localized strings exist in all 6 locales.
        let keys = [
            "FluxMarkdown did not confirm opening to attach materials. It may still open—wait a moment, retry the same request, or copy or save this report.",
            "FluxMarkdown could not be opened to attach materials. Copy or save this report, or try opening FluxMarkdown again.",
            "FluxMarkdown did not confirm opening My Feedback. It may still open—wait a moment or retry the same request.",
            "FluxMarkdown could not be opened to show My Feedback. Try opening My Feedback again, or open FluxMarkdown directly.",
        ]
        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            for key in keys {
                let localized = ErrorFeedback.text(key)
                XCTAssertFalse(localized.isEmpty, "Missing localization in \(lang) for \(key)")
                if lang != "en" {
                    XCTAssertNotEqual(localized, key, "Expected translated string in \(lang) for \(key)")
                }
            }
        }
    }

    // MARK: - Q20-09: Stopped and timed-out queued reads are evicted from pendingPhysicalReads immediately

    func testQ20_09_StoppedAndExpiredQueuedSchemeReadsAreEvictedFromPendingQueue() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q20-09", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let png = tinyPNGData()
        let mdURL = dir.appendingPathComponent("q20-09.md")
        var mdLines: [String] = []
        var urls: [URL] = []
        for idx in 1...7 {
            let fileURL = dir.appendingPathComponent("img-\(idx).png")
            try png.write(to: fileURL)
            mdLines.append("![](img-\(idx).png)")
            urls.append(URL(string: "local-md://\(fileURL.resolvingSymlinksInPath().path)")!)
        }
        let mdText = mdLines.joined(separator: "\n") + "\n"
        try mdText.write(to: mdURL, atomically: true, encoding: .utf8)
        let analyzed = MarkdownImageDataCollector.analyze(from: mdURL, content: mdText, includeInlinePayload: false)
        XCTAssertEqual(analyzed.authorizedResources.count, 7)

        let handler = LocalSchemeHandler()
        _ = handler.setAuthorizedResources(analyzed.authorizedResources, baseDirectory: dir)
        let dummyWebView = WKWebView(frame: .zero)

        let slotGate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var startedNames: [String] = []
        handler.readResourceOverride = { resource, _, _ in
            let name = resource.canonicalURL.lastPathComponent
            lock.lock()
            startedNames.append(name)
            lock.unlock()
            if ["img-1.png", "img-2.png", "img-3.png", "img-4.png"].contains(name) {
                _ = slotGate.wait(timeout: .now() + 8.0)
            }
            return png
        }

        // Fill all 4 physical worker slots.
        let holders = (0..<4).map { R20MockSchemeTask(url: urls[$0]) }
        for t in holders {
            handler.webView(dummyWebView, start: t)
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            lock.lock(); defer { lock.unlock() }
            return startedNames.count == 4
        })
        XCTAssertEqual(handler.pendingPhysicalReadCountForTesting, 0)

        // Start & stop the 5th image twice while all 4 workers are busy -> queue MUST stay empty!
        let canceled1 = R20MockSchemeTask(url: urls[4])
        handler.webView(dummyWebView, start: canceled1)
        XCTAssertEqual(handler.pendingPhysicalReadCountForTesting, 1)
        handler.webView(dummyWebView, stop: canceled1)
        XCTAssertEqual(handler.pendingPhysicalReadCountForTesting, 0, "Stopped queued read must be evicted immediately")

        let canceled2 = R20MockSchemeTask(url: urls[4])
        handler.webView(dummyWebView, start: canceled2)
        XCTAssertEqual(handler.pendingPhysicalReadCountForTesting, 1)
        handler.webView(dummyWebView, stop: canceled2)
        XCTAssertEqual(handler.pendingPhysicalReadCountForTesting, 0)

        // Queue 6th image with a short timeout so it expires while queued, and 7th image with a long timeout.
        handler.readTimeoutForTesting = 0.08
        let expiredTask = R20MockSchemeTask(url: urls[5])
        handler.webView(dummyWebView, start: expiredTask)
        handler.readTimeoutForTesting = 5.0
        let liveTask = R20MockSchemeTask(url: urls[6])
        handler.webView(dummyWebView, start: liveTask)
        XCTAssertEqual(handler.pendingPhysicalReadCountForTesting, 2)

        XCTAssertTrue(waitUntil(timeout: 2.0) { expiredTask.errorCount == 1 })
        XCTAssertEqual(handler.pendingPhysicalReadCountForTesting, 1, "Expired queued read must be evicted, leaving only live 7th image")

        // Release ONE worker slot -> live 7th image runs ONCE and finishes; canceled tasks get ZERO callbacks!
        slotGate.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { liveTask.finishCount == 1 })
        XCTAssertEqual(liveTask.receivedData, png)
        XCTAssertEqual(canceled1.responseCount, 0)
        XCTAssertEqual(canceled1.finishCount, 0)
        XCTAssertEqual(canceled1.errorCount, 0)
        XCTAssertEqual(canceled2.responseCount, 0)
        XCTAssertEqual(canceled2.finishCount, 0)
        XCTAssertEqual(canceled2.errorCount, 0)
        XCTAssertEqual(expiredTask.errorCount, 1)
        XCTAssertEqual(handler.pendingPhysicalReadCountForTesting, 0)

        lock.lock()
        let img7Starts = startedNames.filter { $0 == "img-7.png" }.count
        let img5Starts = startedNames.filter { $0 == "img-5.png" }.count
        let img6Starts = startedNames.filter { $0 == "img-6.png" }.count
        lock.unlock()
        XCTAssertEqual(img7Starts, 1)
        XCTAssertEqual(img5Starts, 0)
        XCTAssertEqual(img6Starts, 0)

        for _ in 0..<3 { slotGate.signal() }
        handler.waitForResourceQueueForTesting()
    }

    // MARK: - Q20-10: Percent-encoded image extensions strip query/fragment without breaking literal %23/%3F or double-decoding

    func testQ20_10_PercentEncodedImageExtensionsHandleQueryFragmentAndLiteralDelimiters() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q20-10", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let png = tinyPNGData()
        let plotURL = dir.appendingPathComponent("plot.png")
        let hashURL = dir.appendingPathComponent("a#b.png")
        let queryURL = dir.appendingPathComponent("a?b.png")
        let mdURL = dir.appendingPathComponent("doc.md")
        try png.write(to: plotURL)
        try png.write(to: hashURL)
        try png.write(to: queryURL)

        let md = """
        ![](plot%2Epng?rev=1)
        ![](plot.%70ng#view)
        ![](a%23b.png)
        ![](a%3Fb.png)
        ![](plot%252Epng?rev=1)
        """
        try md.write(to: mdURL, atomically: true, encoding: .utf8)

        let analysis = MarkdownImageDataCollector.analyze(from: mdURL, content: md, includeInlinePayload: true)
        let resolvedNames = Set(analysis.authorizedResources.map { $0.canonicalURL.lastPathComponent })
        XCTAssertTrue(resolvedNames.contains("plot.png"), "plot%2Epng?rev=1 and plot.%70ng#view must resolve plot.png")
        XCTAssertTrue(resolvedNames.contains("a#b.png"), "Literal encoded %23 in filename must remain intact")
        XCTAssertTrue(resolvedNames.contains("a?b.png"), "Literal encoded %3F in filename must remain intact")

        // Double-encoded %252E must NOT double-decode into plot.png.
        let doubleOnly = "![](plot%252Epng?rev=1)\n"
        let doubleAnalysis = MarkdownImageDataCollector.analyze(from: mdURL, content: doubleOnly, includeInlinePayload: false)
        XCTAssertTrue(doubleAnalysis.authorizedResources.isEmpty, "Double-encoded extension must not double-decode to plot.png")

        // Verify FeedbackReproduction attachment matching also binds plot.png for plot%2Epng?rev=1 and plot.%70ng#view.
        let pkg = try FeedbackReproduction.prepare(
            source: "![](plot%2Epng?rev=1)\n![](plot.%70ng#view)\n",
            mode: "document",
            diagnostics: "",
            incident: UUID(),
            originalURL: mdURL,
            resources: [plotURL],
            provenance: "test"
        )
        XCTAssertTrue(pkg.entries.contains(where: { $0.name == "plot.png" }), "Selected plot.png must match encoded query/fragment references in FeedbackReproduction")
        XCTAssertTrue(pkg.missing.isEmpty)
    }

    // MARK: - Q20-11: Tail reproduction packages do not strip leading `---` as YAML front matter

    func testQ20_11_TailReproductionPackagePreservesLeadingDelimiterImageReferences() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q20-11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("tail.md")
        let source = "---\n![](chart.png)\n---\n"
        try source.write(to: mdURL, atomically: true, encoding: .utf8)

        let tailPkg = try FeedbackReproduction.prepare(
            source: source,
            mode: "document",
            diagnostics: "",
            incident: UUID(),
            originalURL: mdURL,
            resources: [],
            provenance: "test",
            windowScope: .tail
        )
        XCTAssertTrue(tailPkg.missing.contains("chart.png"),
                      "Tail reproduction manifest must list chart.png instead of stripping it as front matter")

        let fullPkg = try FeedbackReproduction.prepare(
            source: source,
            mode: "document",
            diagnostics: "",
            incident: UUID(),
            originalURL: mdURL,
            resources: [],
            provenance: "test",
            windowScope: .full
        )
        XCTAssertTrue(fullPkg.missing.isEmpty,
                      "Full-document front matter must remain excluded")

        // Tight budget right between full manifest size and tail manifest size proves budget estimator accounts for tail missing entry!
        let fullTotal = fullPkg.entries.reduce(0) { $0 + $1.data.count }
        let tailTotal = tailPkg.entries.reduce(0) { $0 + $1.data.count }
        XCTAssertGreaterThan(tailTotal, fullTotal)
        XCTAssertEqual(
            FeedbackReproduction.fitsWithinPackageBudgetDetailed(
                source: source, mode: "document", diagnostics: "", incident: UUID(),
                originalURL: mdURL, resources: [], provenance: "test", windowScope: .full, limit: fullTotal + 4
            ),
            .fits
        )
        XCTAssertEqual(
            FeedbackReproduction.fitsWithinPackageBudgetDetailed(
                source: source, mode: "document", diagnostics: "", incident: UUID(),
                originalURL: mdURL, resources: [], provenance: "test", windowScope: .tail, limit: fullTotal + 4
            ),
            .exceedsLimit,
            "Tail budget projection must reflect the larger manifest including chart.png"
        )
    }

    // MARK: - Q20-12: Mid-line tail cut preserves hasIncompleteTrailingSequence for truncated final UTF-8 scalar

    func testQ20_12_MidLineTailCutFlagsIncompleteFinalUTF8Scalar() throws {
        let url = isolation.rootDirectory.appendingPathComponent("q20-12.md")
        // UTF-8 BOM + ASCII "0123456789" + incomplete lead byte 0xE2 (14 bytes total), window = 8 -> starts mid-line at '3'.
        var bytes = Data([0xEF, 0xBB, 0xBF])
        bytes.append(Data("0123456789".utf8))
        bytes.append(0xE2)
        try bytes.write(to: url)

        let incompleteSnap = try PreviewFileReader.readTail(url, window: 8)
        XCTAssertEqual(incompleteSnap.content, "3456789")
        XCTAssertTrue(incompleteSnap.hasIncompleteTrailingSequence,
                      "Mid-line tail cut must still report incomplete trailing UTF-8 scalar")

        // Append remaining 2 bytes of '€' (E2 82 AC) -> scalar is now complete!
        bytes.append(contentsOf: [0x82, 0xAC])
        try bytes.write(to: url)
        let completeSnap = try PreviewFileReader.readTail(url, window: 8)
        XCTAssertTrue(completeSnap.content.hasSuffix("€"))
        XCTAssertFalse(completeSnap.hasIncompleteTrailingSequence,
                       "Completed trailing UTF-8 scalar must report hasIncompleteTrailingSequence == false")

        // Control: mid-scalar leading cut with a complete final scalar -> hasIncompleteTrailingSequence == false.
        let leadCutURL = isolation.rootDirectory.appendingPathComponent("q20-12-lead.md")
        var leadCutBytes = Data([0xEF, 0xBB, 0xBF])
        leadCutBytes.append(Data("12345".utf8))
        leadCutBytes.append(contentsOf: [0xE2, 0x82, 0xAC]) // '€' split at window cut
        leadCutBytes.append(Data("ABCDE".utf8))
        try leadCutBytes.write(to: leadCutURL)
        let leadCutSnap = try PreviewFileReader.readTail(leadCutURL, window: 7)
        XCTAssertTrue(leadCutSnap.content.hasSuffix("ABCDE"))
        XCTAssertFalse(leadCutSnap.hasIncompleteTrailingSequence)
    }

    // MARK: - Q20-13: Delayed Save Report success must not overwrite a more recent Copy failure

    func testQ20_13_LateSaveReportSuccessPreservesMoreRecentCopyFailure() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q20-13", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(incident)
        draft.notes = "Report body for copy/save race"
        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        win.updateStatus(failed: true)

        let dest1 = dir.appendingPathComponent("saved-1.md")
        let writeStarted = expectation(description: "save writer entered")
        let releaseWrite = DispatchSemaphore(value: 0)
        win.saveReportDestinationProviderForTesting = { dest1 }
        win.saveReportFileWriterForTesting = { text, url in
            writeStarted.fulfill()
            _ = releaseWrite.wait(timeout: .now() + 5.0)
            try PrivateFileWriter.writeAtomic(Data(text.utf8), to: url)
        }
        win.saveReportForTesting()
        wait(for: [writeStarted], timeout: 5.0)

        // While Save is in flight, Copy Report fails!
        win.copyToPasteboard = { _ in false }
        win.clickCopyReportForTesting()
        let copyFailureMsg = ErrorFeedback.text("Could not copy the report. Select the text or save it instead.")
        XCTAssertEqual(win.statusTextForTesting, copyFailureMsg)

        // Let Save finish successfully -> file is written, but Copy failure status MUST remain visible!
        releaseWrite.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: dest1.path) })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(win.statusTextForTesting, copyFailureMsg,
                       "Late Save Report success must not overwrite a more recent Copy Report failure")

        // Control: Save Report without any intervening error displays "Report saved."
        let dest2 = dir.appendingPathComponent("saved-2.md")
        win.saveReportDestinationProviderForTesting = { dest2 }
        win.saveReportFileWriterForTesting = { text, url in
            try PrivateFileWriter.writeAtomic(Data(text.utf8), to: url)
        }
        win.saveReportForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            win.statusTextForTesting == ErrorFeedback.text("Report saved.")
        }, "Uncontested Save Report must show saved confirmation")
    }

    // MARK: - Q20-14: Corrupt registration cleanup must not delete an atomic valid replacement

    func testQ20_14_CorruptRegistrationCleanupPreservesAtomicValidReplacement() throws {
        let now = Date()
        let incidentA = ErrorIncident(kind: .renderer, source: .quicklook, stage: "display")
        let incidentC = ErrorIncident(kind: .renderer, source: .quicklook, stage: "display")
        let dir = isolation.rootDirectory.appendingPathComponent("q20-14-pending", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let pathA = dir.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + incidentA.id.uuidString + ".json")
        let pathC = dir.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + incidentC.id.uuidString + ".json")
        try PrivateFileWriter.writeAtomic(Data("{corrupt-json-A".utf8), to: pathA)
        try PrivateFileWriter.writeAtomic(Data("{corrupt-json-C".utf8), to: pathC)

        // Intercept readFileDataForTesting on pathA AFTER peekAll has already opened pathA under lock,
        // atomically replacing pathA with valid registration B while decoding A!
        var replacedA = false
        PendingDirectFeedbackRegistration.readFileDataForTesting = { fd, st in
            var pathASt = stat()
            if !replacedA, lstat(pathA.path, &pathASt) == 0,
               st.st_dev == pathASt.st_dev, st.st_ino == pathASt.st_ino {
                replacedA = true
                let replacement = PendingDirectFeedbackRegistration(
                    incidentID: incidentA.id,
                    date: now,
                    createdAt: now
                )
                try replacement.persist(in: dir, now: now)
            }
            return try BoundedFileReader.read(fromFileDescriptor: fd, stat: st, maxBytes: PendingDirectFeedbackRegistration.maxBytes)
        }

        let firstBatch = PendingDirectFeedbackRegistration.peekAll(in: dir, now: now)
        XCTAssertTrue(replacedA)
        XCTAssertTrue(firstBatch.records.isEmpty, "Initial scan opened corrupt A and corrupt C")

        // Unchanged corrupt C MUST have been cleaned up, while atomic replacement B at pathA MUST survive!
        XCTAssertFalse(FileManager.default.fileExists(atPath: pathC.path), "Unchanged corrupt marker C must be removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pathA.path), "Valid atomic replacement B must NOT be deleted")

        PendingDirectFeedbackRegistration.readFileDataForTesting = nil
        let secondBatch = PendingDirectFeedbackRegistration.peekAll(in: dir, now: now)
        XCTAssertEqual(secondBatch.records.count, 1)
        XCTAssertEqual(secondBatch.records.first?.incidentID, incidentA.id)

        // Remains durable until explicit acknowledgement.
        XCTAssertEqual(PendingDirectFeedbackRegistration.peekAll(in: dir, now: now).records.count, 1)
        PendingDirectFeedbackRegistration.acknowledge([incidentA.id], in: dir)
        XCTAssertTrue(PendingDirectFeedbackRegistration.peekAll(in: dir, now: now).records.isEmpty)
    }

    // MARK: - Q20-15: Infinite and NaN saved Quick Look dimensions are rejected and cleared

    func testQ20_15_InfiniteAndNaNQuickLookDimensionsAreRejectedAndCleared() throws {
        let localDefaults = makeIsolatedDefaults()
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: isolation.rootDirectory.appendingPathComponent("q20-15.plist"), alwaysReload: false),
            localStore: localDefaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )

        let invalidSizes: [(Double, Double)] = [
            (.infinity, 600),
            (600, .infinity),
            (-.infinity, 600),
            (.nan, 600),
            (600, .nan),
        ]
        for (w, h) in invalidSizes {
            // Direct corrupt store injection must be rejected AND removed on read.
            localDefaults.set(["w": w, "h": h], forKey: "quickLookWindowSize")
            XCTAssertNil(prefs.quickLookSize, "Corrupt stored size (\(w), \(h)) must return nil")
            XCTAssertNil(localDefaults.object(forKey: "quickLookWindowSize"), "Corrupt stored size (\(w), \(h)) must be cleared")

            // Setter must refuse non-finite values.
            prefs.quickLookSize = CGSize(width: w, height: h)
            XCTAssertNil(prefs.quickLookSize)

            // QuickLookWindowSizing helpers must reject non-finite values and constrain to finite positive fallback.
            XCTAssertFalse(QuickLookWindowSizing.isSizeValidForPersistence(CGSize(width: w, height: h)))
            let constrained = QuickLookWindowSizing.constrainSizeToScreen(
                CGSize(width: w, height: h),
                screen: NSScreen.main ?? NSScreen.screens.first,
                logger: .disabled
            )
            XCTAssertTrue(constrained.width.isFinite && constrained.height.isFinite && constrained.width > 0 && constrained.height > 0,
                          "Constrained size for (\(w), \(h)) must be finite and positive, got \(constrained)")
        }

        // Valid minimum and oversized finite sizes still work cleanly.
        XCTAssertTrue(QuickLookWindowSizing.isSizeValidForPersistence(CGSize(width: 320, height: 240)))
        prefs.quickLookSize = CGSize(width: 4000, height: 3000)
        XCTAssertEqual(prefs.quickLookSize, CGSize(width: 4000, height: 3000))
        let shrunk = QuickLookWindowSizing.constrainSizeToScreen(
            CGSize(width: 4000, height: 3000),
            screen: NSScreen.main ?? NSScreen.screens.first,
            logger: .disabled
        )
        XCTAssertTrue(shrunk.width.isFinite && shrunk.height.isFinite && shrunk.width > 0 && shrunk.height > 0)

        // End-to-end PreviewViewController load + reuse with infinite stored preference produces finite positive preferredContentSize!
        let doc1 = isolation.rootDirectory.appendingPathComponent("q20-15-a.md")
        let doc2 = isolation.rootDirectory.appendingPathComponent("q20-15-b.md")
        try "# Doc 1\n".write(to: doc1, atomically: true, encoding: .utf8)
        try "# Doc 2\n".write(to: doc2, atomically: true, encoding: .utf8)

        localDefaults.set(["w": Double.infinity, "h": 600.0], forKey: "quickLookWindowSize")
        let vc = makeIsolatedController(preferences: prefs)
        defer { vc.viewWillDisappear() }
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in done(.success(["status": ["status": "completed"]])) }

        let p1 = expectation(description: "load 1")
        vc.preparePreviewOfFile(at: doc1) { _ in p1.fulfill() }
        wait(for: [p1], timeout: 5.0)
        XCTAssertTrue(vc.preferredContentSize.width.isFinite && vc.preferredContentSize.height.isFinite)
        XCTAssertGreaterThan(vc.preferredContentSize.width, 0)
        XCTAssertGreaterThan(vc.preferredContentSize.height, 0)
        XCTAssertNil(localDefaults.object(forKey: "quickLookWindowSize"))

        // Re-inject corrupt infinite size before controller reuse!
        localDefaults.set(["w": 600.0, "h": Double.infinity], forKey: "quickLookWindowSize")
        let p2 = expectation(description: "reuse 2")
        vc.preparePreviewOfFile(at: doc2) { _ in p2.fulfill() }
        wait(for: [p2], timeout: 5.0)
        XCTAssertTrue(vc.preferredContentSize.width.isFinite && vc.preferredContentSize.height.isFinite)
        XCTAssertGreaterThan(vc.preferredContentSize.width, 0)
        XCTAssertGreaterThan(vc.preferredContentSize.height, 0)
        XCTAssertNil(localDefaults.object(forKey: "quickLookWindowSize"))
    }
}
