import AppKit
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 37 Wave R37-3 (Host App & CLI: H-01..H-20).
final class Round37HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r37-host")
        resetHooks()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: AppDelegate.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        resetHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetHooks() {
        MainActor.assumeIsolated {
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
            FeedbackMaterialWindow.spillFileWriterForTesting = nil
            FeedbackMaterialWindow.spillFileRemoverForTesting = nil
            FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
            FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
            FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
            FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
            FeedbackMaterialWindow.materialExportSupplementTimeoutForTesting = nil
            FeedbackMaterialWindow.maxConcurrentMaterialReadSlotsForTesting = nil
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
            FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = nil
            FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = nil
            GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            GeneralFeedbackDraftStore.shared.reset()
            GeneralFeedbackDraftStore.shared.openMaterialsWindowHandlerForTesting = nil
            GeneralFeedbackDraftStore.shared.confirmOldestDraftEvictionForTesting = nil
            GeneralFeedbackDraftStore.shared.saveArchivedDraftDestinationProviderForTesting = nil
            GeneralFeedbackDraftStore.shared.recoveredDiagnosticsGeneratorForTesting = nil
            QuickLookRepairController.shared.repairRunnerForTesting = nil
            QuickLookRepairController.shared.startupReconcilerForTesting = nil
            QuickLookRepairController.shared.startupReconcilerDetailedForTesting = nil
            FeedbackFollowUpController.defaultAttachmentScanTimeoutForTesting = nil
        }
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        DocumentOpenSupport.resolverForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.test.r37host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedPreferences() -> (AppearancePreference, SharedPreferenceStore, URL) {
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        let prefs = AppearancePreference(sharedStore: store, localStore: makeIsolatedDefaults(), migrateFromAppGroup: false)
        return (prefs, store, plistURL)
    }

    private func makePreservedState(
        sample: String = "",
        notes: String = "",
        textRev: UInt64 = 1,
        includeDiagnostics: Bool = true,
        diagRev: UInt64 = 1,
        explicitDiag: Bool = false,
        userEditedDiag: Bool = false,
        customDiag: String? = nil,
        diagContentRev: UInt64 = 0
    ) -> FeedbackMaterialWindow.PreservedMaterialState {
        FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: UUID(),
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(
                text: sample,
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "sample.md",
                resources: []
            ),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: includeDiagnostics,
            diagnosticsEditRevision: diagRev,
            diagnosticsContentRevision: diagContentRev,
            explicitDiagnosticsChoice: explicitDiag,
            userEditedDiagnostics: userEditedDiag,
            customDiagnostics: customDiag,
            notes: notes,
            textEditRevision: textRev
        )
    }

    // MARK: - H-01 (P1): Quit never evicts a draft it just saved via preservedStates redundancy under tight quota

    @MainActor
    func testH01_QuitDoesNotEvictFreshlySavedDraftViaPreservedStatesUnderTightQuota() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Non-evictable unrelated existing file consuming most of a scaled quota.
        let existingID = UUID()
        let existingState = makePreservedState(sample: String(repeating: "E", count: 24_000), notes: "EXISTING_FILE")
        let existingData = try JSONEncoder().encode(existingState)
        try existingData.write(to: spillDir.appendingPathComponent("\(existingID.uuidString).json"))

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        // Archived notes-only report B (~6 KB encoded).
        store.notes = String(repeating: "B", count: 6_000)
        let idB = store.trackingIncident.id
        store.startNewReport(preserveCurrent: true)

        // Current report A with a closed small sample cached in `preservedStates` (~6 KB encoded).
        store.notes = "NOTES_A_H01"
        let idA = store.trackingIncident.id
        let matA = FeedbackMaterialWindow(store.makeMaterialDraft())
        XCTAssertTrue(waitUntil { matA.isSaveEnabledForTesting })
        matA.setSourceTextForTesting(String(repeating: "A", count: 6_000))
        matA.window?.isReleasedWhenClosed = false
        matA.close()
        XCTAssertTrue(FeedbackMaterialWindow.hasClosedPreservedState(for: idA))

        // Scale total spill quota so EXISTING + A fits, OR EXISTING + B fits, but EXISTING + A + B does NOT fit!
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = existingData.count + 9_000

        let (batchID, _) = store.persistUnsavedDraftsOnTerminationWithHandledIDs()
        XCTAssertNotNil(batchID)
        var batchSucceeded: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 5.0) { ok in
            batchSucceeded = ok
        }
        XCTAssertTrue(waitUntil { batchSucceeded != nil })

        // Aggregate durable set cannot fit -> quit batch MUST fail honestly AND keep A's saved file intact!
        XCTAssertEqual(batchSucceeded, false, "H-01: Termination batch must fail when aggregate durable outputs exceed quota")
        let files = try FileManager.default.contentsOfDirectory(atPath: spillDir.path)
        XCTAssertTrue(files.contains { $0.contains(existingID.uuidString) }, "H-01: Existing file must stay intact")
        XCTAssertTrue(files.contains { $0.contains(idA.uuidString) }, "H-01: Freshly saved report A must NEVER be evicted during quit")
        XCTAssertFalse(files.contains { $0.contains(idB.uuidString) }, "H-01: Report B must fail quota rather than deleting A")
    }

    // MARK: - H-02 (P1): Missing scan revision marks scan incomplete and blocks Discard of replacement draft

    @MainActor
    func testH02_MissingScanRevisionMarksIncompleteAndBlocksDiscardOfSameNameReplacement() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h02-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let filename = "\(incidentID.uuidString).json"
        let fileURL = spillDir.appendingPathComponent(filename)
        try JSONEncoder().encode(makePreservedState(notes: "OLD_VERSION_H02")).write(to: fileURL)

        // Simulate `lstat` failing during scan by pointing `spillDirectoryEnumeratorForTesting` at
        // a nonexistent path bearing the same filename!
        let missingMirrorURL = spillDir.appendingPathComponent("ephemeral-missing-dir", isDirectory: true)
            .appendingPathComponent(filename)
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            [(url: missingMirrorURL, mtime: Date(), size: 128)]
        }

        var scanResult: FeedbackMaterialWindow.RecoveredSpillScanResult?
        FeedbackMaterialWindow.scanUnclaimedSpillDraftsDetailedAsync(excluding: []) { res in
            scanResult = res
        }
        XCTAssertTrue(waitUntil { scanResult != nil })
        let res = try XCTUnwrap(scanResult)
        XCTAssertEqual(res.status, .partialOrFailed, "H-02: Missing lstat revision must mark scan .partialOrFailed")
        let summary = try XCTUnwrap(res.summaries.first(where: { $0.incidentID == incidentID }))
        XCTAssertFalse(summary.hasCompleteFileRevisions, "H-02: Summary with missing file revision must report hasCompleteFileRevisions == false")

        // Feed the incomplete scan into store via real launch scan, then replace on disk with a newer draft!
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var storeScanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { storeScanDone = true }
        XCTAssertTrue(waitUntil { storeScanDone })
        XCTAssertEqual(store.recoveredUnsentDrafts.first(where: { $0.incidentID == incidentID })?.hasCompleteFileRevisions, false)

        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        let newerData = try JSONEncoder().encode(makePreservedState(notes: "NEWER_REPLACEMENT_H02", textRev: 9))
        try newerData.write(to: fileURL, options: .atomic)

        var discardDone = false
        store.discardRecoveredUnsentDraft(incidentID) { _ in discardDone = true }
        XCTAssertTrue(waitUntil { discardDone })

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path),
                      "H-02: Discard must NOT delete a same-name replacement when scan lacked per-file lstat revision")
        XCTAssertEqual(try Data(contentsOf: fileURL), newerData)
        XCTAssertEqual(store.recoveredDraftDiscardFailures[incidentID]?.requiresRescan, true)
    }

    // MARK: - H-03 (P1): Keep Both preserves parent opt-out made while disk files were unreadable (file + ZIP)

    @MainActor
    func testH03_KeepBothPreservesParentOptOutMadeDuringUnreadableProbeInMergedFileAndZIP() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h03-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let f1 = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        let f2 = spillDir.appendingPathComponent("\(incidentID.uuidString).new-draft.json")
        let s1 = makePreservedState(
            sample: "SAMPLE_ONE_H03",
            notes: "DISK_NOTES_1",
            textRev: 8,
            includeDiagnostics: true,
            diagRev: 10,
            explicitDiag: true,
            userEditedDiag: true,
            customDiag: "OLD_SECRET_DIAGNOSTICS_REV11",
            diagContentRev: 11
        )
        let s2 = makePreservedState(
            sample: "SAMPLE_TWO_H03",
            notes: "DISK_NOTES_2",
            textRev: 9,
            includeDiagnostics: true,
            diagRev: 5,
            explicitDiag: true
        )
        try JSONEncoder().encode(s1).write(to: f1)
        try JSONEncoder().encode(s2).write(to: f2)

        // Initially make both files unreadable so initial probe fails before decoding revisions 10 & 11.
        var allowReads = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if !allowReads {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            return try Data(contentsOf: url)
        }

        let parentStore = GeneralFeedbackDraftStore.shared
        parentStore.reset()
        var scanned = false
        parentStore.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanned = true }
        XCTAssertTrue(waitUntil { scanned })

        var openedWin: FeedbackMaterialWindow?
        parentStore.openMaterialsWindowHandlerForTesting = { matDraft in
            let w = FeedbackMaterialWindow(matDraft)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            openedWin = w
        }
        ErrorFeedback.liveGeneralDraftSnapshotProvider = { id in
            guard parentStore.trackingIncident.id == id else { return nil }
            return parentStore.makeMaterialDraft()
        }

        XCTAssertTrue(parentStore.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let win = try XCTUnwrap(openedWin)
        defer { win.window?.isReleasedWhenClosed = false; win.close() }
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })

        // Before either file decodes, turn OFF diagnostics in the parent report at fresh revision 1!
        parentStore.includeDiagnostics = false
        XCTAssertFalse(parentStore.includeDiagnostics)
        XCTAssertFalse(win.draft.includeDiagnostics)

        // Now make both disk files readable, retry, and choose Keep Both!
        allowReads = true
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            !win.isSpillRestoreInFlightForTesting && !win.isSpillSaveInFlightForTesting && !win.hasSpillConflictForTesting && !win.hasProtectedUnreadableSpillForTesting
        })

        // 1. Live materials window, parent store, AND persisted combined disk file MUST keep opt-out (`false`)!
        XCTAssertFalse(win.draft.includeDiagnostics, "H-03: Keep Both must keep live parent opt-out over old disk rev 10")
        XCTAssertFalse(parentStore.includeDiagnostics, "H-03: Parent store must remain opted out after Keep Both")
        var reloaded: FeedbackMaterialWindow.PreservedMaterialState?
        var readDone = false
        FeedbackMaterialWindow.readRecoveredDraftStateAsync(for: incidentID) { st in
            reloaded = st
            readDone = true
        }
        XCTAssertTrue(waitUntil { readDone })
        XCTAssertEqual(reloaded?.includeDiagnostics, false, "H-03: Persisted merged file must store opt-out")

        // 2. Save Reproduction ZIP MUST NOT include OLD_SECRET_DIAGNOSTICS_REV11 in diagnostics.txt!
        var capturedDiagString: String?
        win.zipPreparerForTesting = { src, mode, diag, id, url, res, prov, fmt, scope, off, unk, _ in
            capturedDiagString = diag
            return try FeedbackReproduction.prepare(
                source: src, mode: mode, diagnostics: diag, incident: id,
                originalURL: url, resources: res, provenance: prov,
                sourceFormat: fmt, windowScope: scope, startLineOffset: off, startLineUnknown: unk
            )
        }
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = { _ in .alertSecondButtonReturn }
        win.triggerSaveZIPForTesting()
        XCTAssertTrue(waitUntil { capturedDiagString != nil })
        XCTAssertEqual(capturedDiagString, "", "H-03: Save Reproduction ZIP must pass empty diagnostics when opted out")
    }

    // MARK: - H-04 (P2): Cancelled quit remembers verified standalone backing and reuses/replaces it cleanly

    @MainActor
    func testH04_CancelledQuitReusesVerifiedBackingOnSecondQuitWithoutDuplicateConflict() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h04-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "NOTES_FIRST_QUIT_H04"
        let id = store.trackingIncident.id

        // First quit saves notes-only report cleanly (then another subsystem cancels quit).
        let batch1 = store.persistUnsavedDraftsOnTermination()
        XCTAssertNotNil(batch1)
        var ok1: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batch1, timeout: 4.0) { ok1 = $0 }
        XCTAssertTrue(waitUntil { ok1 != nil })
        XCTAssertEqual(ok1, true)
        let filesAfterQuit1 = try FileManager.default.contentsOfDirectory(atPath: spillDir.path)
            .filter { $0.contains(id.uuidString) }
        XCTAssertEqual(filesAfterQuit1.count, 1)

        // Second quit with UNCHANGED notes -> R40 F-03 revalidates backing on disk under `.spill.lock`
        // and reuses intact backing with ZERO redundant write and ZERO duplicate files!
        let quit2WriteLock = NSLock()
        var quit2Writes = 0
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            quit2WriteLock.withLock { quit2Writes += 1 }
            try data.write(to: url, options: .atomic)
        }
        let batch2 = store.persistUnsavedDraftsOnTermination()
        if let batch2 {
            var ok2: Bool?
            FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batch2, timeout: 4.0) { ok2 = $0 }
            XCTAssertTrue(waitUntil { ok2 != nil })
            XCTAssertEqual(ok2, true)
        }
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        XCTAssertEqual(quit2WriteLock.withLock { quit2Writes }, 0,
                       "H-04: Unchanged notes after completed first quit should require no redundant write when backing is intact")
        let filesAfterQuit2 = try FileManager.default.contentsOfDirectory(atPath: spillDir.path)
            .filter { $0.contains(id.uuidString) }
        XCTAssertEqual(filesAfterQuit2, filesAfterQuit1, "H-04: Unchanged second quit must not spawn duplicate spill files")

        // Edit notes and run a THIRD quit -> conditionally replaces the single verified file (still 1 file on disk!).
        store.notes = "NOTES_EDITED_BEFORE_THIRD_QUIT_H04"
        let batch3 = store.persistUnsavedDraftsOnTermination()
        XCTAssertNotNil(batch3)
        var ok3: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batch3, timeout: 4.0) { ok3 = $0 }
        XCTAssertTrue(waitUntil { ok3 != nil })
        XCTAssertEqual(ok3, true)
        let filesAfterQuit3 = try FileManager.default.contentsOfDirectory(atPath: spillDir.path)
            .filter { $0.contains(id.uuidString) }
        XCTAssertEqual(filesAfterQuit3.count, 1, "H-04: Edited subsequent quit must replace verified backing cleanly without stale siblings")

        var recovered: FeedbackMaterialWindow.PreservedMaterialState?
        var done = false
        FeedbackMaterialWindow.readRecoveredDraftStateAsync(for: id) { st in
            recovered = st
            done = true
        }
        XCTAssertTrue(waitUntil { done })
        XCTAssertEqual(recovered?.notes, "NOTES_EDITED_BEFORE_THIRD_QUIT_H04")
    }

    // MARK: - H-05 (P2): Keep Both delivers resolved notes & diagnostics choice back to parent store

    @MainActor
    func testH05_KeepBothPropagatesRecoveredNotesAndDiagnosticsChoiceToParentStore() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h05-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let s1 = makePreservedState(sample: "S1_H05", notes: "RECOVERED_NOTES_V1", textRev: 3, includeDiagnostics: false, diagRev: 4, explicitDiag: true)
        let s2 = makePreservedState(sample: "S2_H05", notes: "RECOVERED_NOTES_V2_WINNING", textRev: 6, includeDiagnostics: false, diagRev: 5, explicitDiag: true)
        try JSONEncoder().encode(s1).write(to: spillDir.appendingPathComponent("\(incidentID.uuidString).json"))
        try JSONEncoder().encode(s2).write(to: spillDir.appendingPathComponent("\(incidentID.uuidString).new-draft.json"))

        let parentStore = GeneralFeedbackDraftStore.shared
        parentStore.reset()
        var scanDone = false
        parentStore.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone })

        var openedWin: FeedbackMaterialWindow?
        parentStore.openMaterialsWindowHandlerForTesting = { matDraft in
            let w = FeedbackMaterialWindow(matDraft)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            openedWin = w
        }
        XCTAssertTrue(parentStore.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let win = try XCTUnwrap(openedWin)
        defer { win.window?.isReleasedWhenClosed = false; win.close() }
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasSpillConflictForTesting })

        // Before Keep Both, parent is still provisional/empty.
        XCTAssertEqual(parentStore.notes, "")
        XCTAssertTrue(parentStore.includeDiagnostics)

        // Choose Keep Both!
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            !win.isSpillRestoreInFlightForTesting && !win.isSpillSaveInFlightForTesting && !win.hasSpillConflictForTesting
        })

        XCTAssertEqual(parentStore.notes, "RECOVERED_NOTES_V2_WINNING",
                       "H-05: Keep Both must propagate recovered notes to the untouched parent store")
        XCTAssertFalse(parentStore.includeDiagnostics,
                       "H-05: Keep Both must propagate recovered diagnostics opt-out to the untouched parent store")
    }

    // MARK: - H-06 (P2): Switching reports mid-recovery hydrates the archived draft instead of dropping fields

    @MainActor
    func testH06_SwitchingBackToPreviousDraftMidRecoveryStillHydratesArchivedDraft() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h06-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let idB = UUID()
        let stateB = makePreservedState(
            sample: "SAMPLE_B_H06",
            notes: "RECOVERED_NOTES_B_H06",
            textRev: 4,
            includeDiagnostics: false,
            diagRev: 5,
            explicitDiag: true
        )
        try JSONEncoder().encode(stateB).write(to: spillDir.appendingPathComponent("\(idB.uuidString).json"))

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        store.notes = "ACTIVE_DRAFT_A_H06"
        let idA = store.trackingIncident.id

        var scanned = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanned = true }
        XCTAssertTrue(waitUntil { scanned })

        // Hold B's spill read until AFTER user switches back from B to A!
        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url.lastPathComponent.contains(idB.uuidString) {
                probeEntered.signal()
                _ = releaseProbe.wait(timeout: .now() + 5.0)
            }
            return try Data(contentsOf: url)
        }

        // Restore B (which archives A and starts async recovery for B), then switch back to A mid-probe!
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(idB, openMaterialsWindow: false))
        XCTAssertEqual(store.trackingIncident.id, idB)
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 3.0), .success)

        // Switch back to A -> archives B's blank placeholder while probe is still running.
        XCTAssertTrue(store.restorePreviousDraft(idA))
        XCTAssertEqual(store.trackingIncident.id, idA)
        XCTAssertEqual(store.notes, "ACTIVE_DRAFT_A_H06")

        // Release B's probe while A is active!
        releaseProbe.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            store.previousDrafts.first(where: { $0.id == idB })?.notes == "RECOVERED_NOTES_B_H06"
        }, "H-06: Completing recovery while A is active must update B's archived entry")

        // Switch back to B -> MUST have B's real notes AND diagnostics disabled!
        XCTAssertTrue(store.restorePreviousDraft(idB))
        XCTAssertEqual(store.trackingIncident.id, idB)
        XCTAssertEqual(store.notes, "RECOVERED_NOTES_B_H06")
        XCTAssertFalse(store.includeDiagnostics, "H-06: Restoring B again must retain recovered diagnostics opt-out")
    }

    // MARK: - H-07 (P2): Unrelated failed-save spill persists pending retirement tombstones

    @MainActor
    func testH07_UnrelatedFailedSaveSpillPersistsPendingRetirementTombstonePreventingResurrection() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h07-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 16

        let idA = UUID()
        let originA = UUID()
        let bodyA = "Incident: \(originA.uuidString)\nDismissed report A body H-07\n"
        let bytesA = Data(bodyA.utf8)
        let filenameA = "failed-save-\(idA.uuidString)-g1.md"
        try bytesA.write(to: spillDir.appendingPathComponent(filenameA))
        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": idA.uuidString,
                "originIncidentID": originA.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 1,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(bytesA),
                "snapshotByteSize": bytesA.count,
                "spilledFilename": filenameA,
                "storageGeneration": 1,
                "metadataRevision": 1,
                "defaultFilename": "report-a.md",
                "isArchivedOldestDraft": false,
                "needsMaterialReassembly": false,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: indexObj)
            .write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r1 = false
        store1.reconcilePersistedFailedSavesOnLaunch { r1 = true }
        XCTAssertTrue(waitUntil { r1 })
        XCTAssertEqual(store1.failedReportSaves.map(\.id), [idA])

        // Dismiss A while index write fails AND unlink fails -> file + in-memory retirement survive.
        var failIndexWrite = true
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { data, url in
            if failIndexWrite {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            try data.write(to: url, options: .atomic)
        }
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }
        var dismissed = false
        store1.dismissFailedReportSave(idA) { dismissed = true }
        XCTAssertTrue(waitUntil { dismissed })
        XCTAssertTrue(store1.failedReportSaves.isEmpty)

        // Now allow index writes and trigger an UNRELATED failed save B that spills to disk!
        failIndexWrite = false
        store1.notes = "UNRELATED_REPORT_B_H07"
        store1.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("h07-b.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        )
        XCTAssertTrue(waitUntil(timeout: 4.0) { store1.failedReportSaves.count == 1 })
        var drained = false
        store1.waitForPendingRecoveryPersistenceAsync(timeout: 4.0) { _ in drained = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { drained })

        // Relaunch with file A still on disk -> A MUST NOT resurrect!
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r2 = false
        store2.reconcilePersistedFailedSavesOnLaunch { r2 = true }
        XCTAssertTrue(waitUntil { r2 })
        XCTAssertFalse(store2.failedReportSaves.contains(where: { $0.id == idA }),
                       "H-07: Dismissed report A must retain its tombstone across an unrelated failed-save spill")
        XCTAssertEqual(store2.failedReportSaves.count, 1)
    }

    // MARK: - H-08 (P2): Second instance metadata publish respects disk retirement generation

    @MainActor
    func testH08_SecondInstanceMetadataPublishRespectsDiskRetirementGeneration() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h08-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let idA = UUID()
        let originA = UUID()
        let bodyA = "Incident: \(originA.uuidString)\nShared failed report A H-08\n"
        let bytesA = Data(bodyA.utf8)
        let filenameA = "failed-save-\(idA.uuidString)-g1.md"
        try bytesA.write(to: spillDir.appendingPathComponent(filenameA))
        let idB = UUID()
        let originB = UUID()
        let bodyB = "Incident: \(originB.uuidString)\nShared failed report B H-08\n"
        let bytesB = Data(bodyB.utf8)
        let filenameB = "failed-save-\(idB.uuidString)-g1.md"
        try bytesB.write(to: spillDir.appendingPathComponent(filenameB))

        let makeEntry: (UUID, UUID, Data, String) -> [String: Any] = { id, origin, data, fname in
            [
                "id": id.uuidString,
                "originIncidentID": origin.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 1,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(data),
                "snapshotByteSize": data.count,
                "spilledFilename": fname,
                "storageGeneration": 1,
                "metadataRevision": 1,
                "defaultFilename": "report.md",
                "isArchivedOldestDraft": false,
                "needsMaterialReassembly": false,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false
            ]
        }
        let idxData = try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "entries": [makeEntry(idA, originA, bytesA, filenameA), makeEntry(idB, originB, bytesB, filenameB)]
        ])
        try idxData.write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        // Two instances both load A and B.
        let instance1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let instance2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r1 = false, r2 = false
        instance1.reconcilePersistedFailedSavesOnLaunch { r1 = true }
        instance2.reconcilePersistedFailedSavesOnLaunch { r2 = true }
        XCTAssertTrue(waitUntil { r1 && r2 })
        XCTAssertEqual(instance1.failedReportSaves.count, 2)
        XCTAssertEqual(instance2.failedReportSaves.count, 2)

        // Instance 1 dismisses A (tombstone written, unlink fails so file A remains on disk).
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }
        var d1 = false
        instance1.dismissFailedReportSave(idA) { d1 = true }
        XCTAssertTrue(waitUntil { d1 })

        // Instance 2 (still holding cached A) toggles failure diagnostics on B and publishes its snapshot!
        instance2.setFailedReportSaveIncludeDiagnostics(idB, false)
        var d2 = false
        instance2.waitForPendingRecoveryPersistenceAsync(timeout: 4.0) { _ in d2 = true }
        XCTAssertTrue(waitUntil { d2 })

        // Fresh launch MUST NOT resurrect A!
        let relaunched = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r3 = false
        relaunched.reconcilePersistedFailedSavesOnLaunch { r3 = true }
        XCTAssertTrue(waitUntil { r3 })
        XCTAssertFalse(relaunched.failedReportSaves.contains(where: { $0.id == idA }),
                       "H-08: Second instance snapshot publish must NEVER displace a disk retirement tombstone")
        XCTAssertEqual(relaunched.failedReportSaves.map(\.id), [idB])
    }

    // MARK: - H-09 (P2): Failed archive save after relaunch offers direct Restore Saved Materials without dismissing row

    @MainActor
    func testH09_FailedArchiveSaveAfterRelaunchOffersRestoreMaterialsAndKeepsRowIntact() throws {
        let failedDir = isolation.rootDirectory.appendingPathComponent("h09-failed", isDirectory: true)
        let matDir = isolation.rootDirectory.appendingPathComponent("h09-mat", isDirectory: true)
        try FileManager.default.createDirectory(at: failedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: matDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedDir
        FeedbackMaterialWindow.spillDirectoryForTesting = matDir

        let rowID = UUID()
        let originID = UUID()
        let body = "Incident: \(originID.uuidString)\nFrozen report text H-09\n"
        let bytes = Data(body.utf8)
        let fname = "failed-save-\(rowID.uuidString)-g1.md"
        try bytes.write(to: failedDir.appendingPathComponent(fname))
        try JSONEncoder().encode(makePreservedState(sample: "LINKED_MATERIAL_H09", notes: "LINKED_NOTES_H09", textRev: 5))
            .write(to: matDir.appendingPathComponent("\(originID.uuidString).json"))

        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": rowID.uuidString,
                "originIncidentID": originID.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 1,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(bytes),
                "snapshotByteSize": bytes.count,
                "spilledFilename": fname,
                "storageGeneration": 1,
                "metadataRevision": 1,
                "defaultFilename": "archived.md",
                "isArchivedOldestDraft": true,
                "needsMaterialReassembly": true,
                "unverifiableMaterialBaseline": true,
                "materialsDriftDetected": true,
                "materialReadFailed": false,
                "includeFailureDiagnostics": false,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: indexObj)
            .write(to: failedDir.appendingPathComponent("failed-saves-index.json"))

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r1 = false, r2 = false
        store.reconcilePersistedFailedSavesOnLaunch { r1 = true }
        XCTAssertTrue(waitUntil { r1 })
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { r2 = true }
        XCTAssertTrue(waitUntil { r2 })

        // Origin is hidden from general recovered list while failed-save row owns it,
        // so user restores linked materials directly from the failed-save row!
        XCTAssertEqual(store.failedReportSaves.map(\.id), [rowID])
        var openedWin: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { draft in
            let w = FeedbackMaterialWindow(draft)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            openedWin = w
        }
        XCTAssertTrue(store.restoreLinkedMaterialsForFailedReportSave(rowID, openMaterialsWindow: true))
        let win = try XCTUnwrap(openedWin)
        defer { win.window?.isReleasedWhenClosed = false; win.close() }
        XCTAssertEqual(win.draft.incident.id, originID, "H-09: Direct restore must open the linked spill materials")
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            win.hasCompletedInitialSpillProbeForTesting && win.editorTextForTesting == "LINKED_MATERIAL_H09"
        }, "H-09: Opened materials window must load the linked spill content from disk")
        XCTAssertEqual(win.draft.notes, "LINKED_NOTES_H09")
        XCTAssertEqual(store.failedReportSaves.map(\.id), [rowID],
                       "H-09: Restoring linked materials must keep the failed-save row intact")
    }

    // MARK: - H-10 (P2): Save Oldest Draft for notes-only recovered draft cleans up disk spill

    @MainActor
    func testH10_SaveOldestDraftForNotesOnlyRecoveredDraftCleansUpDiskSpill() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h10-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Persist a notes-only recovered draft on disk.
        let oldestID = UUID()
        let notesOnly = makePreservedState(sample: "", notes: "NOTES_ONLY_OLDEST_H10", textRev: 2, includeDiagnostics: false, diagRev: 2, explicitDiag: true)
        let spillURL = spillDir.appendingPathComponent("\(oldestID.uuidString).json")
        try JSONEncoder().encode(notesOnly).write(to: spillURL)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone })

        // Restore oldest notes-only draft (no materials window open), hydrate it, then archive it + 9 more drafts to hit 10-draft limit!
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(oldestID, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 3.0) { store.notes == "NOTES_ONLY_OLDEST_H10" })
        store.startNewReport(preserveCurrent: true)
        for i in 1..<GeneralFeedbackDraftStore.maxPreviousDraftCount {
            store.notes = "FILLER_DRAFT_\(i)"
            store.startNewReport(preserveCurrent: true)
        }
        store.notes = "CURRENT_NEW_DRAFT_H10"
        XCTAssertEqual(store.previousDrafts.count, GeneralFeedbackDraftStore.maxPreviousDraftCount)

        // Trigger 11th report with Save Oldest Draft!
        let exportURL = isolation.rootDirectory.appendingPathComponent("h10-exported-oldest.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL }
        var completed = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
            XCTAssertTrue(ok)
            completed = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { completed })
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
        XCTAssertTrue(waitUntil(timeout: 4.0) { !FileManager.default.fileExists(atPath: spillURL.path) },
                      "H-10: Saving and evicting a notes-only recovered draft must clean up its verified disk spill")
    }

    // MARK: - H-11 (P2): Discard mismatch sets requiresRescan and rescan refreshes inventory

    @MainActor
    func testH11_DiscardMismatchOffersRescanSavedMaterialsInsteadOfRepeatingStaleCheck() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h11-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let id = UUID()
        let fileURL = spillDir.appendingPathComponent("\(id.uuidString).json")
        try JSONEncoder().encode(makePreservedState(notes: "ORIGINAL_H11", textRev: 1)).write(to: fileURL)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scan1 = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scan1 = true }
        XCTAssertTrue(waitUntil { scan1 })
        XCTAssertNil(store.recoveredDraftsScanFailure)
        let revBefore = try XCTUnwrap(store.recoveredUnsentDrafts.first(where: { $0.incidentID == id })?.fileRevisions[fileURL.lastPathComponent])

        // Modify the file after scan (changing size/inode via atomic write).
        try JSONEncoder().encode(makePreservedState(notes: "CHANGED_AFTER_SCAN_H11_LONGER", textRev: 2))
            .write(to: fileURL, options: .atomic)

        var discardDone = false
        store.discardRecoveredUnsentDraft(id) { _ in discardDone = true }
        XCTAssertTrue(waitUntil { discardDone })

        let failure = try XCTUnwrap(store.recoveredDraftDiscardFailures[id])
        XCTAssertTrue(failure.requiresRescan, "H-11: Inventory mismatch must offer Rescan Saved Materials")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // Invoking rescan refreshes the cached revision and clears the stale discard error without deleting the file!
        var rescanDone = false
        store.rescanRecoveredUnsentDraftAfterDiscardFailure(id) { rescanDone = true }
        XCTAssertTrue(waitUntil { rescanDone })
        XCTAssertNil(store.recoveredDraftDiscardFailures[id])
        let revAfter = try XCTUnwrap(store.recoveredUnsentDrafts.first(where: { $0.incidentID == id })?.fileRevisions[fileURL.lastPathComponent])
        XCTAssertNotEqual(revBefore, revAfter, "H-11: Rescan must refresh the cached file revision")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path),
                      "H-11: Rescan must NOT auto-delete before the user confirms discard again")
    }

    // MARK: - H-12 (P2): Failed document read classifies off-main without blocking UI on DocumentOpenSupport

    @MainActor
    func testH12_DocumentReadFailureClassifiesOffMainWithoutBlockingUI() throws {
        let inc = ErrorIncident(kind: .general, source: .app, phase: .failed)
        let draft = IncidentDraft(inc)
        let win = FeedbackMaterialWindow(draft)
        defer { win.window?.isReleasedWhenClosed = false; win.close() }
        XCTAssertTrue(waitUntil { win.isSaveEnabledForTesting })

        let url = isolation.rootDirectory.appendingPathComponent("h12-doc.md")
        try "# H-12".write(to: url, atomically: true, encoding: .utf8)

        var readerOnMain: Bool?
        win.documentReaderForTesting = { _ in
            readerOnMain = Thread.isMainThread
            throw CocoaError(.fileReadUnknown)
        }
        win.beginChooseDocumentForTesting(url)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isChoosingDocumentForTesting && win.lastFailureIncidentForTesting != nil })
        XCTAssertEqual(readerOnMain, false, "H-12: Document read & error classification must run off the main thread")
        XCTAssertEqual(win.lastFailureIncidentForTesting?.stage, "material-read")
        XCTAssertNotNil(win.lastFailureIncidentForTesting?.reason)
    }

    // MARK: - H-13 (P2): Typing or switching mode cancels active document reads and withdraws queued waiters

    @MainActor
    func testH13_TextEditAndModeSwitchCancelActiveDocumentReadsAndWithdrawWaiters() throws {
        FeedbackMaterialWindow.maxConcurrentMaterialReadSlotsForTesting = 1

        let inc1 = ErrorIncident(kind: .general, source: .app, phase: .failed)
        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        defer { win1.window?.isReleasedWhenClosed = false; win1.close() }
        XCTAssertTrue(waitUntil { win1.isSaveEnabledForTesting })

        let inc2 = ErrorIncident(kind: .general, source: .app, phase: .failed)
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        defer { win2.window?.isReleasedWhenClosed = false; win2.close() }
        XCTAssertTrue(waitUntil { win2.isSaveEnabledForTesting })

        let doc1 = isolation.rootDirectory.appendingPathComponent("h13-1.md")
        let doc2 = isolation.rootDirectory.appendingPathComponent("h13-2.md")
        try "# Doc 1".write(to: doc1, atomically: true, encoding: .utf8)
        try "# Doc 2".write(to: doc2, atomically: true, encoding: .utf8)

        let started1 = DispatchSemaphore(value: 0)
        let release1 = DispatchSemaphore(value: 0)
        defer { release1.signal() }
        var sawCancel1 = false
        let cancelLock = NSLock()

        win1.documentReaderWithCancelForTesting = { _, isCancelled in
            started1.signal()
            _ = release1.wait(timeout: .now() + 5.0)
            let cancelled = isCancelled()
            cancelLock.withLock { sawCancel1 = cancelled }
            throw CancellationError()
        }
        var started2 = false
        win2.documentReaderWithCancelForTesting = { _, _ in
            cancelLock.withLock { started2 = true }
            return FeedbackReproduction.Snapshot(source: "# Doc 2")
        }

        // Start doc1 on win1 (occupies the single slot) and queue doc2 on win2!
        win1.beginChooseDocumentForTesting(doc1)
        XCTAssertEqual(started1.wait(timeout: .now() + 3.0), .success)
        win2.beginChooseDocumentForTesting(doc2)
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))

        // Typing in win1 MUST cancel win1's active worker flag; switching mode in win2 MUST withdraw win2's queued waiter!
        win1.setEditorTextForTesting("USER_TYPED_CANCELS_READ")
        win2.selectModeForTesting(0)

        // Release win1's worker and verify BOTH saw cancellation and win2's withdrawn waiter never ran!
        release1.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { cancelLock.withLock { sawCancel1 } },
                      "H-13: Editing text must cooperatively cancel the in-flight document read")
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        XCTAssertFalse(cancelLock.withLock { started2 },
                       "H-13: Mode switch must withdraw queued material-read waiter before slot grant")
    }

    // MARK: - H-14 (P2): Attachment scan reclaims workers after 4 recovered timeouts and coalesces at saturation

    @MainActor
    func testH14_AttachmentScanReclaimsWorkersAfterFourRecoveredTimeoutsAndCoalescesAtSaturation() throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h14-followup.json")
        let defaults = makeIsolatedDefaults()
        let lock = NSLock()
        var scanCalls = 0
        var semaphores: [DispatchSemaphore] = []
        var blockNext = false

        FeedbackFollowUpController.defaultAttachmentScanTimeoutForTesting = 0.08
        let controller = FeedbackFollowUpController(
            file: followUpFile,
            openURL: { _ in true },
            defaults: defaults,
            attachmentScanProvider: {
                let (sem, shouldBlock): (DispatchSemaphore?, Bool) = lock.withLock {
                    scanCalls += 1
                    if blockNext {
                        let s = DispatchSemaphore(value: 0)
                        semaphores.append(s)
                        return (s, true)
                    }
                    return (nil, false)
                }
                if shouldBlock, let sem {
                    _ = sem.wait(timeout: .now() + 5.0)
                }
                return FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: [], rootError: nil)
            }
        )
        controller.attachmentScanTimeoutForTesting = 0.08
        // Wait for init's initial non-blocking attachment scan to settle cleanly.
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            controller.activePhysicalAttachmentScanWorkerCountForTesting == 0 && !controller.isLoadingInitialAttachments
        })
        lock.withLock { blockNext = true }

        // 1. Run 4 timeouts and let each worker recover so capacity is fully reclaimed (activePhysical == 0).
        for _ in 0..<4 {
            var done = false
            controller.reloadAttachmentJobs(explicitRefresh: true) { done = true }
            XCTAssertTrue(waitUntil(timeout: 2.0) { done && lock.withLock { !semaphores.isEmpty } })
            let sems: [DispatchSemaphore] = lock.withLock {
                let copy = semaphores
                semaphores.removeAll()
                return copy
            }
            for s in sems { s.signal() }
            XCTAssertTrue(waitUntil(timeout: 2.0) { controller.activePhysicalAttachmentScanWorkerCountForTesting == 0 },
                          "H-14: Completed timed-out worker must reclaim its physical worker slot")
        }

        // 2. Now stall 4 workers simultaneously to saturate capacity, then fire 5 rapid retries!
        for expectedStalled in 1...4 {
            var done = false
            controller.reloadAttachmentJobs(explicitRefresh: true) { done = true }
            XCTAssertTrue(waitUntil(timeout: 2.0) { done && lock.withLock { semaphores.count >= expectedStalled } })
        }
        XCTAssertEqual(controller.activePhysicalAttachmentScanWorkerCountForTesting, 4)
        let callsAtSaturation = lock.withLock { scanCalls }

        // Retries at saturation MUST NOT enqueue 5 redundant scanner invocations!
        lock.withLock { blockNext = false }
        for _ in 0..<5 {
            var done = false
            controller.reloadAttachmentJobs(explicitRefresh: true) { done = true }
            XCTAssertTrue(waitUntil(timeout: 1.0) { done })
        }
        // Release all 4 stalled workers -> at most ONE coalesced fresh scan should run!
        let stuckSems: [DispatchSemaphore] = lock.withLock {
            let copy = semaphores
            semaphores.removeAll()
            return copy
        }
        for s in stuckSems { s.signal() }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            controller.activePhysicalAttachmentScanWorkerCountForTesting == 0 && lock.withLock { scanCalls } > callsAtSaturation
        })
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        let totalCalls = lock.withLock { scanCalls }
        XCTAssertEqual(totalCalls, callsAtSaturation + 1,
                       "H-14: Five retries at saturation must coalesce into a single fresh scan on recovery")
    }

    // MARK: - H-15 (P2): Reload refreshes canonical identity after parent symlink retargets

    @MainActor
    func testH15_ReloadAfterParentSymlinkRetargetRefreshesCanonicalIdentity() throws {
        let dirA = isolation.rootDirectory.appendingPathComponent("h15-dirA", isDirectory: true)
        let dirB = isolation.rootDirectory.appendingPathComponent("h15-dirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("notes.md")
        let fileB = dirB.appendingPathComponent("notes.md")
        try "# Doc A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let parentLink = isolation.rootDirectory.appendingPathComponent("h15-current")
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: dirA)
        let logicalURL = parentLink.appendingPathComponent("notes.md")

        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: logicalURL, rendererReady: true)
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(true)) }

        var activeCanonical = fileA.resolvingSymlinksInPath().path
        coord.canonicalPathResolverForTesting = { _ in activeCanonical }
        coord.setCanonicalFilePathForTesting(activeCanonical)

        var readContent = "# Doc A\n"
        var readRev = PrivateFileWriter.lstatRevision(at: fileA)
        coord.fileReadProviderForTesting = { _ in (readContent, readRev, false, false, nil) }

        // Retarget parent symlink from dirA -> dirB and reload the same logical URL!
        try FileManager.default.removeItem(at: parentLink)
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: dirB)
        activeCanonical = fileB.resolvingSymlinksInPath().path
        readContent = "# Doc B\n"
        readRev = PrivateFileWriter.lstatRevision(at: fileB)

        var reloadCompleted = false
        coord.triggerReloadFromDiskForTesting(url: logicalURL, force: true) { _ in
            reloadCompleted = true
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { reloadCompleted })
        XCTAssertNotEqual(coord.committedDOMCanonicalPathForTesting, fileA.resolvingSymlinksInPath().path,
                          "H-15: Reload after parent symlink retarget must clear stale canonical path A")
    }

    // MARK: - H-16 (P2): Position lookups share coalescer and clear waiters on teardown

    @MainActor
    func testH16_PositionLookupsUseCoalescerAndDropStaleRequestsOnTeardown() throws {
        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let urlA = isolation.rootDirectory.appendingPathComponent("h16-a.md")
        let urlB = isolation.rootDirectory.appendingPathComponent("h16-b.md")
        try "# A".write(to: urlA, atomically: true, encoding: .utf8)
        try "# B".write(to: urlB, atomically: true, encoding: .utf8)
        coord.bindForTesting(webView: webView, fileURL: urlA, rendererReady: true)

        // Seed a pending position request for unrelated document B so `hasPendingNavigation` is true!
        DocumentPositionStore.shared.set(.anchor("sec-1"), for: urlB)
        defer { _ = DocumentPositionStore.shared.consume(for: urlB) }

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let lock = NSLock()
        var resolverCalls = 0
        coord.canonicalPathResolverForTesting = { url in
            let first: Bool = lock.withLock {
                resolverCalls += 1
                return resolverCalls == 1
            }
            if first {
                entered.signal()
                _ = release.wait(timeout: .now() + 5.0)
            }
            return url.path
        }

        // Trigger 6 repeated position checks while canonical lookup is stalled!
        for _ in 0..<6 {
            coord.applyPendingPosition(in: webView, for: urlA)
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        XCTAssertLessThanOrEqual(coord.activeCanonicalLookupWorkerCountForTesting, 1)
        XCTAssertLessThanOrEqual(coord.retainedCanonicalLookupWaiterCountForTesting, 1,
                                 "H-16: Repeated stalled position lookups must coalesce to <= 1 waiter")

        coord.teardown(webView: webView)
        XCTAssertEqual(coord.retainedCanonicalLookupWaiterCountForTesting, 0,
                       "H-16: Teardown must remove all retained position canonical-lookup waiters")
        release.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        XCTAssertEqual(lock.withLock { resolverCalls }, 1,
                       "H-16: Stale coalesced position lookups must not execute after teardown")
    }

    // MARK: - H-17 (P2): Malformed v2 ledger without valid absolute expectedExtensionPath refuses rollback

    func testH17_MalformedV2LedgerWithoutValidExpectedExtensionPathRefusesRollback() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h17-malformed-v2.json")
        let otherExtPath = "/Users/example/OtherCopy/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"
        let malformedV2: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-malformed-v2",
            "transactionState": "active",
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": true,
            "pluginElectionRollbackState": "pending",
            "priorPluginElection": "disabled",
            "expectedExtensionPath": 12345 // non-string path!
        ]
        try JSONSerialization.data(withJSONObject: malformedV2).write(to: ledgerURL)

        var mutationCalls = 0
        let runner: QuickLookRegistration.Runner = { _, args in
            if args.contains("-e") { mutationCalls += 1 }
            return RegistrationCommandResult(status: 0, output: "+ com.xykong.Markdown.QuickLook(1.0)\t\(otherExtPath)\n")
        }

        let outcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            runner: runner,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) }
        )
        XCTAssertEqual(outcome, .unresolved,
                       "H-17: Malformed v2 ledger with non-string expectedExtensionPath must be rejected as unresolved")
        XCTAssertEqual(mutationCalls, 0,
                       "H-17: Malformed v2 ledger must NEVER issue pluginkit -e ignore against another copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))
    }

    // MARK: - H-18 (P2): Manual Keep Disabled Setting routes to startup reconciliation + CLI provides explicit path

    @MainActor
    func testH18_ManualKeepDisabledSettingRoutesToExplicitStartupReconciliationAndCLIGivesGuidance() throws {
        var repairCalls = 0
        var startupCalls: [Bool] = []
        var capturedRecovery: (() -> Void)?
        var capturedRecoveryTitle: String?

        ErrorFeedback.alertPresenterForTesting = { _, _, recoveryTitle, recovery in
            capturedRecoveryTitle = recoveryTitle
            capturedRecovery = recovery
        }

        let controller = QuickLookRepairController.shared
        controller.repairRunnerForTesting = {
            repairCalls += 1
            return QuickLookRepairResult(errors: ["repair-startup-recovery-divergent-election"])
        }
        controller.startupReconcilerDetailedForTesting = { acceptDisabled in
            startupCalls.append(acceptDisabled)
            return .reconciled
        }

        // Trigger manual Help -> Repair Quick Look, which hits divergent disabled election.
        controller.show()
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedRecovery != nil })
        XCTAssertEqual(repairCalls, 1)
        XCTAssertEqual(capturedRecoveryTitle, "Keep Disabled Setting")

        // Clicking Keep Disabled Setting MUST route to startup reconciliation with acceptDivergentDisabledElection == true (NOT re-enter show()!).
        capturedRecovery?()
        XCTAssertTrue(waitUntil(timeout: 3.0) { startupCalls.count == 1 })
        XCTAssertEqual(startupCalls, [true],
                       "H-18: Manual Keep Disabled Setting must invoke runStartupReconciliation(acceptDivergentDisabledElection: true)")
        XCTAssertEqual(repairCalls, 1, "H-18: Manual Keep Disabled Setting must NOT re-enter show() in a loop")

        // CLI guidance for repair-startup-recovery-divergent-election must direct users to Keep Disabled Setting or System Settings.
        let cliOutput = CLIErrorGuidance.formatQuickLookRepairFailure(
            result: QuickLookRepairResult(errors: ["repair-startup-recovery-divergent-election"]),
            languagePreference: "en"
        )
        XCTAssertTrue(cliOutput.contains("Keep Disabled Setting"),
                      "H-18: CLI guidance must tell users how to resolve divergent disabled election")
        XCTAssertTrue(cliOutput.contains("System Settings"),
                      "H-18: CLI guidance must mention System Settings alternative")
    }

    // MARK: - H-19 (P3): Byte-exact repair clears snapshotCorrupted quarantine across relaunch

    @MainActor
    func testH19_ByteExactSnapshotRestorationClearsCorruptedQuarantineAcrossRelaunch() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h19-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let rowID = UUID()
        let originID = UUID()
        let originalBody = "Incident: \(originID.uuidString)\nExact original failed-save body H-19\n"
        let originalBytes = Data(originalBody.utf8)
        let originalDigest = FeedbackAttachmentClient.digest(originalBytes)
        let filename = "failed-save-\(rowID.uuidString)-g1.md"
        let fileURL = spillDir.appendingPathComponent(filename)

        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": rowID.uuidString,
                "originIncidentID": originID.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 1,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": originalDigest,
                "snapshotByteSize": originalBytes.count,
                "spilledFilename": filename,
                "storageGeneration": 1,
                "metadataRevision": 1,
                "defaultFilename": "report.md",
                "isArchivedOldestDraft": false,
                "needsMaterialReassembly": false,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "includeFailureDiagnostics": false,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: indexObj)
            .write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        // Launch 1 with damaged bytes -> marks snapshotCorrupted = true and persists quarantine!
        try Data("Incident: \(originID.uuidString)\nDAMAGED".utf8).write(to: fileURL)
        let launch1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r1 = false
        launch1.reconcilePersistedFailedSavesOnLaunch { r1 = true }
        XCTAssertTrue(waitUntil { r1 })
        XCTAssertTrue(launch1.hasCorruptedFailedSaveWarning)
        XCTAssertEqual(launch1.failedReportSaves.first(where: { $0.id == rowID })?.snapshotCorrupted, true)

        // Restore exact original bytes and relaunch -> quarantine & warning MUST clear!
        try originalBytes.write(to: fileURL, options: .atomic)
        let launch2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var r2 = false
        launch2.reconcilePersistedFailedSavesOnLaunch { r2 = true }
        XCTAssertTrue(waitUntil { r2 })
        XCTAssertFalse(launch2.hasCorruptedFailedSaveWarning,
                       "H-19: Byte-exact restoration must clear aggregate corrupted-snapshot warning")
        let repairedRow = try XCTUnwrap(launch2.failedReportSaves.first(where: { $0.id == rowID }))
        XCTAssertFalse(repairedRow.snapshotCorrupted,
                       "H-19: Byte-exact restoration must clear snapshotCorrupted flag on the row")
        XCTAssertNil(repairedRow.lastRetryErrorKey,
                     "H-19: Byte-exact restoration must clear the stale corrupted-snapshot warning key")
    }

    // MARK: - H-20 (P3): Unrelated missing-heading notice never hides a timed-out Find failure

    @MainActor
    func testH20_UnrelatedMissingHeadingNoticeDoesNotHideTimedOutFindFailure() throws {
        let (prefs, _, _) = makeIsolatedPreferences()
        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 320), configuration: WKWebViewConfiguration())
        let mdURL = isolation.rootDirectory.appendingPathComponent("h20.md")
        try "# Intro\n".write(to: mdURL, atomically: true, encoding: .utf8)
        coord.bindForTesting(webView: webView, fileURL: mdURL, rendererReady: true)

        // Display an unrelated missing-heading notice (kind: .search, distinct noticeGroupKey)!
        let missingHeadingIncident = ErrorFeedback.capture(.search, stage: "position-heading-missing")
        let missingNotice = IncidentNotice(
            draft: IncidentDraft(missingHeadingIncident),
            guidance: "Heading not found.",
            recoveryTitle: "Find in Document",
            recovery: {},
            noticeGroupKey: "missing-position-heading"
        )
        webView.addSubview(missingNotice)

        // Invoke Find while Help overlay keeps `showSearchExplicitly` returning `false` and `waitForSearchAvailable` returning `false`!
        coord.showSearchExplicitly(
            in: webView,
            allowOverlayWait: true,
            evaluator: { _, cb in cb(false, nil) },
            waitEvaluator: { _, cb in cb(.success(false)) }
        )

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains {
                $0.failureKind == .search && $0.noticeGroupKey == "document-find"
            }
        }, "H-20: Unrelated missing-heading notice must NOT suppress presenting a Find failure notice")
        XCTAssertTrue(webView.subviews.contains(missingNotice),
                      "H-20: Unrelated missing-heading notice must remain intact")
    }
}
