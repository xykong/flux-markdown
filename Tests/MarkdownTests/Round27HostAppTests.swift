import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

/// Regression tests covering ALL 17 Round 27 Host App & CLI findings (`H27-01..H27-17`).
final class Round27HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round27-host")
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
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = nil
        DestinationPublicationQueue.shared.expectationCaptureTimeoutForTesting = nil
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

    @discardableResult
    private func writeSpillFixture(
        in dir: URL,
        filename: String,
        sampleText: String,
        stateVersion: UUID = UUID(),
        includeDiagnostics: Bool = true
    ) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "stateVersion": stateVersion.uuidString,
            "activeSnapshotID": UUID().uuidString,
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
        let url = dir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - H27-01 (P1): Single archive eviction never silently discards two reports after conflict restore

    @MainActor
    func testH27_01_ArchiveConflictRestoreOverflowNeverEvictsTwoReportsOnSingleDiscard() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var originalIDs: [UUID] = []
        var expectedNotesByID: [UUID: String] = [:]

        // Fill archive to capacity (10 archived drafts) + 1 active current draft (#11).
        for idx in 0..<10 {
            let note = "DRAFT_NOTE_\(idx)"
            store.notes = note
            let id = store.trackingIncident.id
            originalIDs.append(id)
            expectedNotesByID[id] = note
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        }
        let draft10Note = "DRAFT_NOTE_10"
        store.notes = draft10Note
        let draft10ID = store.trackingIncident.id
        originalIDs.append(draft10ID)
        expectedNotesByID[draft10ID] = draft10Note
        XCTAssertEqual(store.previousDrafts.count, 10)

        // Attach text-only disk reproduction material to the oldest draft (`originalIDs[0]`).
        let oldestID = originalIDs[0]
        let oldestSpillURL = try writeSpillFixture(in: spillDir, filename: "\(oldestID.uuidString).json", sampleText: "ORIGINAL_MATERIAL_V1")
        var seeded = false
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID, forceDiskScan: true) { _ in seeded = true }
        XCTAssertTrue(waitUntil(timeout: 3.0) { seeded })

        // Mutate the oldest draft's disk file right after export assembly and before cleanup!
        var mutatedOnce = false
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = { incID in
            guard incID == oldestID, !mutatedOnce else { return }
            mutatedOnce = true
            _ = try? self.writeSpillFixture(in: spillDir, filename: oldestSpillURL.lastPathComponent, sampleText: "MODIFIED_MATERIAL_V2")
        }

        let exportDest = isolation.rootDirectory.appendingPathComponent("oldest-export.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportDest }

        var saveDone = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { started in
            XCTAssertTrue(started)
            saveDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { saveDone && store.archivedMaterialCleanupFailures.contains(where: { $0.id == oldestID }) })
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = nil

        // Conflict restored `oldestID` into `previousDrafts`, giving 11 archived drafts (temporary overflow).
        XCTAssertEqual(store.previousDrafts.count, 11, "H27-01 setup: conflict restore must keep 11 archived drafts")
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == oldestID }))

        // Edit the 12th report and approve Discard Oldest Draft ONCE!
        let draft11Note = "DRAFT_NOTE_11"
        store.notes = draft11Note
        let draft11ID = store.trackingIncident.id
        expectedNotesByID[draft11ID] = draft11Note

        var approvedEvictedID: UUID?
        store.confirmOldestDraftEvictionForTesting = { oldest in
            approvedEvictedID = oldest.id
            return .discardOldest
        }
        var discardDone = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { started in
            XCTAssertTrue(started)
            discardDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { discardDone })
        let evicted = try XCTUnwrap(approvedEvictedID)

        // ONLY `evicted` may be removed; EVERY OTHER original draft (including draft 11) must survive!
        let expectedSurvivingIDs = Set(originalIDs + [draft11ID]).subtracting([evicted])
        let actualSurvivingIDs = Set(store.previousDrafts.map(\.id))
        XCTAssertEqual(actualSurvivingIDs, expectedSurvivingIDs,
                       "H27-01: Approving one discard with overflow must remove ONLY the single approved draft, never a second unapproved draft")
        for id in expectedSurvivingIDs {
            let restored = store.previousDrafts.first(where: { $0.id == id })
            XCTAssertEqual(restored?.notes, expectedNotesByID[id])
        }
    }

    // MARK: - H27-02 (P1): Retry Cleanup re-verifies survivor before unlinking duplicate & reopen revives sole copy

    @MainActor
    func testH27_02_RetryCleanupReverifiesSurvivorAndRevivesSoleCopyOnReopen() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-02-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let inc = ErrorFeedback.capture(.general, stage: "h27-02")
        let id = inc.id
        let fileA = try writeSpillFixture(in: spillDir, filename: "\(id.uuidString).json", sampleText: "IDENTICAL_SOLE_PAYLOAD")
        let fileB = try writeSpillFixture(in: spillDir, filename: "\(id.uuidString).draft-dup.json", sampleText: "IDENTICAL_SOLE_PAYLOAD")

        // Fail initial deletion of duplicate B so B lands in pendingSiblingCleanupDebtByIncident with survivor A.
        let removeLock = NSLock()
        var failRemoveB = true
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            if url.lastPathComponent == fileB.lastPathComponent, removeLock.withLock({ failRemoveB }) {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            try FileManager.default.removeItem(at: url)
        }
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }

        let win1 = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win1)
        XCTAssertTrue(waitUntil(timeout: 4.0) { win1.hasCompletedInitialSpillProbeForTesting })
        win1.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { !FeedbackMaterialWindow.pendingSiblingCleanupItems(for: id).isEmpty })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))

        // Close window cleanly via windowShouldClose (A still verifies on disk -> .alreadyPreserved),
        // then allow deletions and externally delete A!
        win1.window?.isReleasedWhenClosed = false
        _ = win1.windowShouldClose(try XCTUnwrap(win1.window))
        XCTAssertTrue(waitUntil(timeout: 4.0) { win1.isClosedForTesting })
        removeLock.withLock { failRemoveB = false }
        try FileManager.default.removeItem(at: fileA)

        // Subcase A: Direct Retry Cleanup MUST recheck A, refuse to delete B, and return B to protected inventory!
        var retryCleanedAll: Bool?
        FeedbackMaterialWindow.retryPendingSiblingCleanup(for: id) { ok in retryCleanedAll = ok }
        XCTAssertTrue(waitUntil(timeout: 4.0) { retryCleanedAll != nil })
        XCTAssertEqual(retryCleanedAll, false, "H27-02: Retry Cleanup must NOT delete B when survivor A is gone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path),
                      "H27-02: Last remaining copy B must survive Retry Cleanup when survivor A disappeared")
        XCTAssertTrue(FeedbackMaterialWindow.pendingSiblingCleanupItems(for: id).isEmpty,
                      "H27-02: B must be removed from cleanup debt after returning to protected restore inventory")

        // Subcase B: Re-seed cleanup debt pointing at missing survivor A, then reopen in same session -> B must restore!
        FeedbackMaterialWindow.clearPreservedStatesForTesting()
        try? FileManager.default.removeItem(at: fileB)
        let fileA2 = try writeSpillFixture(in: spillDir, filename: "\(id.uuidString).json", sampleText: "IDENTICAL_SOLE_PAYLOAD_2")
        let fileB2 = try writeSpillFixture(in: spillDir, filename: "\(id.uuidString).draft-dup2.json", sampleText: "IDENTICAL_SOLE_PAYLOAD_2")
        removeLock.withLock { failRemoveB = true }
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            if url.lastPathComponent == fileB2.lastPathComponent, removeLock.withLock({ failRemoveB }) {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            try FileManager.default.removeItem(at: url)
        }
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        XCTAssertTrue(waitUntil(timeout: 4.0) { win2.hasCompletedInitialSpillProbeForTesting })
        win2.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { !FeedbackMaterialWindow.pendingSiblingCleanupItems(for: id).isEmpty })
        win2.window?.isReleasedWhenClosed = false
        _ = win2.windowShouldClose(try XCTUnwrap(win2.window))
        XCTAssertTrue(waitUntil(timeout: 4.0) { win2.isClosedForTesting })
        removeLock.withLock { failRemoveB = false }
        try FileManager.default.removeItem(at: fileA2)

        // Reopen window -> initial probe must NOT skip B2 and must restore B2's exact text!
        let win3 = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win3)
        XCTAssertTrue(waitUntil(timeout: 4.0) { win3.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(win3.sampleTextForTesting, "IDENTICAL_SOLE_PAYLOAD_2",
                       "H27-02: Reopening after survivor A disappeared must revive and restore B2 instead of skipping it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB2.path))
        win3.window?.isReleasedWhenClosed = false
        win3.window?.close()

        // Subcase C: With survivor A intact, Retry Cleanup deletes ONLY B and keeps A intact.
        FeedbackMaterialWindow.clearPreservedStatesForTesting()
        try? FileManager.default.removeItem(at: fileB2)
        let fileA3 = try writeSpillFixture(in: spillDir, filename: "\(id.uuidString).json", sampleText: "IDENTICAL_WITH_SURVIVOR")
        let fileB3 = try writeSpillFixture(in: spillDir, filename: "\(id.uuidString).draft-dup3.json", sampleText: "IDENTICAL_WITH_SURVIVOR")
        removeLock.withLock { failRemoveB = true }
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            if url.lastPathComponent == fileB3.lastPathComponent, removeLock.withLock({ failRemoveB }) {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            try FileManager.default.removeItem(at: url)
        }
        let win4 = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win4)
        XCTAssertTrue(waitUntil(timeout: 4.0) { win4.hasCompletedInitialSpillProbeForTesting })
        win4.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { !FeedbackMaterialWindow.pendingSiblingCleanupItems(for: id).isEmpty })
        removeLock.withLock { failRemoveB = false }
        var retryOK: Bool?
        FeedbackMaterialWindow.retryPendingSiblingCleanup(for: id) { ok in retryOK = ok }
        XCTAssertTrue(waitUntil(timeout: 4.0) { retryOK == true })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA3.path), "Survivor A must remain intact")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileB3.path), "Redundant duplicate B must be removed when survivor A verifies")
        win4.window?.isReleasedWhenClosed = false
        win4.window?.close()
    }

    // MARK: - H27-03 (P1): Failed first unlink + rollback rename preserves staged draft across reconciliation passes

    @MainActor
    func testH27_03_FailedDiscardUnlinkAndRollbackRenamePreservesDraftAcrossReconciliations() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-03-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incID = ErrorFeedback.capture(.general, stage: "h27-03").id
        let origName = "\(incID.uuidString).json"
        let origURL = try writeSpillFixture(in: spillDir, filename: origName, sampleText: "SOLE_DISK_VERSION_H27_03")
        let originalBytes = try Data(contentsOf: origURL)

        // Allow staging rename (.json -> .tmp), then fail BOTH unlink AND rollback rename (.tmp -> .json) as read-only FS!
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS))
        }
        FeedbackMaterialWindow.productionDiscardRenameForTesting = { src, dst, _ in
            if src.lastPathComponent.hasPrefix(".flux-discard-stage-") {
                return EROFS
            }
            return src.withUnsafeFileSystemRepresentation { s in
                guard let s else { return EINVAL }
                return dst.withUnsafeFileSystemRepresentation { d in
                    guard let d else { return EINVAL }
                    return Darwin.rename(s, d) == 0 ? 0 : errno
                }
            }
        }

        var discardResult: (Bool, Error?)?
        FeedbackMaterialWindow.discardArchivedMaterials(for: incID) { ok, err in
            discardResult = (ok, err)
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { discardResult != nil })
        XCTAssertEqual(discardResult?.0, false, "H27-03: Discard must report failure when first unlink fails")

        // Restore I/O and run reconciliation TWICE!
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = nil
        FeedbackMaterialWindow.productionDiscardRenameForTesting = nil

        var pass1 = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsAsync(in: spillDir) { pass1 = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { pass1 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: origURL.path),
                      "H27-03: First reconciliation pass must restore staged copy after failed discard")
        XCTAssertEqual(try Data(contentsOf: origURL), originalBytes)

        var pass2 = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsAsync(in: spillDir) { pass2 = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { pass2 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: origURL.path),
                      "H27-03: Second reconciliation pass must NEVER delete the restored draft")
        XCTAssertEqual(try Data(contentsOf: origURL), originalBytes)
    }

    // MARK: - H27-04 (P1): Lock timeout settles in-flight state, blocks quit, and allows subsequent retry

    @MainActor
    func testH27_04_LockTimeoutSettlesInFlightFlagAndBlocksCleanQuitUntilRetry() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-04-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1
        GeneralFeedbackDraftStore.failedSaveLockTimeoutForTesting = 0.08

        // Hold the real cross-process recovery index lock from an independent fd!
        let lockURL = spillDir.appendingPathComponent(".failed-saves-index.lock")
        let lockFD = lockURL.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { return -1 }
            return Darwin.open(p, O_CREAT | O_RDWR | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, 0o600)
        }
        XCTAssertGreaterThanOrEqual(lockFD, 0, "Must acquire real lock fd to simulate another instance")
        var lockClosed = false
        defer { if !lockClosed { Darwin.close(lockFD) } }

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "REPORT_ONE_LOCK_TIMEOUT_H27_04"
        let expectedOne = store.fullReport
        var save1Done = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail-1.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        ) { _ in save1Done = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { save1Done })

        let row1 = try XCTUnwrap(store.failedReportSaves.first)
        XCTAssertFalse(row1.isSpillWriteInFlight, "H27-04: Lock timeout must clear isSpillWriteInFlight so row 1 is never wedged")
        XCTAssertFalse(row1.snapshot.isEmpty, "H27-04: Snapshot must remain in RAM after lock timeout")
        XCTAssertTrue(store.hasPendingRecoveryPersistence, "H27-04: Unspilled row after lock timeout must block clean quit")

        // Release the lock and cause a second oversized failed report save!
        Darwin.close(lockFD)
        lockClosed = true

        store.startNewReport(preserveCurrent: false)
        store.notes = "REPORT_TWO_AFTER_LOCK_RELEASE_H27_04"
        let expectedTwo = store.fullReport
        var save2Done = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail-2.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        ) { _ in save2Done = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { save2Done })

        var waitOK: Bool?
        store.waitForPendingRecoveryPersistenceAsync(timeout: 4.0) { ok in waitOK = ok }
        XCTAssertTrue(waitUntil(timeout: 4.0) { waitOK != nil })
        XCTAssertEqual(waitOK, true, "H27-04: Releasing lock and spilling row 2 must also retry and commit row 1")
        XCTAssertFalse(store.hasPendingRecoveryPersistence)

        // Fresh store must recover BOTH reports!
        let fresh = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        fresh.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { reconDone })
        XCTAssertEqual(fresh.allFailedReportSaves.count, 2)
        var copiedTexts: Set<String> = []
        for entry in fresh.allFailedReportSaves {
            var done = false
            _ = fresh.copyFailedReportSnapshot(entry.id, using: { copiedTexts.insert($0); return true }) { ok in
                XCTAssertTrue(ok)
                done = true
            }
            XCTAssertTrue(waitUntil(timeout: 4.0) { done })
        }
        XCTAssertTrue(copiedTexts.contains(expectedOne), "Fresh store must recover report 1 after retry")
        XCTAssertTrue(copiedTexts.contains(expectedTwo), "Fresh store must recover report 2")
    }

    // MARK: - H27-05 (P1): Queued metadata update after failed first index write never hides unpublished spill

    @MainActor
    func testH27_05_LaterIndexWriteDoesNotHideUnpublishedSpillOrLoseOriginalBytes() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-05-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "UNPUBLISHED_SPILL_H27_05"
        let expected = store.fullReport

        let hookEntered = DispatchSemaphore(value: 0)
        let releaseHook = DispatchSemaphore(value: 0)
        let writeCountLock = NSLock()
        var indexWriteCalls = 0

        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = { _ in
            hookEntered.signal()
            _ = releaseHook.wait(timeout: .now() + 5.0)
        }
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { data, url in
            let callNum = writeCountLock.withLock {
                indexWriteCalls += 1
                return indexWriteCalls
            }
            if callNum == 1 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PrivateFileWriter.writeAtomic(data, to: url)
        }

        var saveSettled = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail-a.md"),
            writer: { _, _ in throw CocoaError(.fileWriteUnknown) }
        ) { _ in saveSettled = true }

        XCTAssertTrue(waitUntil(timeout: 4.0) { hookEntered.wait(timeout: .now()) == .success })
        let rowA = try XCTUnwrap(store.failedReportSaves.first)

        // Enqueue diagnostics toggle while first spill is paused before index publish!
        var toggleDone = false
        store.setFailedReportSaveIncludeDiagnostics(rowA.id, false) { toggleDone = true }

        // Release spill -> first index write fails once, queued toggle write runs and succeeds!
        releaseHook.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { saveSettled && toggleDone })

        var drainedOK: Bool?
        store.waitForPendingRecoveryPersistenceAsync(timeout: 4.0) { ok in drainedOK = ok }
        XCTAssertTrue(waitUntil(timeout: 4.0) { drainedOK != nil })

        // Clear hooks and run launch reconciliation on a fresh store -> original bytes MUST survive!
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil

        let fresh = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        fresh.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { reconDone })
        let restored = try XCTUnwrap(fresh.allFailedReportSaves.first,
                                     "H27-05: Launch reconciliation must NOT delete A as an orphan; A must survive durably")
        XCTAssertFalse(restored.includeFailureDiagnostics)
        var copied: String?
        _ = fresh.copyFailedReportSnapshot(restored.id, using: { copied = $0; return true }) { _ in }
        XCTAssertTrue(waitUntil(timeout: 4.0) { copied != nil })
        XCTAssertEqual(copied, expected)
    }

    // MARK: - H27-06 (P1): Metadata update during duplicate repair never rolls back repaired filename

    @MainActor
    func testH27_06_MetadataUpdateDuringDuplicateRepairPreservesRepairedFileAndNewConsent() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-06-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "REPAIR_ME_H27_06"
        let expected = store.fullReport

        var firstDone = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail-1.md"),
            writer: { _, _ in throw CocoaError(.fileWriteUnknown) }
        ) { _ in firstDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { firstDone })
        let row = try XCTUnwrap(store.failedReportSaves.first)
        let originalSpillURL = try XCTUnwrap(row.spilledSnapshotURL)
        let expectedDigest = row.snapshotDigestSHA256

        // Remove original spill file externally before identical second failure.
        try FileManager.default.removeItem(at: originalSpillURL)

        // Block duplicate verification right before index publish (after -g1.md replacement is written).
        let repairPaused = DispatchSemaphore(value: 0)
        let releaseRepair = DispatchSemaphore(value: 0)
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = { _ in
            repairPaused.signal()
            _ = releaseRepair.wait(timeout: .now() + 5.0)
        }

        var secondDone = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail-2.md"),
            writer: { _, _ in throw CocoaError(.fileWriteUnknown) }
        ) { _ in secondDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { repairPaused.wait(timeout: .now()) == .success })

        // Enqueue Include diagnostics = false while repair is in flight!
        var toggleDone = false
        store.setFailedReportSaveIncludeDiagnostics(row.id, false) { toggleDone = true }

        releaseRepair.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { secondDone && toggleDone })
        var drained = false
        store.waitForPendingRecoveryPersistenceAsync(timeout: 4.0) { _ in drained = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { drained })
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil

        // Reload TWICE on fresh stores: repaired file, digest, text, and consent=false MUST ALL survive!
        for reloadPass in 1...2 {
            let fresh = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
            var reconDone = false
            fresh.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
            XCTAssertTrue(waitUntil(timeout: 4.0) { reconDone })
            let restored = try XCTUnwrap(fresh.allFailedReportSaves.first,
                                         "H27-06 pass \(reloadPass): Repaired spill must survive reload")
            XCTAssertEqual(restored.snapshotDigestSHA256, expectedDigest)
            XCTAssertFalse(restored.includeFailureDiagnostics,
                           "H27-06 pass \(reloadPass): Toggled diagnostics consent must survive alongside repaired file")
            let restoredURL = try XCTUnwrap(restored.spilledSnapshotURL)
            XCTAssertNotEqual(restoredURL.lastPathComponent, originalSpillURL.lastPathComponent)
            XCTAssertTrue(FileManager.default.fileExists(atPath: restoredURL.path))
            var copied: String?
            _ = fresh.copyFailedReportSnapshot(restored.id, using: { copied = $0; return true }) { _ in }
            XCTAssertTrue(waitUntil(timeout: 4.0) { copied != nil })
            XCTAssertEqual(copied, expected)
        }
    }

    // MARK: - H27-07 (P2): Diagnostics opt-out during first spill survives relaunch

    @MainActor
    func testH27_07_DiagnosticsOptOutDuringFirstSpillSurvivesRelaunch() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-07-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "OPTOUT_FIRST_SPILL_H27_07"

        let paused = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = { _ in
            paused.signal()
            _ = release.wait(timeout: .now() + 5.0)
        }

        var saveSettled = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail-optout.md"),
            writer: { _, _ in throw CocoaError(.fileWriteUnknown) }
        ) { _ in saveSettled = true }

        XCTAssertTrue(waitUntil(timeout: 4.0) { paused.wait(timeout: .now()) == .success })
        let row = try XCTUnwrap(store.failedReportSaves.first)

        // Toggle OFF via production SwiftUI binding while initial spill publication is blocked!
        store.failedReportSaveDiagnosticsBinding(for: row.id).wrappedValue = false

        release.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { saveSettled })
        var drained = false
        store.waitForPendingRecoveryPersistenceAsync(timeout: 4.0) { ok in
            XCTAssertTrue(ok)
            drained = true
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { drained })
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil

        let fresh = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        fresh.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { reconDone })

        let restored = try XCTUnwrap(fresh.failedReportSaves.first)
        XCTAssertFalse(restored.includeFailureDiagnostics, "H27-07: Row consent must restore as false")
        XCTAssertFalse(restored.failureDraft.includeDiagnostics, "H27-07: IncidentDraft consent must restore as false")

        var reportedIncludeDiag: Bool?
        fresh.discardFailureReportHandlerForTesting = { draft, _ in
            reportedIncludeDiag = draft.includeDiagnostics
        }
        fresh.reportFailedReportSave(restored.id, review: false)
        XCTAssertEqual(reportedIncludeDiag, false, "H27-07: Report handler must see includeDiagnostics == false")
    }

    // MARK: - H27-08 (P2): Recovery rescan never revives a row dismissed while scan is in flight

    @MainActor
    func testH27_08_RecoveryRescanDoesNotReviveDismissedReportWithDeletedFile() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-08-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        // Seed two persisted failed saves A and B on disk.
        let seedStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        seedStore.notes = "PERSISTED_A_H27_08"
        var sA = false
        seedStore.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("a.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in sA = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { sA })
        let rowAID = try XCTUnwrap(seedStore.failedReportSaves.first?.id)
        let fileAURL = try XCTUnwrap(seedStore.failedReportSaves.first?.spilledSnapshotURL)

        seedStore.startNewReport(preserveCurrent: false)
        seedStore.notes = "PERSISTED_B_H27_08"
        let expectedB = seedStore.fullReport
        var sB = false
        seedStore.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("b.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in sB = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { sB })
        let rowBID = try XCTUnwrap(seedStore.failedReportSaves.first(where: { $0.id != rowAID })?.id)
        let fileBURL = try XCTUnwrap(seedStore.failedReportSaves.first(where: { $0.id != rowAID })?.spilledSnapshotURL)

        // Fresh store sees A readable and B temporarily unreadable on initial launch.
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            if url.lastPathComponent == fileBURL.lastPathComponent {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try Data(contentsOf: url)
        }
        var initRecon = false
        store.reconcilePersistedFailedSavesOnLaunch { initRecon = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { initRecon })
        XCTAssertTrue(store.hasIncompleteFailedSaveInventory)
        XCTAssertEqual(store.allFailedReportSaves.map(\.id), [rowAID])

        // Start retry rescan: validate A first, then block when reading B!
        let reachedB = DispatchSemaphore(value: 0)
        let releaseB = DispatchSemaphore(value: 0)
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            if url.lastPathComponent == fileBURL.lastPathComponent {
                reachedB.signal()
                _ = releaseB.wait(timeout: .now() + 5.0)
            }
            return try Data(contentsOf: url)
        }

        var retryScanDone = false
        store.reconcilePersistedFailedSavesOnLaunch { retryScanDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { reachedB.wait(timeout: .now()) == .success })

        // Dismiss A while retry scan is blocked reading B!
        var dismissDone = false
        store.dismissFailedReportSave(rowAID) { dismissDone = true }

        releaseB.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { retryScanDone && dismissDone })
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil

        XCTAssertFalse(store.failedReportSaves.contains(where: { $0.id == rowAID }), "H27-08: Dismissed A must not revive in failedReportSaves")
        XCTAssertFalse(store.overflowFailedReportSaves.contains(where: { $0.id == rowAID }), "H27-08: Dismissed A must not revive in overflow")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileAURL.path), "H27-08: Dismissed A file must be removed from disk")

        // Recovered B must remain present and copyable!
        XCTAssertTrue(store.allFailedReportSaves.contains(where: { $0.id == rowBID }))
        var copiedB: String?
        _ = store.copyFailedReportSnapshot(rowBID, using: { copiedB = $0; return true }) { _ in }
        XCTAssertTrue(waitUntil(timeout: 4.0) { copiedB != nil })
        XCTAssertEqual(copiedB, expectedB)
    }

    // MARK: - H27-09 (P2): Unresolved staging reports incomplete inventory and refuses discard success

    @MainActor
    func testH27_09_UnresolvedStagingReportsIncompleteInventoryAndBlocksDiscardSuccess() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-09-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let inc = ErrorFeedback.capture(.general, stage: "h27-09")
        let id = inc.id
        let origName = "\(id.uuidString).json"
        let stagedName = ".flux-discard-stage-\(UUID().uuidString).tmp"
        _ = try writeSpillFixture(in: spillDir, filename: stagedName, sampleText: "HIDDEN_STAGED_PAYLOAD_H27_09")
        let txJSON: [String: Any] = [
            "version": 1,
            "transactionID": UUID().uuidString,
            "incidentID": id.uuidString,
            "ownerPID": Int(getpid()),
            "committed": false,
            "entries": [
                ["originalFilename": origName, "stagedFilename": stagedName],
            ],
        ]
        let txURL = spillDir.appendingPathComponent(".flux-discard-tx-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: txJSON, options: [.sortedKeys]).write(to: txURL, options: .atomic)

        // Force restore rename to fail so staged file stays hidden while directory stays readable.
        FeedbackMaterialWindow.productionDiscardRenameForTesting = { _, _, _ in EIO }

        // 1. Initial probe must report incomplete inventory (NOT empty!).
        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil(timeout: 4.0) { win.hasCompletedInitialSpillProbeForTesting })
        XCTAssertTrue(win.hasUncertainSpillInventoryForTesting, "H27-09: Initial probe must flag incomplete inventory when staging cannot restore")
        XCTAssertTrue(win.hasProtectedUnreadableSpillForTesting)
        XCTAssertTrue(FeedbackMaterialWindow.hasUserEditedMaterials(for: id))

        // 2. Retry probe must ALSO report incomplete inventory!
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { !win.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(win.hasUncertainSpillInventoryForTesting, "H27-09: Retry probe must keep incomplete inventory flagged")

        // 3. Close window (discarding unsaved empty window state), then verify Discard fails while unresolved staged files remain!
        win.window?.isReleasedWhenClosed = false
        win.window?.close()
        FeedbackMaterialWindow.clearPreservedStatesForTesting()
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.productionDiscardRenameForTesting = { _, _, _ in EIO }

        var discardOK: Bool?
        FeedbackMaterialWindow.discardArchivedMaterials(for: id) { ok, _ in discardOK = ok }
        XCTAssertTrue(waitUntil(timeout: 4.0) { discardOK != nil })
        XCTAssertEqual(discardOK, false, "H27-09: Discard must fail when prior staged draft cannot be reconciled")

        // 4. Release fault and verify opening/probing restores the exact single staged copy!
        FeedbackMaterialWindow.productionDiscardRenameForTesting = nil
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        XCTAssertTrue(waitUntil(timeout: 4.0) { win2.hasCompletedInitialSpillProbeForTesting })
        XCTAssertFalse(win2.hasUncertainSpillInventoryForTesting)
        XCTAssertEqual(win2.sampleTextForTesting, "HIDDEN_STAGED_PAYLOAD_H27_09")
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillDir.appendingPathComponent(origName).path))
        win2.window?.isReleasedWhenClosed = false
        win2.window?.close()
    }

    // MARK: - H27-10 (P2): Failed revision check in Keep Both in-place fallback never triggers false confirmation

    @MainActor
    func testH27_10_FailedInPlaceRevisionCheckNeverProducesFalseKeepBothConfirmation() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-10-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08

        let inc = ErrorFeedback.capture(.general, stage: "h27-10")
        let id = inc.id
        let primaryName = "\(id.uuidString).json"
        let primaryURL = try writeSpillFixture(in: spillDir, filename: primaryName, sampleText: String(repeating: "A", count: 800))
        let originalBytes = try Data(contentsOf: primaryURL)

        // Set total quota tight enough that writing a fresh exclusive file alongside primary exceeds quota,
        // forcing Keep Both into the in-place replacement path!
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = originalBytes.count + 450

        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil(timeout: 4.0) { win.hasCompletedInitialSpillProbeForTesting })

        win.setSourceTextForTesting(String(repeating: "B", count: 50))
        win.forceSpillConflictForTesting()
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }

        var announcements: [String] = []
        FeedbackMaterialWindow.accessibilityNotificationObserverForTesting = { _, _, info in
            if let text = info?[.announcement] as? String {
                announcements.append(text)
            }
        }

        // Let the initial Darwin.lstat read capture predecessor rev, then make the final in-place
        // `PrivateFileWriter.lstatRevision(at: target)` return nil so `abortInPlaceCommit` runs,
        // and delay main-queue delivery until AFTER the Keep Both watchdog fires!
        let reachedPostAbort = DispatchSemaphore(value: 0)
        let releaseMainDelivery = DispatchSemaphore(value: 0)
        defer { releaseMainDelivery.signal() }
        PrivateFileWriter.lstatRevisionProviderForTesting = { url in
            if url.lastPathComponent == primaryName {
                return nil
            }
            var st = stat()
            let rc = url.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return -1 }
                return Darwin.lstat(p, &st)
            }
            return rc == 0 ? BoundedFileReader.FileRevisionSnapshot(st) : nil
        }
        FeedbackMaterialWindow.beforeKeepBothMainDeliveryHookForTesting = {
            reachedPostAbort.signal()
            _ = releaseMainDelivery.wait(timeout: .now() + 5.0)
        }

        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { reachedPostAbort.wait(timeout: .now()) == .success },
                      "Worker must execute in-place revision check and abort arbiter before main delivery")
        // Wait for the Keep Both watchdog to fire while main-queue delivery is STILL paused!
        XCTAssertTrue(waitUntil(timeout: 4.0) { !win.isSpillSaveInFlightForTesting })
        releaseMainDelivery.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(try Data(contentsOf: primaryURL), originalBytes, "Original file must remain untouched")
        XCTAssertTrue(win.hadSpillSaveFailureBeforeManualRescueForTesting,
                      "H27-10: Failed revision check must NOT report durable Keep Both commit")
        XCTAssertTrue(announcements.isEmpty,
                      "H27-10: Failed revision check must NEVER emit a Keep Both success announcement")
        XCTAssertNotNil(FeedbackMaterialWindow.capturePendingSpillSaveBatchID(),
                        "H27-10: Failed Keep Both must keep quit warning active")
        win.window?.isReleasedWhenClosed = false
        win.window?.close()
    }

    // MARK: - H27-11 (P2): Parent discard during stalled close check does not trap later quits

    @MainActor
    func testH27_11_DiscardDuringStalledCloseCheckLeavesNoPendingBatchAfterRetry() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h27-11-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 5.0

        let inc = ErrorFeedback.capture(.general, stage: "h27-11")
        let id = inc.id
        let fileURL = try writeSpillFixture(in: spillDir, filename: "\(id.uuidString).json", sampleText: "DISK_BACKED_H27_11")

        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil(timeout: 4.0) { win.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(win.sampleTextForTesting, "DISK_BACKED_H27_11")

        // Block close verification reader on the current serial worker queue!
        let verifyEntered = DispatchSemaphore(value: 0)
        let releaseVerify = DispatchSemaphore(value: 0)
        defer { releaseVerify.signal() }
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            verifyEntered.signal()
            _ = releaseVerify.wait(timeout: .now() + 10.0)
            return try Data(contentsOf: url)
        }

        // Trigger close on the unchanged disk-backed window -> starts verification read and blocks!
        let hostWin = try XCTUnwrap(win.window)
        let shouldClose = win.windowShouldClose(hostWin)
        XCTAssertFalse(shouldClose, "Unchanged disk-backed close should defer for verification")
        XCTAssertTrue(waitUntil(timeout: 4.0) { verifyEntered.wait(timeout: .now()) == .success })
        XCTAssertNotNil(FeedbackMaterialWindow.capturePendingSpillSaveBatchID())

        // While verification reader is STILL stuck, invoke parent discard (queued behind it -> stalled!).
        var firstDiscardOK: Bool?
        let stalledWorkerID = FeedbackMaterialWindow.discardArchivedMaterials(for: id) { ok, _ in
            firstDiscardOK = ok
        }
        // Simulate parent discard timeout unwind + queue rotation!
        FeedbackMaterialWindow.unwindStalledDiscard(for: id, workerID: stalledWorkerID)
        XCTAssertNotNil(FeedbackMaterialWindow.capturePendingSpillSaveBatchID(),
                        "Timed-out discard should still keep pending batch until retried")

        // Retry discard on the fresh working queue with default filesystem I/O (while old reader STILL stays blocked!).
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        var retryDiscardOK: Bool?
        FeedbackMaterialWindow.discardArchivedMaterials(for: id) { ok, _ in
            retryDiscardOK = ok
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { retryDiscardOK == true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertNil(FeedbackMaterialWindow.capturePendingSpillSaveBatchID(),
                     "H27-11: Successful retry discard must leave ZERO pending quit batches even while old close verification read stays blocked")

        // Now release the late stalled verification reader -> must NEVER recreate a failure!
        releaseVerify.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertNil(FeedbackMaterialWindow.capturePendingSpillSaveBatchID(),
                     "H27-11: Late close verification callback must NOT recreate a quit warning after discard")
        _ = firstDiscardOK
    }

    // MARK: - H27-12 (P2): Local links clear older Find and full-screen placement while newer handoffs win

    @MainActor
    func testH27_12_LocalLinkClearsOlderFindAndPlacementAndNewerHandoffWins() throws {
        let originURL = isolation.rootDirectory.appendingPathComponent("origin.md")
        let targetURL = isolation.rootDirectory.appendingPathComponent("target.md")
        try "[go](target.md#section-two)\n".write(to: originURL, atomically: true, encoding: .utf8)
        try "# Section One\n\n## Section Two\n".write(to: targetURL, atomically: true, encoding: .utf8)
        let targetCanon = DocumentOpenSupport.canonicalPhysicalPath(for: targetURL)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        openedWindows.append(window)

        let appDelegate = AppDelegate()
        let desiredFrame = CGRect(x: 220, y: 180, width: 700, height: 520)
        let screen = SearchWindowPlacement.Screen(id: 1, visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let placement = SearchWindowPlacement(frame: desiredFrame, displayID: 1)
        let searchURL = try XCTUnwrap(DocumentOpenRequest.searchURL(for: targetURL, placement: placement))
        let searchReq = try XCTUnwrap(DocumentOpenRequest(url: searchURL))

        var handoffOpened = false
        appDelegate.handleDocumentOpenRequest(
            searchReq,
            resolveCanonical: { url, cb in cb(.success((url, targetCanon))) },
            openDocument: { _, cb in handoffOpened = true; cb(nil, false, nil) }
        )
        XCTAssertTrue(waitUntil(timeout: 4.0) { handoffOpened })
        XCTAssertNotNil(DocumentPositionStore.searchRequests.peek(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false))
        XCTAssertNotNil(DocumentWindowPlacementStore.shared.peekEntry(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false))

        // Defer placement while window is full screen.
        let deferred = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: targetURL,
            canonicalPath: targetCanon,
            fullScreenContextProvider: { _ in true },
            multiTabContextProvider: { _ in false },
            screensProvider: { [screen] }
        )
        XCTAssertNil(deferred)

        // 2. Follow a normal local heading link to `target.md#section-two` from another mounted window!
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(DocumentOpenSupport.canonicalPhysicalPath(for: originURL))
        coord.bindForTesting(webView: webView, fileURL: originURL, rendererReady: true)

        var linkOpenedURL: URL?
        coord.documentOpenerForTesting = { url, done in
            linkOpenedURL = url
            done(nil)
        }
        coord.handleLinkClickForTesting(href: "target.md#section-two")
        XCTAssertTrue(waitUntil(timeout: 4.0) { linkOpenedURL != nil })

        // Assert heading is queued, while earlier Find AND earlier placement were BOTH cleared!
        XCTAssertEqual(
            DocumentPositionStore.shared.peek(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false)?.position,
            .anchor("section-two")
        )
        XCTAssertNil(
            DocumentPositionStore.searchRequests.peek(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false),
            "H27-12: Local link must clear earlier pending Find request"
        )
        XCTAssertNil(
            DocumentWindowPlacementStore.shared.peekEntry(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false),
            "H27-12: Local link must clear earlier pending window placement"
        )

        // Exiting full screen must NOT apply the cleared earlier frame!
        let frameBeforeExit = window.frame
        let afterExit = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: targetURL,
            canonicalPath: targetCanon,
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in false },
            screensProvider: { [screen] }
        )
        XCTAssertNil(afterExit, "H27-12: Cleared earlier frame must not apply after exiting full screen")
        XCTAssertEqual(window.frame, frameBeforeExit)

        // 3. A still-newer URL handoff MUST win!
        var newerOpened = false
        appDelegate.handleDocumentOpenRequest(
            searchReq,
            resolveCanonical: { url, cb in cb(.success((url, targetCanon))) },
            openDocument: { _, cb in newerOpened = true; cb(nil, false, nil) }
        )
        XCTAssertTrue(waitUntil(timeout: 4.0) { newerOpened })
        XCTAssertNotNil(
            DocumentPositionStore.searchRequests.peek(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false),
            "H27-12: Newer handoff after local link must win"
        )
    }

    // MARK: - H27-13 (P2): View Source renders in-memory without blocking on stalled path resolver or spawning 3rd worker

    @MainActor
    func testH27_13_ViewSourceRendersBeforePathGateReleasesWithoutSpawningThirdResolver() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("stalled-volume.md")
        let markdownText = "# In-Memory Source Text\nHello H27-13"
        try markdownText.write(to: docURL, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(nil)
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        coord.renderTimeoutForTesting = 0.08

        let gate = DispatchSemaphore(value: 0)
        let enteredLock = NSLock()
        var resolverCallCount = 0
        defer {
            for _ in 0..<4 { gate.signal() }
        }
        coord.canonicalPathResolverForTesting = { url in
            enteredLock.withLock { resolverCallCount += 1 }
            _ = gate.wait(timeout: .now() + 5.0)
            return url.standardizedFileURL.path
        }

        var renderedScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { script, completion in
            renderedScripts.append(script)
            completion(.success(["status": "completed"]))
        }

        // Saturate both preview analysis slots in the gated canonical path resolver!
        coord.render(
            webView: webView,
            content: markdownText,
            fileURL: docURL,
            viewMode: .preview,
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
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            enteredLock.withLock { resolverCallCount } >= 1
                && webView.subviews.contains(where: { ($0 as? IncidentNotice)?.failureKind == .renderer })
        })
        for n in webView.subviews.compactMap({ $0 as? IncidentNotice }) { n.removeFromSuperview() }

        coord.render(
            webView: webView,
            content: markdownText + "\n",
            fileURL: docURL,
            viewMode: .preview,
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
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            enteredLock.withLock { resolverCallCount } >= 2
                && webView.subviews.contains(where: { ($0 as? IncidentNotice)?.failureKind == .renderer })
        })
        XCTAssertEqual(enteredLock.withLock { resolverCallCount }, 2, "Both preview slots must be saturated in path resolver")
        for n in webView.subviews.compactMap({ $0 as? IncidentNotice }) { n.removeFromSuperview() }

        // Now choose View Source BEFORE releasing the gate!
        coord.render(
            webView: webView,
            content: markdownText,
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
        XCTAssertTrue(waitUntil(timeout: 4.0) { !renderedScripts.isEmpty },
                      "H27-13: View Source must render in-memory text immediately before stalled path gate releases")
        XCTAssertEqual(enteredLock.withLock { resolverCallCount }, 2,
                       "H27-13: View Source must NOT spawn a 3rd blocked path resolver while slots are saturated")
    }

    // MARK: - H27-14 (P2): Failed Quick Look repair preserves unverified editor baseline for startup reconciliation

    func testH27_14_FailedRepairWithNilFinalLookupsKeepsPendingBaselineAndRestoresOnlyTakeover() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h27-14-ledger.json")
        let lockURL = isolation.rootDirectory.appendingPathComponent("h27-14.lock")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = lockURL

        let fakeApp = isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        var phase = "initial"
        let repairResult = QuickLookRegistration.repair(
            appURL: fakeApp,
            captureEditors: { ["public.markdown": "com.example.Editor"] },
            currentEditorProvider: { _ in phase == "initial" ? "com.example.Editor" : nil },
            setEditorProvider: { _, _ in noErr },
            runner: { path, args in
                if path.contains("lsregister") {
                    phase = "post-register"
                    return RegistrationCommandResult(status: 1, output: "lsregister failed")
                }
                if path.contains("pluginkit") && args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: "+    com.xykong.Markdown.Preview(1.0)\t\(fakeExt.path)\n")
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

        XCTAssertFalse(repairResult.succeeded, "Simulated lsregister failure must fail repair")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path),
                      "H27-14: Pending baseline ledger MUST survive when post-registration lookups return nil")

        // Case A: On startup, Launch Services now reports FluxMarkdown takeover -> restore original editor!
        var liveHandler = "com.xykong.Markdown"
        var startupRestored: [String] = []
        let reconTakeover = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in liveHandler },
            setEditorProvider: { _, bundleID in
                liveHandler = bundleID
                startupRestored.append(bundleID)
                return noErr
            },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: liveHandler, viewer: liveHandler, editor: liveHandler)
            },
            setRoleHandlerProvider: { _, _, bundleID in
                liveHandler = bundleID
                startupRestored.append(bundleID)
                return noErr
            }
        )
        XCTAssertTrue(reconTakeover)
        XCTAssertTrue(startupRestored.contains("com.example.Editor"),
                      "H27-14: Startup reconciliation must restore original third-party editor when FluxMarkdown took over")

        // Case B: Re-run failed repair with nil lookups, then on startup user picked another third-party editor -> preserve it!
        phase = "initial"
        _ = QuickLookRegistration.repair(
            appURL: fakeApp,
            captureEditors: { ["public.markdown": "com.example.Editor"] },
            currentEditorProvider: { _ in phase == "initial" ? "com.example.Editor" : nil },
            setEditorProvider: { _, _ in noErr },
            runner: { path, args in
                if path.contains("lsregister") {
                    phase = "post-register"
                    return RegistrationCommandResult(status: 1, output: "lsregister failed")
                }
                if path.contains("pluginkit") && args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: "+    com.xykong.Markdown.Preview(1.0)\t\(fakeExt.path)\n")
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
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))

        var startupRestoredThirdParty: [String] = []
        _ = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in "com.other.Notes" },
            setEditorProvider: { _, bundleID in startupRestoredThirdParty.append(bundleID); return noErr },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: "com.other.Notes", viewer: "com.other.Notes", editor: "com.other.Notes")
            },
            setRoleHandlerProvider: { _, _, bundleID in startupRestoredThirdParty.append(bundleID); return noErr }
        )
        XCTAssertTrue(startupRestoredThirdParty.isEmpty,
                      "H27-14: Startup reconciliation must preserve a new third-party editor selection")
    }

    // MARK: - H27-15 (P2): Quick Look CLI rejects bundle identifiers ending in LF, CRLF, or Unicode line separators

    func testH27_15_QuickLookCLIRejectsBundleIDsWithTrailingLineTerminators() throws {
        XCTAssertTrue(QuickLookRegistration.isValidBundleIdentifier("com.example.Editor"))
        XCTAssertTrue(QuickLookRegistration.validEditorState(["public.markdown": "com.example.Editor"]))

        let fakeApp = isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        let malformedVariants = [
            "com.example.Editor\n",
            "com.example.Editor\r\n",
            "com.example.Editor\u{2028}",
            "com.example.Editor\u{2029}",
        ]
        var runnerInvocations = 0
        for bad in malformedVariants {
            XCTAssertFalse(QuickLookRegistration.isValidBundleIdentifier(bad),
                           "H27-15: Must reject malformed bundle identifier \(bad.debugDescription)")
            let json = "{\"public.markdown\":\"\(bad.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029"))\"}"
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
            XCTAssertFalse(QuickLookRegistration.validEditorState(decoded),
                           "H27-15: CLI validator must reject decoded JSON value \(bad.debugDescription)")
            let res = QuickLookRegistration.repair(
                appURL: fakeApp,
                explicitEditors: decoded,
                runner: { _, _ in
                    runnerInvocations += 1
                    return RegistrationCommandResult(status: 0, output: "")
                }
            )
            XCTAssertFalse(res.succeeded)
            XCTAssertTrue(res.errors.contains("invalid-app-or-editor-state"))
        }
        XCTAssertEqual(runnerInvocations, 0, "H27-15: Repair runner must NOT execute for malformed bundle IDs")
    }

    // MARK: - H27-16 (P3): Superseded Find waits and position jumps never report failure

    @MainActor
    func testH27_16_SupersededFindWaitAndPositionJumpReportZeroFailureNotices() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("superseded.md")
        try "# Top\n".write(to: docURL, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: docURL)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        let appDelegate = AppDelegate()
        let encodedPath = try XCTUnwrap(docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let plainReq = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(encodedPath)")!))

        // Subcase A: Hold Find overlay wait, accept plain URL, finish old wait with false and with error!
        for completionOutcome in [Result<Any, Error>.success(false), .failure(NSError(domain: "WKErrorDomain", code: 4))] {
            let reqID = DocumentPositionStore.searchRequests.set(.search, for: docURL, canonicalPath: canon)
            var finishOldWait: ((Result<Any, Error>) -> Void)?
            coord.attemptPendingSearch(
                in: webView,
                for: docURL,
                requestID: reqID,
                canonicalPath: canon,
                evaluator: { _, cb in cb(false, nil) },
                waitEvaluator: { _, cb in finishOldWait = cb }
            )
            XCTAssertNotNil(finishOldWait)

            var plainOpened = false
            appDelegate.handleDocumentOpenRequest(
                plainReq,
                resolveCanonical: { url, cb in cb(.success((url, canon))) },
                openDocument: { _, cb in plainOpened = true; cb(nil, true, nil) }
            )
            XCTAssertTrue(waitUntil(timeout: 4.0) { plainOpened })

            finishOldWait?(completionOutcome)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let notices = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .search }
            XCTAssertTrue(notices.isEmpty, "H27-16: Superseded Find wait must NOT attach a .search failure notice")
        }

        // Subcase B: Hold missing-heading position jump, accept plain URL, finish old jump with false and with error!
        for navOutcome in [Result<Any, Error>.success(false), .failure(NSError(domain: "WKErrorDomain", code: 5))] {
            let posID = DocumentPositionStore.shared.set(.anchor("missing-heading"), for: docURL, canonicalPath: canon)
            var finishOldNav: ((Result<Any, Error>) -> Void)?
            coord.positionNavigatorForTesting = { _, cb in finishOldNav = cb }
            coord.navigateToExplicitPosition(.anchor("missing-heading"), in: webView, for: docURL, canonicalPath: canon, pendingID: posID)
            XCTAssertNotNil(finishOldNav)

            var plainOpened = false
            appDelegate.handleDocumentOpenRequest(
                plainReq,
                resolveCanonical: { url, cb in cb(.success((url, canon))) },
                openDocument: { _, cb in plainOpened = true; cb(nil, true, nil) }
            )
            XCTAssertTrue(waitUntil(timeout: 4.0) { plainOpened })

            finishOldNav?(navOutcome)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let notices = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .search }
            XCTAssertTrue(notices.isEmpty, "H27-16: Superseded position jump must NOT attach a .search failure notice")
        }
    }

    // MARK: - H27-17 (P3): Opening a reply after relaunch retires its delivered notification while keeping other unread

    @MainActor
    func testH27_17_OpeningReplyAfterRelaunchRetiresDeliveredOwnerAndLeavesOtherUnread() throws {
        let stateFile = isolation.rootDirectory.appendingPathComponent("h27-17-followup.json")
        let suiteName = "com.xykong.flux-markdown.test.h27-17.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "feedback.followReplies")

        let inc = ErrorFeedback.capture(.general, stage: "h27-17").id
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let issue = FeedbackIssue(number: 77, title: "Test issue", body: "", author: "reporter", createdAt: baseDate)
        let replyA = FeedbackReply(id: 1001, author: "maintainer", body: "Reply A", createdAt: baseDate.addingTimeInterval(60))
        let replyB = FeedbackReply(id: 1002, author: "maintainer", body: "Reply B", createdAt: baseDate.addingTimeInterval(120))

        func seedTwoUnreadWithOwnerB() throws -> (itemA: FeedbackUnreadReply, itemB: FeedbackUnreadReply) {
            defaults.removeObject(forKey: "feedback.notifiedReplies")
            defaults.removeObject(forKey: "feedback.activeNotificationOwners")

            var state = FeedbackFollowUpState()
            state.register(incident: inc, date: baseDate)
            try state.associate(incident: inc, candidates: [issue], manual: true)
            state.merge(number: 77, replies: [replyA], compact: false)
            try state.save(to: stateFile)

            let s1 = FeedbackFollowUpController(file: stateFile, openURL: { _ in true }, defaults: defaults)
            s1.notificationAdder = { _, cb in cb(nil) }
            s1.notifyNewReplies()
            XCTAssertTrue(waitUntil(timeout: 3.0) {
                (defaults.dictionary(forKey: "feedback.activeNotificationOwners") as? [String: String])?["77"] == "77:1001"
            })

            state.merge(number: 77, replies: [replyA, replyB], compact: false)
            try state.save(to: stateFile)

            let s1b = FeedbackFollowUpController(file: stateFile, openURL: { _ in true }, defaults: defaults)
            s1b.notificationAdder = { _, cb in cb(nil) }
            s1b.notifyNewReplies()
            XCTAssertTrue(waitUntil(timeout: 3.0) {
                (defaults.dictionary(forKey: "feedback.activeNotificationOwners") as? [String: String])?["77"] == "77:1002"
            })
            let itemA = try XCTUnwrap(s1b.state.unread.first(where: { $0.reply.id == 1001 }))
            let itemB = try XCTUnwrap(s1b.state.unread.first(where: { $0.reply.id == 1002 }))
            return (itemA, itemB)
        }

        // Case 1: Relaunch and open B -> B's `"issue-77"` notification IS retired, while A stays unread!
        let (itemA1, itemB1) = try seedTwoUnreadWithOwnerB()
        var retiredCase1: [String] = []
        let relaunched1 = FeedbackFollowUpController(file: stateFile, openURL: { _ in true }, defaults: defaults)
        relaunched1.notificationRemover = { ids in retiredCase1.append(contentsOf: ids) }
        XCTAssertTrue(relaunched1.open(itemB1))
        XCTAssertTrue(retiredCase1.contains("issue-77"),
                      "H27-17: Opening B after relaunch must retire B's delivered issue-77 notification")
        XCTAssertEqual(relaunched1.state.unread.map(\.id), [itemA1.id],
                       "H27-17: Opening B must leave A unread")

        // Case 2: Relaunch (even via live delivered-notification fallback without persisted defaults!)
        // and open A first -> B's notification MUST stay intact; then open B -> retires!
        let (itemA2, itemB2) = try seedTwoUnreadWithOwnerB()
        defaults.removeObject(forKey: "feedback.activeNotificationOwners")
        var retiredCase2: [String] = []
        let relaunched2 = FeedbackFollowUpController(file: stateFile, openURL: { _ in true }, defaults: defaults)
        relaunched2.deliveredNotificationOwnersProviderForTesting = { [77: itemB2.id] }
        relaunched2.reconcileSystemNotificationOwners()
        relaunched2.notificationRemover = { ids in retiredCase2.append(contentsOf: ids) }

        XCTAssertTrue(relaunched2.open(itemA2))
        XCTAssertTrue(retiredCase2.isEmpty,
                      "H27-17: Opening A first while B owns the notification must leave B's notification intact")
        XCTAssertEqual(relaunched2.state.unread.map(\.id), [itemB2.id])

        XCTAssertTrue(relaunched2.open(itemB2))
        XCTAssertTrue(retiredCase2.contains("issue-77"),
                      "H27-17: Opening B afterwards must retire issue-77 notification")
    }
}
