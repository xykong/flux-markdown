import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class R19MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?
    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (status, headers, body) = try handler(req)
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let response = HTTPURLResponse(
                    url: req.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

/// Regression tests for ALL 19 Round 19 Host App & CLI findings (`H19-01..H19-19`).
final class Round19HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round19-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R19MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        resetAllStaticHooks()
        R19MockURLProtocol.handler = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        if let priorLedgerEnv {
            setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
        } else {
            unsetenv("FLUX_QL_CHANGE_LEDGER")
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllStaticHooks() {
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.zipInputLimitForTesting = nil
        FeedbackMaterialWindow.resourceBudgetProbeTimeoutForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.resourceBudgetProbeForTesting = nil
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
        FeedbackMaterialWindow.oversizedCloseAlertPresenterForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = nil
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
        FeedbackMaterialWindow.choosePlainTextSlotForTesting = nil
        FeedbackMaterialWindow.presentPlainTextChooserAlertForTesting = nil
        FeedbackMaterialWindow.accessibilityNotificationObserverForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func waitUntilAsync(timeout: TimeInterval = 5.0, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func makeMockSessionConfig() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R19MockURLProtocol.self]
        return config
    }

    private func makeMockSession() -> URLSession {
        URLSession(configuration: makeMockSessionConfig())
    }

    private func writeSpillJSON(
        filename: String,
        sampleText: String,
        activeSnapshotID: UUID = UUID(),
        includeDiagnostics: Bool = true
    ) throws -> URL {
        let dir = try XCTUnwrap(FeedbackMaterialWindow.spillDirectoryForTesting)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "stateVersion": UUID().uuidString,
            "activeSnapshotID": activeSnapshotID.uuidString,
            "sampleSlot": [
                "text": sampleText,
                "provenance": "user-edited-sample",
                "displayName": "sample.md",
                "resources": [],
            ],
            "activeModeIndex": 0,
            "includeDiagnostics": includeDiagnostics,
            "diagnosticsEditRevision": 0,
            "diagnosticsContentRevision": 0,
            "explicitDiagnosticsChoice": false,
            "notes": "",
            "textEditRevision": 0,
            "additionalAlternates": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let file = dir.appendingPathComponent(filename)
        try data.write(to: file, options: .atomic)
        return file
    }

    // MARK: - H19-01: "Refresh Attachments" on .notFound rescans and NEVER calls revoke

    @MainActor
    func testH19_01_RefreshAttachmentsOnNotFoundRescansWithoutRevoking() async throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h19-01.json")
        let controller = FeedbackFollowUpController(file: followUpFile, openURL: { _ in false }, defaults: isolation.defaults)
        let incident = ErrorIncident(kind: .general, source: .app, phase: .failed, environment: [:])
        var job = FeedbackAttachmentJob(
            incident: incident,
            notes: "test",
            includeDiagnostics: false,
            document: "# sample",
            displayName: "sample.md",
            fingerprint: String(repeating: "f", count: 64),
            key: String(repeating: "a", count: 64),
            receipt: FeedbackAttachmentReceipt(
                id: "att-h19-01",
                url: nil,
                size: 64,
                sha256: String(repeating: "b", count: 64),
                delete_token: "tok-h19-01",
                expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
                visibility: "private"
            ),
            sharePublic: false
        )
        job.uploadState = .uploaded

        var revokeCalls = 0
        controller.attachmentClientProvider = {
            FeedbackAttachmentClient(configuration: self.makeMockSessionConfig())
        }
        // Trigger delete when local job folder does not exist -> returns .notFound with primaryAction = .refreshAttachments.
        controller.deleteAttachmentJob(job)
        let opKey = FollowUpOperationKey.attachmentDelete(incident.id, job.key)
        let recorded = await waitUntilAsync { controller.scopedFailures[opKey] != nil }
        XCTAssertTrue(recorded)
        let failure = try XCTUnwrap(controller.scopedFailures[opKey])
        XCTAssertEqual(failure.recoveryTitle, "Refresh Attachments")
        XCTAssertEqual(failure.primaryAction, FollowUpFailure.PrimaryAction.refreshAttachments)

        // Now save the same job back on disk so a rescan lists it again, then invoke the row action!
        try job.save()
        let savedPath = job.metadataFile
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedPath.path))

        R19MockURLProtocol.handler = { _ in
            revokeCalls += 1
            return (200, [:], Data())
        }
        controller.performAttachmentDeleteFailureAction(failure, job: job)
        let rescanned = await waitUntilAsync { controller.attachmentJobs.contains(where: { $0.incident.id == incident.id }) }
        XCTAssertTrue(rescanned, "Refresh action must rescan attachment jobs")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedPath.path), "Refresh action must NEVER delete the recovered local job")
        XCTAssertEqual(revokeCalls, 0, "Refresh action must NEVER invoke remote revoke")
    }

    // MARK: - H19-02: Saving oldest draft preserves newer material edits made during slow write

    @MainActor
    func testH19_02_SavingOldestDraftPreservesNewerMaterialEditsDuringSlowWrite() async throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Oldest draft notes"
        let oldestID = store.trackingIncident.id
        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        let ready = await waitUntilAsync { matWin.hasCompletedInitialSpillProbeForTesting }
        XCTAssertTrue(ready)
        matWin.setSourceTextForTesting("Sample A original")

        // Push oldest into archive and fill to 10-draft limit.
        store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        for i in 2...GeneralFeedbackDraftStore.maxPreviousDraftCount {
            store.notes = "Middle draft #\(i)"
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        }
        store.notes = "Active draft #11"

        let outURL = isolation.rootDirectory.appendingPathComponent("h19-02-oldest.md")
        let writeStarted = expectation(description: "write started")
        let releaseWrite = DispatchSemaphore(value: 0)
        defer { releaseWrite.signal() }
        var writtenText = ""
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in outURL }
        store.archivedDraftWriterForTesting = { text, dest in
            writtenText = text
            writeStarted.fulfill()
            _ = releaseWrite.wait(timeout: .now() + 5.0)
            try text.write(to: dest, atomically: true, encoding: .utf8)
        }

        var finishedResult: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
            finishedResult = ok
        }
        await fulfillment(of: [writeStarted], timeout: 5.0)

        // While the slow archive write is blocked, edit sample A -> B in the open material editor!
        matWin.setSourceTextForTesting("Sample B newer edit")
        releaseWrite.signal()

        let settled = await waitUntilAsync { finishedResult != nil }
        XCTAssertTrue(settled)
        XCTAssertEqual(finishedResult, false, "Must abort eviction when materials changed mid-write")
        XCTAssertTrue(writtenText.contains("Sample A original"))
        XCTAssertFalse(writtenText.contains("Sample B newer edit"))
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == oldestID }), "Oldest draft must remain archived")
        XCTAssertFalse(matWin.isClosedForTesting, "Open editor holding B must stay open")
        XCTAssertEqual(matWin.sampleTextForTesting, "Sample B newer edit")
        XCTAssertEqual(store.statusKey, "Saved an earlier snapshot of the oldest draft. Newer material edits were kept.")
        matWin.window?.close()
    }

    // MARK: - H19-03: Publication ticket reserved at confirmation prevents delayed archive save from overwriting B

    @MainActor
    func testH19_03_DelayedArchiveSaveCannotOverwriteLaterConfirmedSaveAndQuitWaits() async throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 32
        store.notes = "Oldest A"
        let oldestID = store.trackingIncident.id
        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        let ready = await waitUntilAsync { matWin.hasCompletedInitialSpillProbeForTesting }
        XCTAssertTrue(ready)
        matWin.setSourceTextForTesting(String(repeating: "A", count: 80))
        XCTAssertFalse(matWin.windowShouldClose(try XCTUnwrap(matWin.window)))
        let spilled = await waitUntilAsync { matWin.isClosedForTesting && !FeedbackMaterialWindow.hasUnresolvedSpillFailures }
        XCTAssertTrue(spilled)

        store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        for i in 2...GeneralFeedbackDraftStore.maxPreviousDraftCount {
            store.notes = "Middle #\(i)"
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        }
        store.notes = "Newer Active Save B"

        let destX = isolation.rootDirectory.appendingPathComponent("h19-03-shared.md")
        let readEntered = expectation(description: "spill read entered")
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        var gatedOnce = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if !gatedOnce {
                gatedOnce = true
                readEntered.fulfill()
                _ = releaseRead.wait(timeout: .now() + 5.0)
            }
            return try Data(contentsOf: url)
        }

        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in destX }
        var archiveDone: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
            archiveDone = ok
        }
        await fulfillment(of: [readEntered], timeout: 5.0)

        // While A is still reading spills, Quit MUST see a pending confirmed write!
        XCTAssertTrue(DestinationPublicationQueue.shared.hasPendingConfirmedWrites,
                      "Quit must see pending confirmed write while archive save reads spills")

        // Now confirm Save Report B to the SAME destination X and let B finish first!
        var saveBDone = false
        store.saveReportAsyncDetailed(to: destX) { ok, _ in
            XCTAssertTrue(ok)
            saveBDone = true
        }
        let bFinished = await waitUntilAsync { saveBDone }
        XCTAssertTrue(bFinished)

        // Release A's spill read: A's earlier ticket MUST be superseded by B and NEVER overwrite X!
        releaseRead.signal()
        let aFinished = await waitUntilAsync { archiveDone != nil }
        XCTAssertTrue(aFinished)
        XCTAssertEqual(archiveDone, false)
        let finalBytes = try String(contentsOf: destX, encoding: .utf8)
        XCTAssertTrue(finalBytes.contains("Newer Active Save B"), "Later confirmed save B must win")
        XCTAssertFalse(finalBytes.contains("Oldest A"), "Delayed archive save A must NOT overwrite B")
        XCTAssertFalse(store.failedReportSaves.isEmpty, "Superseded archive save A must stay recoverable")
        XCTAssertFalse(DestinationPublicationQueue.shared.hasPendingConfirmedWrites, "All tickets must drain cleanly")

        // Also test read failure drains reserved ticket cleanly!
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadNoPermission) }
        var failedReadDone: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in failedReadDone = ok }
        let failedSettled = await waitUntilAsync { failedReadDone != nil }
        XCTAssertTrue(failedSettled)
        XCTAssertEqual(failedReadDone, false)
        XCTAssertFalse(DestinationPublicationQueue.shared.hasPendingConfirmedWrites, "Read failure must cancel reserved ticket")
        _ = oldestID
    }

    // MARK: - H19-04: Normal primary-only spill succeeds; oversized/unreadable abort cleanly & retry reassembles

    @MainActor
    func testH19_04_SinglePrimarySpillExportsCleanlyAndOversizedOrUnreadableStayRecoverable() async throws {
        let inc1 = UUID()
        _ = try writeSpillJSON(filename: "\(inc1.uuidString).json", sampleText: "PRIMARY-ONLY-SAMPLE")
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(inc1)

        var res1: Result<String?, Error>?
        FeedbackMaterialWindow.readMaterialMarkdownSupplementAsync(for: inc1) { res1 = $0 }
        let ok1 = await waitUntilAsync { res1 != nil }
        XCTAssertTrue(ok1)
        if case .success(let md) = res1 {
            XCTAssertTrue(md?.contains("PRIMARY-ONLY-SAMPLE") == true, "Primary-only spill must NOT fail on absent secondary file")
        } else {
            XCTFail("Expected primary-only spill to succeed, got \(String(describing: res1))")
        }

        // Secondary-only spill also succeeds.
        let inc2 = UUID()
        _ = try writeSpillJSON(filename: "\(inc2.uuidString).new-draft.json", sampleText: "SECONDARY-ONLY-SAMPLE")
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(inc2)
        var res2: Result<String?, Error>?
        FeedbackMaterialWindow.readMaterialMarkdownSupplementAsync(for: inc2) { res2 = $0 }
        let ok2 = await waitUntilAsync { res2 != nil }
        XCTAssertTrue(ok2)
        if case .success(let md) = res2 {
            XCTAssertTrue(md?.contains("SECONDARY-ONLY-SAMPLE") == true)
        } else {
            XCTFail("Expected secondary-only spill to succeed")
        }

        // Oversized spill fails bounded cap cleanly.
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128
        var resOversized: Result<String?, Error>?
        FeedbackMaterialWindow.readMaterialMarkdownSupplementAsync(for: inc1) { resOversized = $0 }
        let ok3 = await waitUntilAsync { resOversized != nil }
        XCTAssertTrue(ok3)
        if case .failure = resOversized { /* expected */ } else {
            XCTFail("Oversized spill must fail bounded loader")
        }
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil

        // Transient unreadable spill keeps failed save reassembling the full sample on retry!
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Oldest with spill"
        let oldestID = store.trackingIncident.id
        _ = try writeSpillJSON(filename: "\(oldestID.uuidString).json", sampleText: "RECOVERED-SPILL-SAMPLE")
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(oldestID)
        store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        for i in 2...GeneralFeedbackDraftStore.maxPreviousDraftCount {
            store.notes = "Filler \(i)"
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        }
        store.notes = "Current 11"

        let outURL = isolation.rootDirectory.appendingPathComponent("h19-04-retry.md")
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadNoPermission) }
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in outURL }
        var firstAttempt: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { firstAttempt = $0 }
        let s1 = await waitUntilAsync { firstAttempt != nil }
        XCTAssertTrue(s1)
        XCTAssertEqual(firstAttempt, false)
        let failedEntry = try XCTUnwrap(store.failedReportSaves.first)
        XCTAssertTrue(failedEntry.needsMaterialReassembly)

        // Restore readability and retry via retrySaveFailedReportSnapshot:
        // H26-14: Because initial material read failed (unverifiable baseline), an unapproved retry
        // pauses for review without writing bytes; approving changed materials then reassembles the full sample!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        var unapprovedOK: Bool?
        store.retrySaveFailedReportSnapshot(failedEntry.id, to: outURL) { unapprovedOK = $0 }
        let sUnapproved = await waitUntilAsync { unapprovedOK != nil }
        XCTAssertTrue(sUnapproved)
        XCTAssertEqual(unapprovedOK, false)
        XCTAssertEqual(store.failedReportSaves.first?.materialsDriftDetected, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outURL.path))

        var retryOK: Bool?
        store.retrySaveFailedReportSnapshot(failedEntry.id, to: outURL, allowChangedMaterials: true) { retryOK = $0 }
        let s2 = await waitUntilAsync { retryOK != nil }
        XCTAssertTrue(s2)
        XCTAssertEqual(retryOK, true)
        let saved = try String(contentsOf: outURL, encoding: .utf8)
        XCTAssertTrue(saved.contains("RECOVERED-SPILL-SAMPLE"), "Retry after material read failure must reassemble sample bytes")
    }

    // MARK: - H19-05: Redacting text in reopened editor does not reintroduce old RAM backing snapshot

    @MainActor
    func testH19_05_ReopenedEditorRedactionDoesNotReintroduceOldRAMBackingCopy() async throws {
        let inc = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let draft = IncidentDraft(inc)
        let win1 = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win1)
        let ready1 = await waitUntilAsync { win1.hasCompletedInitialSpillProbeForTesting }
        XCTAssertTrue(ready1)
        win1.setSourceTextForTesting("SECRET-PRIVATE-TOKEN")
        // Close small sample -> stored in RAM `preservedStates` and removed from `retained`.
        win1.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win1.window))

        // Reopen, replace private text with redacted text, leave open, and export supplement!
        let win2 = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        let ready2 = await waitUntilAsync { win2.hasCompletedInitialSpillProbeForTesting }
        XCTAssertTrue(ready2)
        win2.setSourceTextForTesting("REDACTED-SAFE-SAMPLE")

        var result: Result<String?, Error>?
        FeedbackMaterialWindow.readMaterialMarkdownSupplementAsync(for: inc.id) { result = $0 }
        let done = await waitUntilAsync { result != nil }
        XCTAssertTrue(done)
        guard case .success(let md) = result, let body = md else {
            return XCTFail("Expected supplement")
        }
        XCTAssertTrue(body.contains("REDACTED-SAFE-SAMPLE"))
        XCTAssertFalse(body.contains("SECRET-PRIVATE-TOKEN"), "Old RAM backing copy must never reintroduce removed secret text")
        win2.window?.close()
    }

    // MARK: - H19-06: Discard retry preserves notes/diagnostics edited after original failure

    @MainActor
    func testH19_06_DiscardRetryPreservesPostFailureNotesAndDiagnosticsEdits() async throws {
        let followUp = FeedbackFollowUpController(
            file: isolation.rootDirectory.appendingPathComponent("h19-06.json"),
            openURL: { _ in false },
            defaults: isolation.defaults
        )
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Original notes"
        let origID = store.trackingIncident.id
        _ = try writeSpillJSON(filename: "\(origID.uuidString).json", sampleText: "Old spill")
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(origID)

        // Fail first discard enumeration.
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in throw CocoaError(.fileReadNoPermission) }
        var firstDone: Bool?
        store.discardCurrentDraft(followUp: followUp) { firstDone = $0 }
        let s1 = await waitUntilAsync { firstDone != nil }
        XCTAssertTrue(s1)
        XCTAssertEqual(firstDone, false)
        XCTAssertEqual(store.activeDiscardMaterialsFailureOwnerID, origID)

        // Now edit notes AND toggle diagnostics after the first cleanup failed.
        store.notes = "Brand new post-failure notes"
        store.includeDiagnostics = false

        // Allow disk cleanup to succeed on retry -> must clean old spill, rotate incident ID, and KEEP new edits!
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        var retryDone: Bool?
        store.retryDiscardMaterialsFailure(expectedOwnerID: origID, followUp: followUp) { retryDone = $0 }
        let s2 = await waitUntilAsync { retryDone != nil }
        XCTAssertTrue(s2)
        XCTAssertEqual(retryDone, false, "Retry must not silently wipe post-failure edits")
        XCTAssertEqual(store.notes, "Brand new post-failure notes")
        XCTAssertEqual(store.includeDiagnostics, false)
        XCTAssertNotEqual(store.trackingIncident.id, origID, "Old incident ID must be retired cleanly")
    }

    // MARK: - H19-07: Eviction cleanup failure stays reachable with Retry without repeating export

    @MainActor
    func testH19_07_EvictionDiskCleanupFailureRemainsReachableUntilRetrySucceeds() async throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Oldest to save & evict"
        let oldestID = store.trackingIncident.id
        _ = try writeSpillJSON(filename: "\(oldestID.uuidString).json", sampleText: "Evicted spill")
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(oldestID)

        store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        for i in 2...GeneralFeedbackDraftStore.maxPreviousDraftCount {
            store.notes = "Middle #\(i)"
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        }
        store.notes = "Active #11"

        let outURL = isolation.rootDirectory.appendingPathComponent("h19-07.md")
        var exportWrites = 0
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in outURL }
        store.archivedDraftWriterForTesting = { text, dest in
            exportWrites += 1
            try text.write(to: dest, atomically: true, encoding: .utf8)
        }
        FeedbackMaterialWindow.spillFileRemoverForTesting = { _ in throw CocoaError(.fileWriteNoPermission) }

        var evictionDone: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { evictionDone = $0 }
        let s1 = await waitUntilAsync { evictionDone != nil && !store.archivedMaterialCleanupFailures.isEmpty }
        XCTAssertTrue(s1)
        XCTAssertEqual(exportWrites, 1)
        XCTAssertTrue(store.archivedMaterialCleanupFailures.contains(where: { $0.id == oldestID }))

        // Allow removal to succeed and retry cleanup -> clears failure WITHOUT repeating export!
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        var retryCleaned: Bool?
        store.retryArchivedMaterialCleanup(oldestID) { retryCleaned = $0 }
        let s2 = await waitUntilAsync { retryCleaned != nil }
        XCTAssertTrue(s2)
        XCTAssertEqual(retryCleaned, true)
        XCTAssertTrue(store.archivedMaterialCleanupFailures.isEmpty)
        XCTAssertEqual(exportWrites, 1, "Cleanup retry must NOT repeat already-completed export")
    }

    // MARK: - H19-08: Quit tracks pending draft deletion through follow-up untrack

    @MainActor
    func testH19_08_QuitWaitsForAsyncDraftDeletionAndFollowUpUntrack() async throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h19-08-followup.json")
        let followUp = FeedbackFollowUpController(file: followUpFile, openURL: { _ in false }, defaults: isolation.defaults)
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let incID = store.trackingIncident.id
        followUp.register(store.trackingIncident)
        XCTAssertTrue(followUp.state.reports.contains(where: { $0.incident == incID }))
        _ = try writeSpillJSON(filename: "\(incID.uuidString).json", sampleText: "Spill to delete")
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(incID)

        let removeStarted = expectation(description: "remove started")
        let releaseRemove = DispatchSemaphore(value: 0)
        defer { releaseRemove.signal() }
        var signaledOnce = false
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            if !signaledOnce && url.lastPathComponent == "\(incID.uuidString).json" {
                signaledOnce = true
                removeStarted.fulfill()
                _ = releaseRemove.wait(timeout: .now() + 5.0)
            }
            try FileManager.default.removeItem(at: url)
        }

        var discardFinished: Bool?
        store.discardCurrentDraft(followUp: followUp) { discardFinished = $0 }
        await fulfillment(of: [removeStarted], timeout: 5.0)

        // While deletion is in flight, Quit MUST see a pending spill/cleanup batch!
        let batchID = FeedbackMaterialWindow.capturePendingSpillSaveBatchID()
        XCTAssertNotNil(batchID, "Quit must see active draft deletion in pending spill/cleanup batch")

        var waitOK: Bool?
        var untrackObservedAtWaitCallback = false
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 3.0) { ok in
            waitOK = ok
            untrackObservedAtWaitCallback = !followUp.state.reports.contains(where: { $0.incident == incID })
        }

        releaseRemove.signal()
        let settled = await waitUntilAsync { waitOK != nil && discardFinished == true }
        XCTAssertTrue(settled)
        XCTAssertEqual(waitOK, true)
        XCTAssertTrue(untrackObservedAtWaitCallback, "Follow-up untrack must execute BEFORE quit batch wait resolves")
    }

    // MARK: - H19-09: Failed oversized spill stays quit-blocking until verified save or explicit discard

    @MainActor
    func testH19_09_FailedOversizedSpillRemainsQuitBlockingUntilVerifiedSave() throws {
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 32
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }

        let inc = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let draft = IncidentDraft(inc)
        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting(String(repeating: "X", count: 100))

        // Choose Keep Open on failed spill -> unresolved quit blocker MUST stay set!
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .keepOpen }
        XCTAssertFalse(win.windowShouldClose(try XCTUnwrap(win.window)))
        XCTAssertTrue(waitUntil { FeedbackMaterialWindow.hasUnresolvedSpillFailures })
        XCTAssertNotNil(FeedbackMaterialWindow.capturePendingSpillSaveBatchID(),
                        "Keep Open must keep failed spill blocking Quit")

        // Cancelled Save Plain Text panel -> unresolved quit blocker MUST stay set!
        win.savePlainTextDestinationProviderForTesting = { nil }
        win.savePlainTextDraftForTesting { _ in }
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                      "Cancelled Save Plain Text must keep failed spill blocking Quit")

        // Failed Save Plain Text write -> unresolved quit blocker MUST stay set!
        let failDest = isolation.rootDirectory.appendingPathComponent("h19-09-fail.md")
        win.savePlainTextDestinationProviderForTesting = { failDest }
        win.plainTextFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        var failSaved: Bool?
        win.savePlainTextDraftForTesting { failSaved = $0 }
        XCTAssertTrue(waitUntil { failSaved == false })
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                      "Failed Save Plain Text must keep failed spill blocking Quit")

        // Verified successful Save Plain Text -> clears unresolved quit blocker!
        let okDest = isolation.rootDirectory.appendingPathComponent("h19-09-ok.md")
        win.savePlainTextDestinationProviderForTesting = { okDest }
        win.plainTextFileWriterForTesting = { body, dest in try body.write(to: dest, atomically: true, encoding: .utf8) }
        var okSaved: Bool?
        win.savePlainTextDraftForTesting { okSaved = $0 }
        XCTAssertTrue(waitUntil { okSaved == true })
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                       "Verified manual save covering current revision must clear failed spill quit blocker")
        win.window?.close()
    }

    // MARK: - H19-10: Oldest draft with selected local resources discloses text-only scope & retains selection

    @MainActor
    func testH19_10_SavingOldestDraftWithSelectedResourcesListsSelectedOnlyAndRetainsSelection() async throws {
        let docDir = isolation.rootDirectory.appendingPathComponent("h19-10-doc", isDirectory: true)
        let exportDir = isolation.rootDirectory.appendingPathComponent("h19-10-export", isDirectory: true)
        try FileManager.default.createDirectory(at: docDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        let selectedImg = docDir.appendingPathComponent("selected.png")
        let unselectedImg = docDir.appendingPathComponent("unselected.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: selectedImg)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: unselectedImg)
        let mdDoc = docDir.appendingPathComponent("doc.md")
        let mdText = "![Selected](selected.png)\n![Unselected](unselected.png)\n"
        try mdText.write(to: mdDoc, atomically: true, encoding: .utf8)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Draft with images"
        let oldestID = store.trackingIncident.id
        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        let ready = await waitUntilAsync { matWin.hasCompletedInitialSpillProbeForTesting }
        XCTAssertTrue(ready)
        matWin.beginChooseDocumentForTesting(mdDoc)
        let docLoaded = await waitUntilAsync { !matWin.isChoosingDocumentForTesting && matWin.documentTextForTesting != nil }
        XCTAssertTrue(docLoaded)
        matWin.selectModeForTesting(1)
        var resourceApplied: Bool?
        matWin.applyResourceSelectionAsync([selectedImg]) { resourceApplied = $0 }
        let applied = await waitUntilAsync { resourceApplied == true }
        XCTAssertTrue(applied)
        XCTAssertTrue(FeedbackMaterialWindow.hasSelectedResources(for: oldestID))

        store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        for i in 2...GeneralFeedbackDraftStore.maxPreviousDraftCount {
            store.notes = "Filler \(i)"
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        }
        store.notes = "Active 11"

        let outURL = exportDir.appendingPathComponent("oldest-copy.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in outURL }
        var saveResult: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { saveResult = $0 }
        let done = await waitUntilAsync { saveResult != nil }
        XCTAssertTrue(done)
        XCTAssertEqual(saveResult, false, "Text-only export must retain draft & selected resources until explicitly discarded")

        let exported = try String(contentsOf: outURL, encoding: .utf8)
        XCTAssertTrue(exported.contains("### Selected Local Resources"))
        XCTAssertTrue(exported.contains("- selected.png"))
        XCTAssertFalse(exported.contains("- unselected.png"))
        XCTAssertTrue(FeedbackMaterialWindow.hasSelectedResources(for: oldestID),
                      "Selected local resources must stay retained after text-only export")
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == oldestID }))
        matWin.window?.close()
    }

    // MARK: - H19-11: Keep Both picks the retiring slot that fits within quota in both size orders

    @MainActor
    func testH19_11_KeepBothSelectsFittingRetiringSlotInBothSizeOrders() throws {
        // Scaled 1:1024 proportions matching 18 MiB + 26 MiB -> 44 MiB <= 48 MiB entry, <= 64 MiB total quota!
        // Replacing primary (18 KB): 26 + 44 = 70 KB > 64 KB (would fail!).
        // Replacing secondary (26 KB): 18 + 44 = 62 KB <= 64 KB (MUST succeed!).
        let kb = 1024
        for (orderName, primarySize, secondarySize) in [("small-primary-big-secondary", 18 * kb, 26 * kb), ("big-primary-small-secondary", 26 * kb, 18 * kb)] {
            resetAllStaticHooks()
            let iterSpillDir = isolation.rootDirectory.appendingPathComponent("h19-11-\(orderName)", isDirectory: true)
            try FileManager.default.createDirectory(at: iterSpillDir, withIntermediateDirectories: true)
            FeedbackMaterialWindow.spillDirectoryForTesting = iterSpillDir
            FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4 * kb
            FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 52 * kb
            FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 64 * kb

            let inc = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
            let pText = "PRIM-\(orderName)-" + String(repeating: "P", count: primarySize)
            let sText = "SECD-\(orderName)-" + String(repeating: "S", count: secondarySize)
            let pURL = try writeSpillJSON(filename: "\(inc.id.uuidString).json", sampleText: pText)
            let sURL = try writeSpillJSON(filename: "\(inc.id.uuidString).new-draft.json", sampleText: sText)
            FeedbackMaterialWindow.markIncidentHasSpillForTesting(inc.id)

            let draft = IncidentDraft(inc)
            let win = FeedbackMaterialWindow(draft)
            FeedbackMaterialWindow.registerRetainedForTesting(win)
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                win.hasCompletedInitialSpillProbeForTesting && win.hasSpillConflictForTesting
            }, "Initial probe must detect spill conflict for \(orderName)")

            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
            win.clickRetrySpillRestoreForTesting()
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                !win.isSpillRestoreInFlightForTesting && !win.isSpillSaveInFlightForTesting && !win.hasSpillConflictForTesting
            }, "Keep Both must succeed for \(orderName)")

            // Both snapshots must survive on disk!
            let dir = try XCTUnwrap(FeedbackMaterialWindow.spillDirectoryForTesting)
            let remaining = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(inc.id.uuidString) }
            XCTAssertEqual(remaining.count, 1, "Exactly one merged spill file should remain for \(orderName)")
            let mergedBytes = try String(contentsOf: remaining[0], encoding: .utf8)
            XCTAssertTrue(mergedBytes.contains("PRIM-\(orderName)"))
            XCTAssertTrue(mergedBytes.contains("SECD-\(orderName)"))
            win.window?.close()
            _ = (pURL, sURL)
        }
    }

    // MARK: - H19-12: Retrying earlier failed save A does not mark newer active draft B saved

    @MainActor
    func testH19_12_RetryingEarlierFailedSaveDoesNotMarkNewerReportSaved() async throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Draft A content"
        let idA = store.trackingIncident.id
        let badURLA = isolation.rootDirectory.appendingPathComponent("h19-12-a-fail.md")
        var failA = false
        store.saveReportAsyncDetailed(to: badURLA, writer: { _, _ in throw CocoaError(.fileWriteNoPermission) }) { ok, _ in
            XCTAssertFalse(ok)
            failA = true
        }
        let s1 = await waitUntilAsync { failA }
        XCTAssertTrue(s1)
        let failedA = try XCTUnwrap(store.failedReportSaves.first(where: { $0.originIncidentID == idA }))
        XCTAssertTrue(failedA.ownerDisplayLabel.contains("h19-12-a-fail.md"))
        XCTAssertTrue(failedA.ownerDisplayLabel.contains(String(idA.uuidString.prefix(8))))

        // Start draft B and let B's save fail too.
        store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        store.notes = "Draft B content"
        let badURLB = isolation.rootDirectory.appendingPathComponent("h19-12-b-fail.md")
        var failB = false
        store.saveReportAsyncDetailed(to: badURLB, writer: { _, _ in throw CocoaError(.fileWriteNoPermission) }) { ok, _ in
            XCTAssertFalse(ok)
            failB = true
        }
        let s2 = await waitUntilAsync { failB }
        XCTAssertTrue(s2)
        XCTAssertEqual(store.statusKey, "Could not save the report. You can copy it instead.")

        // Retry A to a writable path -> A succeeds, but B's active failure status MUST NOT flip to "Report saved."!
        let goodURLA = isolation.rootDirectory.appendingPathComponent("h19-12-a-ok.md")
        var retryAOK: Bool?
        store.retrySaveFailedReportSnapshot(failedA.id, to: goodURLA) { retryAOK = $0 }
        let s3 = await waitUntilAsync { retryAOK == true }
        XCTAssertTrue(s3)
        XCTAssertEqual(store.statusKey, "Could not save the report. You can copy it instead.",
                       "A's retry must NOT overwrite B's failure status with Report saved.")
        XCTAssertTrue(try String(contentsOf: goodURLA, encoding: .utf8).contains("Draft A content"))
        XCTAssertEqual(store.failedReportSaves.count, 1)
        XCTAssertEqual(store.failedReportSaves[0].defaultFilename, "h19-12-b-fail.md")
    }

    // MARK: - H19-13: Submitting corrected Issue #34 while #12 is in-flight supersedes #12

    @MainActor
    func testH19_13_CorrectedIssueLinkSupersedesInFlightVerification() async throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h19-13.json")
        let inc = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let issue12Started = expectation(description: "issue 12 fetch started")
        let release12 = DispatchSemaphore(value: 0)
        defer { release12.signal() }

        R19MockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues/12") {
                issue12Started.fulfill()
                _ = release12.wait(timeout: .now() + 5.0)
                let body = Data("{\"number\":12,\"title\":\"Wrong #12\",\"body\":\"Incident: \(inc.id.uuidString)\",\"created_at\":\"2026-12-23T00:00:00Z\",\"html_url\":\"https://github.com/xykong/flux-markdown/issues/12\",\"state\":\"open\"}".utf8)
                return (200, ["Content-Type": "application/json"], body)
            }
            if path.hasSuffix("/issues/34") {
                let body = Data("{\"number\":34,\"title\":\"Right #34\",\"body\":\"Incident: \(inc.id.uuidString)\",\"created_at\":\"2026-12-23T00:00:00Z\",\"html_url\":\"https://github.com/xykong/flux-markdown/issues/34\",\"state\":\"open\"}".utf8)
                return (200, ["Content-Type": "application/json"], body)
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let controller = FeedbackFollowUpController(
            file: followUpFile,
            session: makeMockSession(),
            openURL: { _ in false },
            defaults: isolation.defaults
        )
        controller.register(inc)

        controller.link("https://github.com/xykong/flux-markdown/issues/12", incident: inc.id)
        await fulfillment(of: [issue12Started], timeout: 5.0)

        // Submit corrected Issue #34 before #12 returns!
        controller.link("https://github.com/xykong/flux-markdown/issues/34", incident: inc.id)
        let linked34 = await waitUntilAsync {
            controller.state.reports.first(where: { $0.incident == inc.id })?.issue?.number == 34
        }
        XCTAssertTrue(linked34, "Corrected Issue #34 must associate immediately")

        // Release stale #12 response and ensure #34 stays bound.
        release12.signal()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(controller.state.reports.first(where: { $0.incident == inc.id })?.issue?.number, 34)
    }

    // MARK: - H19-14: Cancelled refresh during opt-out never recreates .replySync banner

    @MainActor
    func testH19_14_CancelledRefreshAfterOptOutNeverRestoresReplySyncBanner() async throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h19-14.json")
        let inc = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let futureReset = Int(Date().addingTimeInterval(600).timeIntervalSince1970)
        R19MockURLProtocol.handler = { _ in
            return (403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "\(futureReset)"], Data("{\"message\":\"rate limit\"}".utf8))
        }

        let controller = FeedbackFollowUpController(
            file: followUpFile,
            session: makeMockSession(),
            openURL: { _ in false },
            defaults: isolation.defaults
        )
        controller.enable(true)
        controller.register(inc)

        // First trigger rate limit cleanly.
        controller.refresh(force: true)
        let hitRateLimit = await waitUntilAsync { controller.scopedFailures[.replySync] != nil }
        XCTAssertTrue(hitRateLimit)

        // Same-turn refresh(force: true) followed immediately by enable(false) -> .replySync MUST stay cleared!
        controller.refresh(force: true)
        controller.enable(false)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(controller.scopedFailures[.replySync], "Cancelled refresh must not recreate .replySync banner after opt-out")
    }

    // MARK: - H19-15: HTML export timeout cancels late resource reads and bounds workers

    @MainActor
    func testH19_15_HTMLExportTimeoutPreventsLateResourceReadsAndBoundsWorkers() throws {
        let docDir = isolation.rootDirectory.appendingPathComponent("h19-15", isDirectory: true)
        try FileManager.default.createDirectory(at: docDir, withIntermediateDirectories: true)
        let imgURL = docDir.appendingPathComponent("pic.png")
        let pngData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")!
        try pngData.write(to: imgURL)
        let docURL = docDir.appendingPathComponent("doc.md")
        try "![p](pic.png)\n".write(to: docURL, atomically: true, encoding: .utf8)

        let config = WKWebViewConfiguration()
        let schemeHandler = LocalSchemeHandler()
        let analysis = MarkdownImageDataCollector.analyze(from: docURL, content: "![p](pic.png)\n", includeInlinePayload: false)
        _ = schemeHandler.setAuthorizedResources(analysis.authorizedResources, baseDirectory: analysis.canonicalBaseDirectory)
        config.setURLSchemeHandler(schemeHandler, forURLScheme: "local-md")

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "![p](pic.png)\n",
            fileURL: docURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )

        // Hold JS callback past timeout, then deliver readyPackage late -> ZERO resource reads must start!
        var capturedJSCallback: ((Result<Any, Error>) -> Void)?
        var resourceReadCount = 0
        coordinator.htmlPrepareTimeoutForTesting = 0.08
        coordinator.htmlPackageScriptRunnerForTesting = { cb in
            capturedJSCallback = cb
        }
        coordinator.htmlResourceReaderForTesting = { _, _, _ in
            resourceReadCount += 1
            return pngData
        }

        coordinator.triggerExportHTMLForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedJSCallback != nil })
        // Wait for 0.08s timeout to fire and cancel the attempt token.
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))

        // Deliver late readyPackage AFTER timeout!
        let localURLString = "local-md://\(imgURL.path)"
        capturedJSCallback?(.success([
            "status": "readyPackage",
            "html": "<img src=\"__TOK_0__\">",
            "slots": [[
                "token": "__TOK_0__",
                "attribute": "src",
                "required": true,
                "candidates": [["url": localURLString, "isLocal": true]],
            ]],
        ]))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(resourceReadCount, 0, "Timed-out HTML export must start ZERO late resource reads")
    }

    // MARK: - H19-16: CLI progress output never blocks WebKit when stderr pipe is completely full

    @MainActor
    func testH19_16_CLIProgressWriteDoesNotBlockWhenStderrPipeIsFull() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(Darwin.pipe(&fds), 0)
        let readFD = fds[0]
        let writeFD = fds[1]
        defer {
            Darwin.close(readFD)
            Darwin.close(writeFD)
        }
        // Fill the pipe completely using non-blocking writes on writeFD, then restore blocking mode.
        let origFlags = Darwin.fcntl(writeFD, F_GETFL)
        _ = Darwin.fcntl(writeFD, F_SETFL, origFlags | O_NONBLOCK)
        let chunk = [UInt8](repeating: 0x41, count: 4096)
        while Darwin.write(writeFD, chunk, chunk.count) > 0 {}
        _ = Darwin.fcntl(writeFD, F_SETFL, origFlags)

        let md = isolation.rootDirectory.appendingPathComponent("h19-16.md")
        try "# Hi\n".write(to: md, atomically: true, encoding: .utf8)
        let out = isolation.rootDirectory.appendingPathComponent("h19-16.pdf")
        let exporter = CLIExporter(rawInputPath: md.path, rawOutputPath: out.path)
        exporter.progressStderrFDForTesting = writeFD

        let start = ProcessInfo.processInfo.systemUptime
        exporter.writeProgressToStderrBestEffort("Renderer finished loading\n")
        exporter.writeProgressToStderrBestEffort("Second progress line coalesced while full\n")
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(elapsed, 0.5, "CLI progress stderr write must never block main thread on full stderr pipe")

        // Drain pipe BEFORE closing FDs so the background utility write completes cleanly.
        _ = Darwin.fcntl(readFD, F_SETFL, O_NONBLOCK)
        var buf = [UInt8](repeating: 0, count: 4096)
        while Darwin.read(readFD, &buf, buf.count) > 0 {}
        exporter.drainProgressOutputForTesting()
    }

    // MARK: - H19-17: Empty or partial preEditorRoles falls back to preEditors or preserves unresolved ledger

    func testH19_17_IncompleteRoleMapRestoresLegacyEditorsOrPreservesUnresolvedLedger() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h19-17-ledger.json")
        let journal: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "editorsRestored": false,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "priorPluginElection": "enabled",
            "pluginElectionRollbackState": "not-needed",
            "preEditors": ["public.markdown": "com.example.Editor"],
            "preEditorRoles": [:] as [String: [String: String]],
        ]
        try JSONSerialization.data(withJSONObject: journal, options: [.sortedKeys]).write(to: ledgerURL)

        // Case 1: Empty `preEditorRoles` with unambiguous `preEditors` restores com.example.Editor and verifies readback!
        var liveHandler = "com.xykong.Markdown"
        var restoredCalls: [(String, String)] = []
        let ok = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            currentEditorProvider: { uti in uti == "public.markdown" ? liveHandler : "com.example.Other" },
            setEditorProvider: { uti, handler in
                restoredCalls.append((uti, handler))
                if uti == "public.markdown" { liveHandler = handler }
                return noErr
            },
            roleHandlersProvider: { uti in
                let h = uti == "public.markdown" ? liveHandler : "com.example.Other"
                return QuickLookRegistration.EditorRoleHandlers(all: h, viewer: h, editor: h)
            },
            setRoleHandlerProvider: { _, _, _ in noErr }
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(liveHandler, "com.example.Editor", "Empty preEditorRoles must fall back to preEditors instead of skipping restoration")
        XCTAssertEqual(restoredCalls.count, 1)

        // Case 2: Empty `preEditorRoles` AND missing `preEditors` while FluxMarkdown still owns UTI -> MUST stay unresolved!
        let ledgerURL2 = isolation.rootDirectory.appendingPathComponent("h19-17-ledger-2.json")
        let incomplete: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "editorsRestored": false,
            "preEditorRoles": [:] as [String: [String: String]],
        ]
        try JSONSerialization.data(withJSONObject: incomplete, options: [.sortedKeys]).write(to: ledgerURL2)
        let ok2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL2,
            currentEditorProvider: { _ in "com.xykong.Markdown" },
            setEditorProvider: { _, _ in noErr }
        )
        XCTAssertFalse(ok2, "Empty preEditorRoles with no preEditors while self owns UTI must NOT retire journal")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL2.path), "Unresolved journal must be preserved")
    }

    // MARK: - H19-18 & H19-19: Copying Issues link retires .githubIssuesListOpen banner & Issues browser error is localized in all 6 languages

    @MainActor
    func testH19_18_And_H19_19_CopyIssuesLinkRetiresBannerAndAllSixLocalesTranslateIssuesBrowserError() throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h19-18.json")
        let controller = FeedbackFollowUpController(file: followUpFile, openURL: { _ in false }, defaults: isolation.defaults)

        // Trigger failed Open GitHub Issues action.
        let triggerFailure = FollowUpFailure(
            key: .replySync,
            incident: ErrorFeedback.capture(.general, reason: .operationFailed, stage: "follow-up-sync"),
            messageKey: "Could not check replies. Existing reminders are preserved; checking will resume later.",
            recoveryTitle: "Open GitHub Issues",
            primaryAction: .openGitHubIssuesPage
        )
        controller.performBannerPrimaryAction(for: triggerFailure)
        XCTAssertNotNil(controller.scopedFailures[.githubIssuesListOpen])
        XCTAssertNotNil(controller.failedCopyLinks[FeedbackFollowUpController.githubIssuesListLinkKey])

        // Copying the Issues link cleanly retires BOTH the link AND the .githubIssuesListOpen banner!
        let url = try XCTUnwrap(controller.failedCopyLinks[FeedbackFollowUpController.githubIssuesListLinkKey])
        XCTAssertTrue(controller.copyReplyLink(url, forItemID: FeedbackFollowUpController.githubIssuesListLinkKey, writer: { _ in true }))
        XCTAssertNil(controller.failedCopyLinks[FeedbackFollowUpController.githubIssuesListLinkKey])
        XCTAssertNil(controller.scopedFailures[.githubIssuesListOpen],
                     "Successful link copy must retire .githubIssuesListOpen banner so instructions never point to missing control")

        // H19-19: Verify Issues-list browser error key is translated in ALL 5 non-English locales!
        let key = "Could not open GitHub in your browser. Copy the link below to open it manually."
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        let appBundle = try XCTUnwrap(Bundle(url: hostResourcesURL))
        for locale in ["ar", "de", "es", "fr", "zh-Hans"] {
            let lprojPath = try XCTUnwrap(appBundle.path(forResource: locale, ofType: "lproj"), "Missing \(locale).lproj")
            let lprojBundle = try XCTUnwrap(Bundle(path: lprojPath))
            let localized = lprojBundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
            XCTAssertNotEqual(localized, "__MISSING__", "Missing translation for \(locale)")
            XCTAssertNotEqual(localized, key, "Locale \(locale) must translate Issues-list browser error instead of falling back to English")
        }
    }
}
