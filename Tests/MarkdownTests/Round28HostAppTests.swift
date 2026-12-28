import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class Round28MockGitHubURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, Data))?
    static var asyncHandler: ((URLRequest, @escaping (Int, Data) -> Void) -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let req = request
        Self.lock.lock()
        let asyncH = Self.asyncHandler
        let syncH = Self.handler
        Self.lock.unlock()

        let deliver: (Int, Data) -> Void = { [weak self] status, data in
            guard let self, let url = req.url else { return }
            let resp = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if let asyncH {
            asyncH(req, deliver)
        } else if let syncH {
            let (status, data) = syncH(req)
            deliver(status, data)
        } else {
            deliver(404, Data("{}".utf8))
        }
    }

    override func stopLoading() {}
}

/// Regression tests covering ALL 13 Round 28 Host App & CLI findings (`H28-01..H28-13`).
final class Round28HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round28-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        resetAllStaticHooks()
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in }
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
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
        Round28MockGitHubURLProtocol.lock.lock()
        Round28MockGitHubURLProtocol.handler = nil
        Round28MockGitHubURLProtocol.asyncHandler = nil
        Round28MockGitHubURLProtocol.lock.unlock()

        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = nil
        DestinationPublicationQueue.shared.expectationCaptureTimeoutForTesting = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        FeedbackMaterialWindow.clearPreservedStatesForTesting()
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.zipInputLimitForTesting = nil
        FeedbackMaterialWindow.resourceBudgetProbeTimeoutForTesting = nil
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = nil
        FeedbackMaterialWindow.beforeDiscardCommitPointHookForTesting = nil
        FeedbackMaterialWindow.afterDiscardCommitPointHookForTesting = nil
        FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = nil
        FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = nil
        FeedbackMaterialWindow.productionDiscardLstatForTesting = nil
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = nil
        FeedbackMaterialWindow.productionDiscardRenameForTesting = nil
        FeedbackMaterialWindow.spillLockTimeoutForTesting = nil
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
        FeedbackMaterialWindow.oversizedCloseAlertPresenterForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
        FeedbackMaterialWindow.confirmBackingFileDivergenceForTesting = nil
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = nil
        FeedbackMaterialWindow.accessibilityNotificationObserverForTesting = nil
        QuickLookRegistration.defaultLedgerURLForTesting = nil
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        DocumentPositionStore.shared.resetHighWaterForTesting()
        DocumentPositionStore.searchRequests.resetHighWaterForTesting()
        DocumentWindowPlacementStore.shared.resetHighWaterForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        AppDelegate.presentOpenFailureForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.preferenceProvider = { AppearancePreference.shared }
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveLockTimeoutForTesting = nil
            GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            GeneralFeedbackDraftStore.discardOperationTimeoutForTesting = nil
            GeneralFeedbackDraftStore.shared.resetRecoveryPersistenceForTesting()
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        return predicate()
    }

    private func waitDrained(_ queue: DestinationPublicationQueue = .shared, timeout: TimeInterval = 4.0) -> Bool {
        var drained = false
        queue.flushPendingWritesAsync(timeout: timeout) { _ in drained = true }
        return waitUntil(timeout: timeout + 0.5) { drained }
    }

    @discardableResult
    private func writeSpillFixture(
        in dir: URL,
        filename: String,
        sampleText: String,
        stateVersion: UUID? = UUID(),
        includeDiagnostics: Bool = true,
        diagnosticsEditRevision: UInt64 = 0,
        diagnosticsContentRevision: UInt64 = 0,
        customDiagnostics: String? = nil,
        notes: String = "",
        textEditRevision: UInt64 = 0
    ) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var payload: [String: Any] = [
            "activeSnapshotID": UUID().uuidString,
            "sampleSlot": [
                "text": sampleText,
                "provenance": "user-edited-sample",
                "displayName": "sample.md",
                "resources": [],
            ],
            "activeModeIndex": 0,
            "includeDiagnostics": includeDiagnostics,
            "diagnosticsEditRevision": diagnosticsEditRevision,
            "diagnosticsContentRevision": diagnosticsContentRevision,
            "explicitDiagnosticsChoice": false,
            "notes": notes,
            "textEditRevision": textEditRevision,
            "additionalAlternates": [],
        ]
        if let stateVersion {
            payload["stateVersion"] = stateVersion.uuidString
        }
        if let customDiagnostics {
            payload["customDiagnostics"] = customDiagnostics
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let url = dir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - H28-01 (P1): Switching saved version picks A -> B never deletes unexported A during Save Oldest Draft

    @MainActor
    func testH28_01_SelectingAThenBDoesNotOmitOrDeleteProtectedVersionOnSaveOldestDraft() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h28-01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let inc = ErrorFeedback.capture(.general, stage: "h28-01")
        let id = inc.id
        let fileA = try writeSpillFixture(in: spillDir, filename: "\(id.uuidString).draft-01-a.json", sampleText: "UNIQUE_SAMPLE_A_H28_01", stateVersion: UUID())
        let fileB = try writeSpillFixture(in: spillDir, filename: "\(id.uuidString).draft-02-b.json", sampleText: "UNIQUE_SAMPLE_B_H28_01", stateVersion: UUID())

        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        // First pick A via Use Restored Copy, then resolve again and pick B.
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        var pickStep = 0
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            pickStep += 1
            if pickStep == 1 {
                return choices.firstIndex(where: { $0.sampleText.contains("UNIQUE_SAMPLE_A_H28_01") })
            }
            return choices.firstIndex(where: { $0.sampleText.contains("UNIQUE_SAMPLE_B_H28_01") })
        }

        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { pickStep == 1 && !win.isSpillRestoreInFlightForTesting })
        XCTAssertEqual(win.sampleTextForTesting, "UNIQUE_SAMPLE_A_H28_01")

        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { pickStep == 2 && !win.isSpillRestoreInFlightForTesting })
        XCTAssertEqual(win.sampleTextForTesting, "UNIQUE_SAMPLE_B_H28_01")

        // Capture exported Markdown and cleanup inventory as Save Oldest Draft does.
        var supplementResult: Result<FeedbackMaterialWindow.MaterialExportSupplement, Error>?
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: id) { result in
            supplementResult = result
        }
        XCTAssertTrue(waitUntil { supplementResult != nil })
        let supplement = try XCTUnwrap(supplementResult).get()
        let exportedMarkdown = supplement.markdown ?? ""

        // Run cleanup using the captured inventory.
        var cleanupDone = false
        FeedbackMaterialWindow.discardArchivedMaterials(
            for: id,
            isEvictedCleanup: true,
            expectedExportedInventory: supplement.exportedInventory
        ) { _, _ in
            cleanupDone = true
        }
        XCTAssertTrue(waitUntil { cleanupDone })

        // Invariant: EVERY distinct sample must either be present in the exported Markdown OR remain recoverable on disk!
        for (sample, url) in [("UNIQUE_SAMPLE_A_H28_01", fileA), ("UNIQUE_SAMPLE_B_H28_01", fileB)] {
            if !exportedMarkdown.contains(sample) {
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                              "H28-01: Sample \(sample) absent from export MUST remain recoverable on disk")
                let bytes = try Data(contentsOf: url)
                XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(sample))
            }
        }
        // Specifically with replaced adopted mapping, BOTH A and B are represented in the export.
        XCTAssertTrue(exportedMarkdown.contains("UNIQUE_SAMPLE_A_H28_01"),
                      "H28-01: Unchosen protected version A must be included in Save Oldest Draft export")
        XCTAssertTrue(exportedMarkdown.contains("UNIQUE_SAMPLE_B_H28_01"),
                      "H28-01: Active version B must be included in Save Oldest Draft export")
    }

    // MARK: - H28-02 (P1): Retrying archived cleanup after restoring & editing draft must not close editor or lose edits

    @MainActor
    func testH28_02_RetryingArchivedCleanupAfterRestoreAndEditPreservesNewSampleAndOpenEditor() throws {
        // Case 1: Fail one verification read on archived oldest draft -> open its materials and edit
        // in memory BEFORE restoring -> Try Again on archived cleanup MUST refuse and preserve both
        // the open editor and the new sample.
        let spillDir1 = isolation.rootDirectory.appendingPathComponent("h28-02-spill-1", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir1, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir1

        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store1.notes = "Oldest report notes"
        let oldestID1 = store1.trackingIncident.id
        let fileURL1 = try writeSpillFixture(in: spillDir1, filename: "\(oldestID1.uuidString).json", sampleText: "ORIGINAL_EXPORTED_SAMPLE_1")
        let seeded1 = expectation(description: "seed oldest1 disk awareness")
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID1, forceDiskScan: true) { _ in seeded1.fulfill() }
        wait(for: [seeded1], timeout: 3.0)

        for i in 1...10 {
            store1.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store1.notes = "Draft \(i)"
        }
        XCTAssertEqual(store1.oldestEvictableDraftIfStartingNewReport?.id, oldestID1)

        let exportURL1 = isolation.rootDirectory.appendingPathComponent("h28-02-oldest-export-1.md")
        var readAttempts1 = 0
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url.lastPathComponent == fileURL1.lastPathComponent {
                readAttempts1 += 1
                // Attempt 1 is export assembly (succeeds); attempt 2 is cleanup verification (fail once with EIO).
                if readAttempts1 == 2 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
            }
            return try Data(contentsOf: url)
        }
        store1.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store1.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL1 }

        var saveCompleted1: Bool?
        store1.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
            saveCompleted1 = ok
        }
        XCTAssertTrue(waitUntil { saveCompleted1 == true && !store1.archivedMaterialCleanupFailures.isEmpty },
                      "saveCompleted=\(String(describing: saveCompleted1)) readAttempts=\(readAttempts1) failures=\(store1.archivedMaterialCleanupFailures.count)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL1.path))

        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let reopened1 = FeedbackMaterialWindow(try XCTUnwrap(store1.liveMaterialDraft(for: oldestID1)))
        FeedbackMaterialWindow.registerRetainedForTesting(reopened1)
        openedWindows.append(reopened1.window!)
        XCTAssertTrue(waitUntil { reopened1.hasCompletedInitialSpillProbeForTesting })
        reopened1.setEditorTextForTesting("NEW_POST_EXPORT_USER_EDIT_H28_02")

        var retryResultA: Bool?
        store1.retryArchivedMaterialCleanup(oldestID1) { ok in retryResultA = ok }
        XCTAssertTrue(waitUntil { retryResultA != nil })
        XCTAssertEqual(retryResultA, false, "H28-02: Try Again on archived cleanup must NOT report success after live material edits")
        XCTAssertEqual(reopened1.sampleTextForTesting, "NEW_POST_EXPORT_USER_EDIT_H28_02",
                       "H28-02: Post-export edited sample must survive Try Again")
        XCTAssertFalse(reopened1.isClosedForTesting,
                       "H28-02: Open material editor must NOT be closed by stale archived cleanup")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL1.path),
                      "H28-02: Disk file must not be deleted by stale cleanup")

        // Case 2: Exact Codex H28-02 trigger — fail one verification read, Restore Previous Draft
        // until active, open its materials, edit sample without writing to disk, verify pending
        // archived cleanup was invalidated AND any stale evicted-cleanup call refuses to close
        // the editor or delete the file.
        let spillDir2 = isolation.rootDirectory.appendingPathComponent("h28-02-spill-2", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir2, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir2

        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store2.notes = "Oldest report 2"
        let oldestID2 = store2.trackingIncident.id
        let fileURL2 = try writeSpillFixture(in: spillDir2, filename: "\(oldestID2.uuidString).json", sampleText: "ORIGINAL_EXPORTED_SAMPLE_2")
        let seeded2 = expectation(description: "seed oldest2 disk awareness")
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID2, forceDiskScan: true) { _ in seeded2.fulfill() }
        wait(for: [seeded2], timeout: 3.0)

        for i in 1...10 {
            store2.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store2.notes = "Draft2 \(i)"
        }
        let exportURL2 = isolation.rootDirectory.appendingPathComponent("h28-02-oldest-export-2.md")
        var readAttempts2 = 0
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url.lastPathComponent == fileURL2.lastPathComponent {
                readAttempts2 += 1
                if readAttempts2 == 2 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
            }
            return try Data(contentsOf: url)
        }
        store2.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store2.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL2 }

        var saveCompleted2: Bool?
        store2.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in saveCompleted2 = ok }
        XCTAssertTrue(waitUntil { saveCompleted2 == true && !store2.archivedMaterialCleanupFailures.isEmpty })
        let capturedFailure = try XCTUnwrap(store2.archivedMaterialCleanupFailures.first)

        // Restore oldest draft to active: pending archived cleanup is invalidated immediately!
        XCTAssertTrue(store2.restorePreviousDraft(oldestID2))
        XCTAssertEqual(store2.trackingIncident.id, oldestID2)
        XCTAssertTrue(store2.archivedMaterialCleanupFailures.isEmpty,
                      "H28-02: Restoring draft to active must invalidate pending automatic archived cleanup")

        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let reopened2 = FeedbackMaterialWindow(store2.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(reopened2)
        openedWindows.append(reopened2.window!)
        XCTAssertTrue(waitUntil { reopened2.hasCompletedInitialSpillProbeForTesting })
        reopened2.setEditorTextForTesting("RESTORED_AND_EDITED_SAMPLE_H28_02")

        // Even calling low-level `discardArchivedMaterials` with the stale exported revision MUST refuse!
        var staleCleanupRemoved: Bool?
        FeedbackMaterialWindow.discardArchivedMaterials(
            for: oldestID2,
            isEvictedCleanup: true,
            expectedExportedInventory: capturedFailure.expectedExportedInventory,
            expectedMaterialEditRevision: capturedFailure.expectedMaterialEditRevision
        ) { removed, _ in
            staleCleanupRemoved = removed
        }
        XCTAssertTrue(waitUntil { staleCleanupRemoved != nil })
        XCTAssertEqual(staleCleanupRemoved, false)
        XCTAssertEqual(reopened2.sampleTextForTesting, "RESTORED_AND_EDITED_SAMPLE_H28_02")
        XCTAssertFalse(reopened2.isClosedForTesting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL2.path))
    }

    // MARK: - H28-03 (P1): Second launch never sweeps pending spill, and metadata publish verifies/recreates payload before releasing RAM

    @MainActor
    func testH28_03_SecondInstanceDoesNotSweepPendingSpillAndPublishVerifiesPayloadBeforeReleasingRAM() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h28-03-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 64

        let storeA = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let storeB = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })

        let payloadText = String(repeating: "H28_03_UNIQUE_REPORT_BODY_", count: 20)
        storeA.notes = payloadText

        // Fail ONLY index publication on store A's first failed report save while letting spill file write succeed!
        var failIndexWrite = true
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { data, url in
            if failIndexWrite {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
            }
            try PrivateFileWriter.writeAtomic(data, to: url)
        }

        let targetURL = isolation.rootDirectory.appendingPathComponent("h28-03-dest.md")
        var saveDone = false
        storeA.saveReportAsync(to: targetURL, writer: { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }) { _ in
            saveDone = true
        }
        XCTAssertTrue(waitUntil { saveDone && storeA.failedReportSaves.count == 1 })
        let failedRowID = try XCTUnwrap(storeA.failedReportSaves.first?.id)
        let pendingURL = try XCTUnwrap(storeA.failedReportSaves.first?.pendingUnindexedSpillURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingURL.path),
                      "Spill payload file should be written to disk")

        // Now launch instance B (independent store instance sharing the same spill directory) and run launch reconciliation!
        var bReconciled = false
        storeB.reconcilePersistedFailedSavesOnLaunch { bReconciled = true }
        XCTAssertTrue(waitUntil { bReconciled })
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingURL.path),
                      "H28-03: Instance B's launch sweep MUST NOT delete instance A's pending spill file")

        // Now allow index writes again, toggle Include diagnostics in A, and verify exact round-trip from BOTH A and a fresh store C!
        failIndexWrite = false
        var toggleDone = false
        storeA.setFailedReportSaveIncludeDiagnostics(failedRowID, false) { toggleDone = true }
        XCTAssertTrue(waitUntil { toggleDone })

        var copiedFromA: String?
        _ = storeA.copyFailedReportSnapshot(failedRowID, using: { text in copiedFromA = text; return true })
        XCTAssertTrue(waitUntil { copiedFromA != nil })
        XCTAssertTrue(copiedFromA?.contains(payloadText) == true,
                      "H28-03: Instance A must round-trip exact payload after metadata publish")

        let storeC = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var cReconciled = false
        storeC.reconcilePersistedFailedSavesOnLaunch { cReconciled = true }
        XCTAssertTrue(waitUntil { cReconciled && storeC.failedReportSaves.count == 1 })
        var copiedFromC: String?
        _ = storeC.copyFailedReportSnapshot(failedRowID, using: { text in copiedFromC = text; return true })
        XCTAssertTrue(waitUntil { copiedFromC != nil })
        XCTAssertEqual(copiedFromC, copiedFromA,
                       "H28-03: Fresh store C must read the exact same persisted payload")

        // Defense-in-depth subcase: EVEN IF an external tool removes the pending file before A's metadata publish,
        // A recreates the payload from its retained RAM snapshot before promoting URL / releasing memory!
        let storeA2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let payloadText2 = String(repeating: "H28_03_RECREATED_SNAPSHOT_", count: 20)
        storeA2.notes = payloadText2
        failIndexWrite = true
        var save2Done = false
        storeA2.saveReportAsync(to: targetURL, writer: { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }) { _ in
            save2Done = true
        }
        XCTAssertTrue(waitUntil { save2Done && storeA2.failedReportSaves.count == 1 })
        let row2ID = try XCTUnwrap(storeA2.failedReportSaves.first?.id)
        let pendingURL2 = try XCTUnwrap(storeA2.failedReportSaves.first?.pendingUnindexedSpillURL)
        try FileManager.default.removeItem(at: pendingURL2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingURL2.path))

        failIndexWrite = false
        var toggle2Done = false
        storeA2.setFailedReportSaveIncludeDiagnostics(row2ID, false) { toggle2Done = true }
        XCTAssertTrue(waitUntil { toggle2Done })
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingURL2.path),
                      "H28-03: Metadata publish must recreate missing pending file from retained RAM snapshot before clearing memory")
        var copiedFromA2: String?
        _ = storeA2.copyFailedReportSnapshot(row2ID, using: { text in copiedFromA2 = text; return true })
        XCTAssertTrue(waitUntil { copiedFromA2 != nil })
        XCTAssertTrue(copiedFromA2?.contains(payloadText2) == true)
    }

    // MARK: - H28-04 (P2): GUI exports (HTML, report, reproduction ZIP) replace unchanged approved destination, cancel cleanly, and reject concurrent changes

    @MainActor
    func testH28_04_GUIExportsAllowConfirmedReplacePreserveOnCancelAndRejectChangedOrAppearedFiles() throws {
        // 1) HTML export via MarkdownWebView.Coordinator.writeFrozenHTMLSnapshot
        let htmlDest = isolation.rootDirectory.appendingPathComponent("h28-04.html")
        try "<html>ORIGINAL</html>".write(to: htmlDest, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        var htmlConfirmCalls = 0
        coord.htmlReplaceConfirmationProviderForTesting = { _, _ in
            htmlConfirmCalls += 1
            return true
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>APPROVED_REPLACE</html>",
            to: htmlDest,
            defaultFilename: "h28-04.html",
            frozenScope: UUID(),
            frozenFileURL: nil,
            frozenSettings: [:],
            attemptSequence: 1,
            originWebView: nil
        )
        XCTAssertTrue(waitDrained())
        XCTAssertEqual(htmlConfirmCalls, 1)
        XCTAssertEqual(try String(contentsOf: htmlDest, encoding: .utf8), "<html>APPROVED_REPLACE</html>")

        // Cancel preserves existing file.
        coord.htmlReplaceConfirmationProviderForTesting = { _, _ in
            htmlConfirmCalls += 1
            return false
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>CANCELLED</html>",
            to: htmlDest,
            defaultFilename: "h28-04.html",
            frozenScope: UUID(),
            frozenFileURL: nil,
            frozenSettings: [:],
            attemptSequence: 2,
            originWebView: nil
        )
        XCTAssertTrue(waitDrained())
        XCTAssertEqual(htmlConfirmCalls, 2)
        XCTAssertEqual(try String(contentsOf: htmlDest, encoding: .utf8), "<html>APPROVED_REPLACE</html>")

        // Concurrent modification AFTER user confirms replacement is rejected!
        let externalHTML = "<html>EXTERNAL_AFTER_CONSENT</html>"
        coord.htmlReplaceConfirmationProviderForTesting = { _, _ in
            htmlConfirmCalls += 1
            try? externalHTML.write(to: htmlDest, atomically: true, encoding: .utf8)
            return true
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>STALE_OVERWRITE</html>",
            to: htmlDest,
            defaultFilename: "h28-04.html",
            frozenScope: UUID(),
            frozenFileURL: nil,
            frozenSettings: [:],
            attemptSequence: 3,
            originWebView: nil
        )
        XCTAssertTrue(waitDrained())
        XCTAssertEqual(try String(contentsOf: htmlDest, encoding: .utf8), externalHTML)

        // Absent target where an independent file appears before write is rejected!
        let absentHTML = isolation.rootDirectory.appendingPathComponent("h28-04-absent.html")
        coord.beforeHTMLWriteHookForTesting = { url in
            try? "<html>APPEARED_LATE</html>".write(to: url, atomically: true, encoding: .utf8)
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>SHOULD_NOT_OVERWRITE</html>",
            to: absentHTML,
            defaultFilename: "h28-04-absent.html",
            frozenScope: UUID(),
            frozenFileURL: nil,
            frozenSettings: [:],
            attemptSequence: 4,
            originWebView: nil
        )
        XCTAssertTrue(waitDrained())
        XCTAssertEqual(try String(contentsOf: absentHTML, encoding: .utf8), "<html>APPEARED_LATE</html>")
        coord.beforeHTMLWriteHookForTesting = nil

        // 2) GeneralFeedbackDraftStore.saveReportAsync
        let reportDest = isolation.rootDirectory.appendingPathComponent("h28-04-report.md")
        try "OLD REPORT".write(to: reportDest, atomically: true, encoding: .utf8)
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "APPROVED_REPORT_REPLACE"
        var reportConfirmCalls = 0
        store.replaceConfirmationProviderForTesting = { _, _ in
            reportConfirmCalls += 1
            return true
        }
        var reportOK: Bool?
        store.saveReportAsync(to: reportDest) { ok in reportOK = ok }
        XCTAssertTrue(waitUntil { reportOK == true } && waitDrained())
        XCTAssertEqual(reportConfirmCalls, 1)
        XCTAssertTrue(try String(contentsOf: reportDest, encoding: .utf8).contains("APPROVED_REPORT_REPLACE"))

        // Cancel leaves report intact and records ZERO failedReportSaves!
        store.notes = "CANCELLED_REPORT"
        store.replaceConfirmationProviderForTesting = { _, _ in
            reportConfirmCalls += 1
            return false
        }
        var reportCancelResult: Bool?
        store.saveReportAsync(to: reportDest) { ok in reportCancelResult = ok }
        XCTAssertTrue(waitUntil { reportCancelResult == false } && waitDrained())
        XCTAssertTrue(try String(contentsOf: reportDest, encoding: .utf8).contains("APPROVED_REPORT_REPLACE"))
        XCTAssertTrue(store.failedReportSaves.isEmpty, "H28-04: Cancelled replacement must not create a FailedReportSave row")

        // 3) FeedbackMaterialWindow reproduction ZIP save
        let zipDest = isolation.rootDirectory.appendingPathComponent("h28-04-repro.zip")
        try Data("OLD_ZIP_CONTENT".utf8).write(to: zipDest)
        let inc = ErrorFeedback.capture(.general, stage: "h28-04-zip")
        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setEditorTextForTesting("# Sample for H28-04 ZIP\n")
        let pkg = try FeedbackReproduction.prepare(
            source: "# Sample for H28-04 ZIP\n",
            mode: "sample",
            diagnostics: "",
            incident: inc.id
        )
        var zipConfirmCalls = 0
        win.zipReplaceConfirmationProviderForTesting = { _, _ in
            zipConfirmCalls += 1
            return true
        }
        var zipRes: Result<URL, Error>?
        win.writePackageAsync(to: zipDest, package: pkg) { zipRes = $0 }
        XCTAssertTrue(waitUntil { zipRes != nil } && waitDrained())
        XCTAssertEqual(zipConfirmCalls, 1)
        if case .success = zipRes {} else { XCTFail("Expected confirmed ZIP replacement to succeed, got \(String(describing: zipRes))") }
        let writtenZipBytes = try Data(contentsOf: zipDest)
        XCTAssertNotEqual(writtenZipBytes, Data("OLD_ZIP_CONTENT".utf8))

        // Cancel ZIP replacement preserves existing ZIP!
        win.zipReplaceConfirmationProviderForTesting = { _, _ in
            zipConfirmCalls += 1
            return false
        }
        var zipCancelRes: Result<URL, Error>?
        win.writePackageAsync(to: zipDest, package: pkg) { zipCancelRes = $0 }
        XCTAssertTrue(waitUntil { zipCancelRes != nil } && waitDrained())
        XCTAssertEqual(try Data(contentsOf: zipDest), writtenZipBytes)
    }

    // MARK: - H28-05 (P2): Source view finishes without calling synchronous path resolution on main thread

    @MainActor
    func testH28_05_UncachedSourceRenderCompletesWithoutMainThreadStorageBlocking() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h28-05-source.md")
        try "# Source Bypass\n".write(to: docURL, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(nil)
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        var calledOnMain = false
        coord.canonicalPathResolverForTesting = { url in
            if Thread.isMainThread { calledOnMain = true }
            _ = gate.wait(timeout: .now() + 5.0)
            return url.standardizedFileURL.path
        }

        var jsFinished = false
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            jsFinished = true
            cb(.success(["status": "completed"]))
        }

        // Track main-queue heartbeat while canonical path resolver is blocked!
        var heartbeatFired = false
        coord.render(
            webView: webView,
            content: "# Source Bypass\n",
            fileURL: docURL,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        DispatchQueue.main.async { heartbeatFired = true }

        XCTAssertTrue(waitUntil(timeout: 2.0) { jsFinished && coord.isDOMMountedForTesting && heartbeatFired },
                      "H28-05: Uncached source render and main-queue heartbeat MUST complete before blocked path resolver releases")
        XCTAssertFalse(calledOnMain, "H28-05: Canonical path resolver must NEVER run synchronously on the main thread")
        gate.signal()
    }

    // MARK: - H28-06 (P2): Delayed canonical lookup binds documentId onto mounted source render and rejects stale switch

    @MainActor
    func testH28_06_UncachedSourceRenderBindsDelayedDocumentIDAndRejectsStaleSwitch() throws {
        let docA = isolation.rootDirectory.appendingPathComponent("h28-06-a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("h28-06-b.md")
        try "# Doc A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: docB, atomically: true, encoding: .utf8)
        let canonA = DocumentOpenSupport.canonicalPhysicalPath(for: docA)
        let expectedDocIDA = ReadingJourneyStore.documentID(canonicalPath: canonA)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(nil)
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)

        let gateA = DispatchSemaphore(value: 0)
        defer { gateA.signal() }
        coord.canonicalPathResolverForTesting = { url in
            if url == docA {
                _ = gateA.wait(timeout: .now() + 5.0)
                return canonA
            }
            return DocumentOpenSupport.canonicalPhysicalPath(for: url)
        }

        var boundIdentities: [(docID: String, generation: String)] = []
        coord.bindReadingIdentityEvaluatorForTesting = { docID, gen, _ in
            boundIdentities.append((docID, gen))
        }
        var renderDone = false
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
            renderDone = true
        }

        coord.render(
            webView: webView,
            content: "# Doc A\n",
            fileURL: docA,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { renderDone && coord.isDOMMountedForTesting })
        XCTAssertTrue(boundIdentities.isEmpty, "Binding must wait until canonical path resolves")

        // Release delayed lookup -> MUST bind docA's documentId to the mounted source generation!
        gateA.signal()
        XCTAssertTrue(waitUntil { boundIdentities.count == 1 })
        XCTAssertEqual(boundIdentities[0].docID, expectedDocIDA,
                       "H28-06: Delayed canonical lookup must bind exact documentId onto mounted source page")

        // Stale control: start uncached render for docA, switch to docB before gate releases -> MUST NOT bind docA!
        let coord2 = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView2 = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord2.setCanonicalFilePathForTesting(nil)
        coord2.bindForTesting(webView: webView2, fileURL: docA, rendererReady: true)
        let gateStale = DispatchSemaphore(value: 0)
        defer { gateStale.signal() }
        coord2.canonicalPathResolverForTesting = { url in
            if url == docA {
                _ = gateStale.wait(timeout: .now() + 5.0)
                return canonA
            }
            return DocumentOpenSupport.canonicalPhysicalPath(for: url)
        }
        var staleBindings: [String] = []
        coord2.bindReadingIdentityEvaluatorForTesting = { docID, _, _ in staleBindings.append(docID) }
        var jsEvalCount = 0
        coord2.renderJavaScriptEvaluatorForTesting = { _, cb in
            jsEvalCount += 1
            cb(.success(["status": "completed"]))
        }

        coord2.render(
            webView: webView2,
            content: "# Doc A\n",
            fileURL: docA,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { jsEvalCount == 1 && coord2.isDOMMountedForTesting })

        // Switch document to docB before docA's lookup resolves!
        coord2.bindForTesting(webView: webView2, fileURL: docB, rendererReady: true)
        coord2.setCanonicalFilePathForTesting(DocumentOpenSupport.canonicalPhysicalPath(for: docB))
        coord2.render(
            webView: webView2,
            content: "# Doc B\n",
            fileURL: docB,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil { jsEvalCount == 2 && coord2.isDOMMountedForTesting })

        gateStale.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(staleBindings.contains(expectedDocIDA),
                       "H28-06: Stale canonical lookup after document switch MUST be rejected")
    }

    // MARK: - H28-07 (P2): Interrupted multi-file discard restores BOTH files before commit and NEITHER after commit

    @MainActor
    func testH28_07_InterruptedMultiFileDiscardRestoresBothBeforeCommitAndNeitherAfterCommit() throws {
        let inc = ErrorFeedback.capture(.general, stage: "h28-07")
        let id = inc.id
        let nameA = "\(id.uuidString).draft-01-a.json"
        let nameB = "\(id.uuidString).draft-02-b.json"

        // Boundary 1: Interrupt right AFTER unlinking staged A and BEFORE unlinking staged B (uncommitted!).
        let dir1 = isolation.rootDirectory.appendingPathComponent("h28-07-uncommitted", isDirectory: true)
        let origA1 = try writeSpillFixture(in: dir1, filename: nameA, sampleText: "MULTI_FILE_BYTES_A_H28_07")
        let origB1 = try writeSpillFixture(in: dir1, filename: nameB, sampleText: "MULTI_FILE_BYTES_B_H28_07")
        let bytesA = try Data(contentsOf: origA1)
        let bytesB = try Data(contentsOf: origB1)

        // Snapshot directory state after 1st staged unlink (simulating crash/kill before 2nd unlink!).
        let crashSnapDir = isolation.rootDirectory.appendingPathComponent("h28-07-crash-snap", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = dir1
        var unlinkCount = 0
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = { url in
            unlinkCount += 1
            try FileManager.default.removeItem(at: url)
            if unlinkCount == 1 {
                // Capture exact on-disk state right between unlink(A) and unlink(B) (simulating SIGKILL!).
                try FileManager.default.copyItem(at: dir1, to: crashSnapDir)
            }
        }
        var d1Done = false
        FeedbackMaterialWindow.discardArchivedMaterials(for: id) { _, _ in d1Done = true }
        XCTAssertTrue(waitUntil { d1Done })
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = nil

        // Run a fresh startup reconciler with ZERO in-memory backups against the mid-unlink crash snapshot!
        var r1Done = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsAsync(in: crashSnapDir) { r1Done = true }
        XCTAssertTrue(waitUntil { r1Done })
        XCTAssertEqual(try Data(contentsOf: crashSnapDir.appendingPathComponent(nameA)), bytesA,
                       "H28-07: Uncommitted mid-unlink restart MUST restore file A byte-for-byte")
        XCTAssertEqual(try Data(contentsOf: crashSnapDir.appendingPathComponent(nameB)), bytesB,
                       "H28-07: Uncommitted mid-unlink restart MUST restore file B byte-for-byte")

        // Boundary 2: Interrupt right AFTER writing `committed = true` (before removing rollback copies & journal).
        let dir2 = isolation.rootDirectory.appendingPathComponent("h28-07-committed", isDirectory: true)
        _ = try writeSpillFixture(in: dir2, filename: nameA, sampleText: "MULTI_FILE_BYTES_A_H28_07")
        _ = try writeSpillFixture(in: dir2, filename: nameB, sampleText: "MULTI_FILE_BYTES_B_H28_07")
        let committedSnapDir = isolation.rootDirectory.appendingPathComponent("h28-07-committed-snap", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = dir2
        FeedbackMaterialWindow.afterDiscardCommitPointHookForTesting = { _ in
            try? FileManager.default.copyItem(at: dir2, to: committedSnapDir)
        }
        var d2Done = false
        FeedbackMaterialWindow.discardArchivedMaterials(for: id) { _, _ in d2Done = true }
        XCTAssertTrue(waitUntil { d2Done })
        FeedbackMaterialWindow.afterDiscardCommitPointHookForTesting = nil

        var r2Done = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsAsync(in: committedSnapDir) { r2Done = true }
        XCTAssertTrue(waitUntil { r2Done })
        XCTAssertFalse(FileManager.default.fileExists(atPath: committedSnapDir.appendingPathComponent(nameA).path),
                       "H28-07: Committed restart must leave file A absent")
        XCTAssertFalse(FileManager.default.fileExists(atPath: committedSnapDir.appendingPathComponent(nameB).path),
                       "H28-07: Committed restart must leave file B absent")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: committedSnapDir.path)
            .filter { !$0.hasPrefix(".spill.lock") }
        XCTAssertTrue(leftovers.isEmpty, "H28-07: Committed restart must clean up all rollback copies and journals: \(leftovers)")
    }

    // MARK: - H28-08 (P2): Transient EIO on staged-file lstat preserves journal & restores original on healthy retry

    @MainActor
    func testH28_08_FailedStagedLookupPreservesJournalAndRestoresOriginalOnHealthyRetry() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h28-08-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = dir

        let inc = ErrorFeedback.capture(.general, stage: "h28-08")
        let id = inc.id
        let origName = "\(id.uuidString).json"
        let stagedName = ".flux-discard-stage-\(UUID().uuidString).tmp"
        let txName = ".flux-discard-tx-\(UUID().uuidString).json"

        // Create an intact uncommitted staged file + journal directly (simulating crash right after rename).
        let origTmp = try writeSpillFixture(in: dir, filename: origName, sampleText: "INTACT_STAGED_DRAFT_H28_08")
        let expectedBytes = try Data(contentsOf: origTmp)
        let stagedURL = dir.appendingPathComponent(stagedName)
        try FileManager.default.moveItem(at: origTmp, to: stagedURL)
        let txPayload: [String: Any] = [
            "version": 1,
            "transactionID": UUID().uuidString,
            "incidentID": id.uuidString,
            "ownerPID": 999_999,
            "committed": false,
            "entries": [
                ["originalFilename": origName, "stagedFilename": stagedName]
            ],
        ]
        let txURL = dir.appendingPathComponent(txName)
        try JSONSerialization.data(withJSONObject: txPayload).write(to: txURL, options: .atomic)

        // Inject EIO on staged-file lookup during first reconciliation!
        FeedbackMaterialWindow.productionDiscardLstatForTesting = { url in
            if url.lastPathComponent == stagedName {
                return EIO
            }
            var st = stat()
            return url.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return EINVAL }
                return Darwin.lstat(p, &st) == 0 ? 0 : errno
            }
        }
        var r1Done = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsAsync(in: dir) { r1Done = true }
        XCTAssertTrue(waitUntil { r1Done })
        XCTAssertTrue(FileManager.default.fileExists(atPath: txURL.path),
                      "H28-08: Transient EIO on staged lookup MUST preserve the recovery journal")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path),
                      "H28-08: Staged draft must remain intact")

        // Now repeat with healthy lookup -> original bytes are restored AND journal retires!
        FeedbackMaterialWindow.productionDiscardLstatForTesting = nil
        var r2Done = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsAsync(in: dir) { r2Done = true }
        XCTAssertTrue(waitUntil { r2Done })
        XCTAssertFalse(FileManager.default.fileExists(atPath: txURL.path),
                       "H28-08: Healthy retry must retire journal after restoration")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(origName)), expectedBytes,
                       "H28-08: Original draft bytes must be restored intact")
    }

    // MARK: - H28-09 (P2): Late manual verification response cannot undo explicit Unlink Issue

    @MainActor
    func testH28_09_LateManualLinkResponseCannotUndoExplicitUnlinkWhileFreshManualLinkSucceeds() throws {
        let stateFile = isolation.rootDirectory.appendingPathComponent("h28-09-followup.json")
        let suiteName = "com.xykong.flux-markdown.test.h28-09.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "feedback.followReplies")

        let inc = ErrorFeedback.capture(.general, stage: "h28-09")
        let id = inc.id
        let issueNumber = 4242
        let issueJSON: [String: Any] = [
            "number": issueNumber,
            "title": "Matched Issue",
            "body": "Incident: \(id.uuidString)\nDetails",
            "html_url": "https://github.com/xykong/flux-markdown/issues/\(issueNumber)",
            "user": ["login": "reporter"],
            "created_at": "2026-12-20T00:00:00Z",
        ]
        let singleIssueData = try JSONSerialization.data(withJSONObject: issueJSON)
        let listIssuesData = try JSONSerialization.data(withJSONObject: [issueJSON])

        var heldFirstManualFetch: ((Int, Data) -> Void)?
        var manualFetchCount = 0
        Round28MockGitHubURLProtocol.lock.lock()
        Round28MockGitHubURLProtocol.asyncHandler = { req, deliver in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues/\(issueNumber)") {
                manualFetchCount += 1
                if manualFetchCount == 1 {
                    heldFirstManualFetch = deliver
                } else {
                    deliver(200, singleIssueData)
                }
            } else if path.hasSuffix("/issues") {
                deliver(200, listIssuesData)
            } else {
                deliver(200, Data("[]".utf8))
            }
        }
        Round28MockGitHubURLProtocol.lock.unlock()

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Round28MockGitHubURLProtocol.self]
        let session = URLSession(configuration: config)

        let controller = FeedbackFollowUpController(file: stateFile, session: session, openURL: { _ in true }, defaults: defaults)
        controller.register(inc)
        controller.confirmUnlinkIssueForTesting = { _, _ in true }

        // 1. Start manual link to issue X and hold its network response.
        controller.link("https://github.com/xykong/flux-markdown/issues/\(issueNumber)", incident: id)
        XCTAssertTrue(waitUntil { heldFirstManualFetch != nil })

        // 2. H31-05 defers automatic discovery while manual verification is in flight; simulate a
        // concurrent disk merge associating issue X on the same report while the first manual fetch
        // remains suspended.
        controller.refresh(force: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(controller.state.reports.first(where: { $0.incident == id })?.issue,
                     "H31-05: Automatic discovery must defer while manual verification is pending")
        let peerIssue = FeedbackIssue(
            number: issueNumber,
            title: "Matched Issue",
            body: "Incident: \(id.uuidString)\nDetails",
            author: "reporter",
            createdAt: Date()
        )
        _ = try FeedbackFollowUpState.updateAtomically(at: stateFile) { disk in
            try disk.associate(incident: id, candidates: [peerIssue], manual: true, bodyAlreadyVerified: true, allowExcluded: false, compact: false)
        }
        controller.register(ErrorFeedback.capture(.general, stage: "h28-09-disk-merge"))
        XCTAssertTrue(waitUntil {
            controller.state.reports.first(where: { $0.incident == id })?.issue?.number == issueNumber
        })

        // 3. User confirms Unlink Issue while the first manual fetch is STILL pending!
        var unlinkSaved: Bool?
        controller.unlinkIssue(for: id, expectedIssueNumber: issueNumber) { ok in
            unlinkSaved = ok
        }
        XCTAssertTrue(waitUntil { unlinkSaved == true })
        XCTAssertNil(controller.state.reports.first(where: { $0.incident == id })?.issue)

        // 4. Now deliver the stale suspended manual fetch response -> MUST NOT relink issue X!
        heldFirstManualFetch?(200, singleIssueData)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let reportAfterStale = try XCTUnwrap(controller.state.reports.first(where: { $0.incident == id }))
        XCTAssertNil(reportAfterStale.issue, "H28-09: Stale manual link response must NEVER undo explicit Unlink Issue")
        XCTAssertTrue(reportAfterStale.effectiveExcludedIssueNumbers.contains(issueNumber),
                      "H28-09: Excluded issue number must remain preserved after stale manual link")

        // 5. A genuinely fresh manual link MUST still succeed!
        controller.link("https://github.com/xykong/flux-markdown/issues/\(issueNumber)", incident: id)
        XCTAssertTrue(waitUntil {
            controller.state.reports.first(where: { $0.incident == id })?.issue?.number == issueNumber
        }, "H28-09: Fresh explicit manual link after unlink must still succeed")
    }

    // MARK: - H28-10 (P2): Failed duplicate repair retains usable incoming snapshot on writer AND index failure

    @MainActor
    func testH28_10_FailedDuplicateRepairRetainsUsableIncomingSnapshotOnWriterAndIndexFailures() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h28-10-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 64

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let originalNotes = String(repeating: "H28_10_ORIGINAL_LARGE_REPORT_", count: 20)
        store.notes = originalNotes
        let expectedBody = store.fullReport

        let failURL = isolation.rootDirectory.appendingPathComponent("h28-10-fail.md")
        var firstDone = false
        store.saveReportAsync(to: failURL, writer: { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }) { _ in firstDone = true }
        XCTAssertTrue(waitUntil { firstDone && store.failedReportSaves.count == 1 })
        let rowID = try XCTUnwrap(store.failedReportSaves.first?.id)
        let originalSpillURL = try XCTUnwrap(store.failedReportSaves.first?.spilledSnapshotURL)
        XCTAssertTrue(store.failedReportSaves.first?.snapshot.isEmpty == true, "Row should be spilled out of RAM")

        // Delete the original spill file on disk.
        try FileManager.default.removeItem(at: originalSpillURL)

        // Subcase A: Duplicate failed save arrives while replacement WRITER fails -> incoming snapshot MUST stay usable!
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        var dupWriterFailDone = false
        store.saveReportAsync(to: failURL, writer: { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }) { _ in dupWriterFailDone = true }
        XCTAssertTrue(waitUntil { dupWriterFailDone })
        // Edit live report to prove recovery uses the frozen row, NOT the live draft!
        store.notes = "COMPLETELY_DIFFERENT_LIVE_NOTES"

        var copiedA: String?
        _ = store.copyFailedReportSnapshot(rowID, using: { txt in copiedA = txt; return true })
        XCTAssertTrue(waitUntil { copiedA != nil })
        XCTAssertEqual(copiedA, expectedBody,
                       "H28-10: Failed replacement writer must retain incoming snapshot for immediate copy")

        let retryDestA = isolation.rootDirectory.appendingPathComponent("h28-10-retry-a.md")
        var retriedTextA: String?
        var retryADone = false
        store.retrySaveFailedReportSnapshot(rowID, to: retryDestA, writer: { txt, _ in
            retriedTextA = txt
            // Throw so row stays for Subcase B or test independently below!
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }) { _ in retryADone = true }
        XCTAssertTrue(waitUntil { retryADone })
        XCTAssertEqual(retriedTextA, expectedBody,
                       "H28-10: Failed replacement writer must retain incoming snapshot for immediate retry")

        // Subcase B: Replacement WRITER succeeds, INDEX writer fails -> copy & retry read exact bytes!
        let storeB = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
        storeB.notes = originalNotes
        let expectedBodyB = storeB.fullReport
        var bFirstDone = false
        storeB.saveReportAsync(to: failURL, writer: { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }) { _ in bFirstDone = true }
        XCTAssertTrue(waitUntil { bFirstDone && storeB.failedReportSaves.count == 1 })
        let rowIDB = try XCTUnwrap(storeB.failedReportSaves.first?.id)
        let origSpillB = try XCTUnwrap(storeB.failedReportSaves.first?.spilledSnapshotURL)
        try FileManager.default.removeItem(at: origSpillB)

        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        var bDupDone = false
        storeB.saveReportAsync(to: failURL, writer: { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }) { _ in bDupDone = true }
        XCTAssertTrue(waitUntil { bDupDone })
        storeB.notes = "CHANGED_LIVE_NOTES_B"

        var copiedB: String?
        _ = storeB.copyFailedReportSnapshot(rowIDB, using: { txt in copiedB = txt; return true })
        XCTAssertTrue(waitUntil { copiedB != nil })
        XCTAssertEqual(copiedB, expectedBodyB,
                       "H28-10: Failed index write after duplicate repair must still serve exact original bytes")
    }

    // MARK: - H28-11 (P2): Choosing version A pairs A's sample with A's notes while honoring session opt-out

    @MainActor
    func testH28_11_SelectingEarlierVersionPairsMatchingNotesAndHonorsSessionDiagnosticsOptOut() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h28-11-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let inc = ErrorFeedback.capture(.general, stage: "h28-11")
        let id = inc.id
        // Version A has lower revision (3); Version B (loaded last by provisional probe) has higher revision (5).
        _ = try writeSpillFixture(
            in: spillDir,
            filename: "\(id.uuidString).draft-01-a.json",
            sampleText: "SAMPLE_TEXT_A",
            stateVersion: UUID(),
            includeDiagnostics: true,
            diagnosticsEditRevision: 3,
            diagnosticsContentRevision: 3,
            customDiagnostics: "DIAG_A",
            notes: "NOTES_FOR_VERSION_A",
            textEditRevision: 3
        )
        _ = try writeSpillFixture(
            in: spillDir,
            filename: "\(id.uuidString).draft-02-b.json",
            sampleText: "SAMPLE_TEXT_B",
            stateVersion: UUID(),
            includeDiagnostics: true,
            diagnosticsEditRevision: 5,
            diagnosticsContentRevision: 5,
            customDiagnostics: "DIAG_B",
            notes: "NOTES_FOR_VERSION_B",
            textEditRevision: 5
        )

        var handedOffDrafts: [IncidentDraft] = []
        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        win.reportHandler = { handedOffDrafts.append($0) }
        win.liveParentDraftProvider = { _ in nil }
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        // Provisional initial load picked the last file (B).
        XCTAssertEqual(win.sampleTextForTesting, "SAMPLE_TEXT_B")

        // Now explicitly choose Version A via Use Restored Copy!
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            choices.firstIndex(where: { $0.sampleText == "SAMPLE_TEXT_A" })
        }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && win.sampleTextForTesting == "SAMPLE_TEXT_A" })

        win.openPage()
        let handoff1 = try XCTUnwrap(handedOffDrafts.last)
        XCTAssertEqual(handoff1.materialContext?.sample, "SAMPLE_TEXT_A")
        XCTAssertEqual(handoff1.notes, "NOTES_FOR_VERSION_A",
                       "H28-11: Selecting version A must pair A's sample with A's notes, NOT provisional version B's notes")
        XCTAssertEqual(handoff1.customDiagnostics, "DIAG_A",
                       "H28-11: Selecting version A must also pair A's diagnostic content")

        // Now add an explicit current-session diagnostics opt-out, then choose B -> MUST NOT silently re-enable diagnostics!
        win.setIncludeDiagnosticsForTesting(false)
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            choices.firstIndex(where: { $0.sampleText == "SAMPLE_TEXT_B" })
        }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && win.sampleTextForTesting == "SAMPLE_TEXT_B" })

        win.openPage()
        let handoff2 = try XCTUnwrap(handedOffDrafts.last)
        XCTAssertEqual(handoff2.materialContext?.sample, "SAMPLE_TEXT_B")
        XCTAssertEqual(handoff2.notes, "NOTES_FOR_VERSION_B")
        XCTAssertFalse(handoff2.includeDiagnostics,
                       "H28-11: Explicit session diagnostics opt-out must NEVER be silently re-enabled by version selection")
    }

    // MARK: - H28-12 (P2): Successful Quick Look repair with unresolved final editor lookup retains editor baseline without rolling back extension

    func testH28_12_SuccessfulRepairWithUnavailableFinalLookupKeepsEditorBaselineAndRestoresOnlyTakeover() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h28-12-ledger.json")
        let lockURL = isolation.rootDirectory.appendingPathComponent("h28-12.lock")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = lockURL

        let fakeApp = isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        func runRepairWithNilFinalLookup() -> QuickLookRepairResult {
            var phase = "initial"
            var pluginkitEnabled = false
            return QuickLookRegistration.repair(
                appURL: fakeApp,
                captureEditors: { ["public.markdown": "com.example.Editor"] },
                currentEditorProvider: { _ in phase == "initial" ? "com.example.Editor" : nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: {
                    QuickLookRegistration.OrderPreferencesSnapshot(
                        displayOrder: .valid([QuickLookRegistration.identifier]),
                        userHasOrdered: .valid(true)
                    )
                },
                runner: { path, args in
                    if path.contains("lsregister") {
                        phase = "post-register"
                        return RegistrationCommandResult(status: 0, output: "")
                    }
                    if path.contains("pluginkit") && args.contains("-e") {
                        pluginkitEnabled = true
                        return RegistrationCommandResult(status: 0, output: "")
                    }
                    if path.contains("pluginkit") && args.contains("-m") {
                        let prefix = pluginkitEnabled ? "+" : "-"
                        return RegistrationCommandResult(status: 0, output: "\(prefix)    \(QuickLookRegistration.identifier)(1.0)\t\(fakeExt.path)\n")
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                },
                roleHandlersProvider: { _ in
                    phase == "initial"
                        ? QuickLookRegistration.EditorRoleHandlers(all: "com.example.Editor", viewer: "com.example.Editor", editor: "com.example.Editor")
                        : QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
                },
                setRoleHandlerProvider: { _, _, _ in noErr },
                verifyAmbiguousLSReadback: false
            )
        }

        // Case 1: Repair succeeds (0 errors, warning on unconfirmed editor), then on restart FluxMarkdown took over!
        let res1 = runRepairWithNilFinalLookup()
        XCTAssertTrue(res1.succeeded, "Quick Look repair itself succeeded with warning")
        XCTAssertEqual(res1.editorVerificationStatus, .unconfirmed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path),
                      "H28-12: Ledger MUST remain on disk with pending editor baseline when final role lookup was unavailable")

        var liveHandler = "com.xykong.Markdown"
        var restoredBundles: [String] = []
        var rollbackCommands: [String] = []
        let recon1 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { path, args in
                rollbackCommands.append(([path] + args).joined(separator: " "))
                return RegistrationCommandResult(status: 0, output: "")
            },
            currentEditorProvider: { _ in liveHandler },
            setEditorProvider: { _, bundleID in
                liveHandler = bundleID
                restoredBundles.append(bundleID)
                return noErr
            },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: liveHandler, viewer: liveHandler, editor: liveHandler)
            },
            setRoleHandlerProvider: { _, _, bundleID in
                liveHandler = bundleID
                restoredBundles.append(bundleID)
                return noErr
            }
        )
        XCTAssertTrue(recon1)
        XCTAssertTrue(restoredBundles.contains("com.example.Editor"),
                      "H28-12: Startup reconciliation must restore baseline when FluxMarkdown took over")
        XCTAssertTrue(rollbackCommands.isEmpty,
                      "H28-12: Startup reconciliation MUST NOT roll back successful Quick Look extension/order changes: \(rollbackCommands)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path),
                       "H28-12: Ledger should retire cleanly once editor restoration completes")

        // Case 2: Same repair, but on restart user independently selected a different third-party editor -> NO write!
        _ = runRepairWithNilFinalLookup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))
        var thirdPartyWrites: [String] = []
        let recon2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in "com.other.TextMate" },
            setEditorProvider: { _, b in thirdPartyWrites.append(b); return noErr },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: "com.other.TextMate", viewer: "com.other.TextMate", editor: "com.other.TextMate")
            },
            setRoleHandlerProvider: { _, _, b in thirdPartyWrites.append(b); return noErr }
        )
        XCTAssertTrue(recon2)
        XCTAssertTrue(thirdPartyWrites.isEmpty,
                      "H28-12: Independent third-party editor choice MUST be preserved without writes")
    }

    // MARK: - H28-13 (P3): Superseded URL open failure suppresses stale error while current open failure still presents

    @MainActor
    func testH28_13_SupersededURLOpenFailureSuppressesErrorWhileCurrentFailureStillPresents() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h28-13.md")
        try "# Doc H28-13\n".write(to: docURL, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: docURL)

        let encodedPath = try XCTUnwrap(docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let reqA = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(encodedPath)&line=10")!))
        let reqB = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(encodedPath)&line=42")!))

        var presentedFailures: [(ErrorIncident, String)] = []
        AppDelegate.presentOpenFailureForTesting = { inc, title in
            presentedFailures.append((inc, title))
        }

        let appDelegate = AppDelegate()
        var holdOpenA: ((NSDocument?, Bool, Error?) -> Void)?
        var supersededACalled = false
        appDelegate.handleDocumentOpenRequest(
            reqA,
            resolveCanonical: { url, cb in cb(.success((url, canon))) },
            openDocument: { _, cb in holdOpenA = cb },
            onSuperseded: { supersededACalled = true }
        )
        XCTAssertTrue(waitUntil { holdOpenA != nil })

        // Accept and complete newer request B for the same canonical path!
        var openBSucceeded = false
        appDelegate.handleDocumentOpenRequest(
            reqB,
            resolveCanonical: { url, cb in cb(.success((url, canon))) },
            openDocument: { _, cb in
                openBSucceeded = true
                cb(nil, false, nil)
            }
        )
        XCTAssertTrue(waitUntil { openBSucceeded })

        // Now fail the superseded open A -> MUST NOT present error and MUST NOT discard B's intent!
        holdOpenA?(nil, false, NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError))
        XCTAssertTrue(waitUntil { supersededACalled })
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(presentedFailures.isEmpty,
                      "H28-13: Superseded URL open failure MUST NOT present a stale error dialog")
        XCTAssertEqual(
            DocumentPositionStore.shared.peek(for: docURL, canonicalPath: canon, allowBlockingResolve: false)?.position,
            .line(42),
            "H28-13: Failing superseded request A must NOT discard request B's pending position"
        )

        // Positive control: a current request C that fails MUST still present its error!
        let reqC = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(encodedPath)&line=99")!))
        appDelegate.handleDocumentOpenRequest(
            reqC,
            resolveCanonical: { url, cb in cb(.success((url, canon))) },
            openDocument: { _, cb in cb(nil, false, NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError)) }
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { presentedFailures.count == 1 },
                      "H28-13: A current URL open that fails MUST still present its error")
    }
}
