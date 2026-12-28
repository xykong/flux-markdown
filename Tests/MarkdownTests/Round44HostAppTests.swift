import AppKit
import Darwin
import Foundation
import UserNotifications
import WebKit
import XCTest

/// Isolated regression tests for Round 44 Wave R44-3 (Host App: F-01..F-16).
final class Round44HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r44-host")
        resetHooks()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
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
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
            FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
            FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
            FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
            FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
            FeedbackMaterialWindow.preservedConflictDestinationProviderForTesting = nil
            FeedbackMaterialWindow.preservedConflictRevealHandlerForTesting = nil
            FeedbackMaterialWindow.preservedConflictObserverForTesting = nil
            FeedbackMaterialWindow.detachedPreservedConflictPresenterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            GeneralFeedbackDraftStore.recoveredDraftReadTimeoutForTesting = nil
            GeneralFeedbackDraftStore.preservedConflictDestinationProviderForTesting = nil
            GeneralFeedbackDraftStore.preservedConflictRevealHandlerForTesting = nil
            GeneralFeedbackDraftStore.shared.reset()
            MarkdownWebView.Coordinator.resetDetachedPreservedConflictsForTesting()
            MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = nil
            MarkdownWebView.Coordinator.preservedConflictRevealHandlerForTesting = nil
        }
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.savePreservedConflictHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        DocumentPositionStore.shared.onBlockingSymlinkResolveForTesting = nil
        DocumentPositionStore.searchRequests.onBlockingSymlinkResolveForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.secondaryRecoveryObserverForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    private func makePreservedState(
        id: UUID = UUID(),
        liveParentOwnerSnapshotID: UUID? = nil,
        sample: String = "# Sample",
        notes: String = "",
        textRev: UInt64 = 1,
        includeDiagnostics: Bool = true,
        diagRev: UInt64 = 1,
        explicitDiag: Bool = false,
        customDiagnostics: String? = nil,
        diagContentRev: UInt64 = 0,
        userEditedDiag: Bool = false
    ) -> FeedbackMaterialWindow.PreservedMaterialState {
        let activeID = liveParentOwnerSnapshotID ?? id
        return FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: activeID,
            liveParentOwnerSnapshotID: activeID,
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(text: sample, originalURL: nil, provenance: "captured", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: includeDiagnostics,
            diagnosticsEditRevision: diagRev,
            diagnosticsContentRevision: diagContentRev,
            explicitDiagnosticsChoice: explicitDiag,
            userEditedDiagnostics: userEditedDiag,
            customDiagnostics: customDiagnostics,
            notes: notes,
            textEditRevision: textRev,
            notesCopiedFromParent: true,
            alternateSnapshot: nil,
            additionalAlternates: []
        )
    }

    // MARK: - F-01 (P0): Queued ZIP save must not replace an unrelated external file X after A's mismatch

    @MainActor
    func testF01_QueuedZIPSavePreservesExternalReplacementFileWhenFirstWriteVerificationFails() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f01-zip", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destD = dir.appendingPathComponent("shared.zip")
        let externalBytesX = Data("EXTERNAL_SYNC_CLIENT_FILE_X_DO_NOT_OVERWRITE".utf8)

        let incA = ErrorIncident(kind: .renderer, source: .app, stage: "f01-a")
        let incB = ErrorIncident(kind: .renderer, source: .app, stage: "f01-b")
        let draftA = IncidentDraft(incA); draftA.includeDiagnostics = false
        let draftB = IncidentDraft(incB); draftB.includeDiagnostics = false
        let winA = FeedbackMaterialWindow(draftA)
        let winB = FeedbackMaterialWindow(draftB)
        FeedbackMaterialWindow.registerRetainedForTesting(winA)
        FeedbackMaterialWindow.registerRetainedForTesting(winB)
        if let w = winA.window { openedWindows.append(w) }
        if let w = winB.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { winA.hasCompletedInitialSpillProbeForTesting && winB.hasCompletedInitialSpillProbeForTesting })

        let pkgA = try FeedbackReproduction.prepare(source: "# Doc A", mode: "sample", diagnostics: "", incident: incA.id)
        let pkgB = try FeedbackReproduction.prepare(source: "# Doc B", mode: "sample", diagnostics: "", incident: incB.id)

        // When A publishes to initially absent D, replace D with unrelated file X BEFORE A verifies revision!
        // `writeAtomicWithExpectation` returns `nil` revision -> A must pass `nil` to DestinationPublicationQueue,
        // so queued B sees `selfPubRev == nil` and MUST ask for replace confirmation (denying here preserves X!).
        let hookEntered = DispatchSemaphore(value: 0)
        let releaseHook = DispatchSemaphore(value: 0)
        var hookFired = false
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { target in
            guard target.standardizedFileURL.path == destD.standardizedFileURL.path, !hookFired else { return }
            hookFired = true
            try? externalBytesX.write(to: target, options: .atomic)
            hookEntered.signal()
            _ = releaseHook.wait(timeout: .now() + 5.0)
        }

        var bReplaceConfirmCalled = false
        winB.zipReplaceConfirmationProviderForTesting = { _, _ in
            bReplaceConfirmCalled = true
            return false // User declines replacing external file X!
        }

        var resultA: Result<URL, Error>?
        var resultB: Result<URL, Error>?
        let ticketA = DestinationPublicationQueue.shared.reserveTicket(for: destD)
        winA.writePackageAsync(to: destD, package: pkgA, ticket: ticketA) { resultA = $0 }
        XCTAssertEqual(hookEntered.wait(timeout: .now() + 5.0), .success)

        // Queue B while A is paused right before releasing the destination queue (D was absent at ticket reserve).
        // Force `.mustNotExist` ticket as B observed D absent before A published.
        let ticketB = DestinationPublicationQueue.shared.reserveTicket(for: destD)
        winB.writePackageAsync(to: destD, package: pkgB, ticket: ticketB) { resultB = $0 }
        releaseHook.signal()

        XCTAssertTrue(waitUntil(timeout: 5.0) { resultA != nil && resultB != nil })
        XCTAssertTrue(bReplaceConfirmCalled, "F-01: Queued B must NOT receive X as A's selfPublishedRevision; it must ask to replace X")
        XCTAssertEqual(try Data(contentsOf: destD), externalBytesX, "F-01: External file X's bytes MUST survive intact")

        // Positive control: when A's write is NOT replaced externally, writeZIPWithRevision returns a valid revision!
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        let destClean = dir.appendingPathComponent("clean.zip")
        let cleanOut = try pkgA.writeZIPWithRevision(to: destClean, destinationExpectation: .mustNotExist)
        XCTAssertNotNil(cleanOut.publishedRevision, "F-01 control: Unchanged write must return verified revision")
    }

    // MARK: - F-02 (P0): Inconclusive destination verification must not evict oldest draft or retire failed-save snapshot

    @MainActor
    func testF02_InconclusiveDestinationVerificationKeepsOldestDraftAndFailedSaveRowIntact() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f02-oldest", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = dir.appendingPathComponent("failed-spills", isDirectory: true)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        // Seed 10 archived drafts with distinct notes so New Report triggers oldest-draft eviction.
        for i in 1...10 {
            store.notes = "ARCHIVED-UNIQUE-NOTES-\(i)"
            store.startNewReport(preserveCurrent: true)
        }
        store.notes = "CURRENT-UNSAVED-NOTES-11"
        let oldestBefore = try XCTUnwrap(store.oldestEvictableDraftIfStartingNewReport)
        XCTAssertEqual(oldestBefore.notes, "ARCHIVED-UNIQUE-NOTES-1")

        let oldestOut = dir.appendingPathComponent("oldest-report.md")
        // Delete destination immediately after atomic publication before revision verification -> returns `.success(nil)`.
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { target in
            try? FileManager.default.removeItem(at: target)
        }
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in oldestOut }

        var evictedCommitted: Bool?
        store.startNewReportWithEvictionCheck { ok in evictedCommitted = ok }
        XCTAssertTrue(waitUntil(timeout: 5.0) { evictedCommitted != nil })

        XCTAssertEqual(evictedCommitted, false, "F-02: Inconclusive verification must NOT commit oldest-draft eviction")
        XCTAssertTrue(
            store.previousDrafts.contains { $0.id == oldestBefore.id && $0.notes == "ARCHIVED-UNIQUE-NOTES-1" },
            "F-02: Oldest draft ID and unique notes must survive when destination verification fails"
        )
        XCTAssertFalse(store.failedReportSaves.isEmpty, "F-02: Failed save recovery row must be created")

        // Retry saving that failed-save row while another writer replaces the destination before verification -> row MUST stay!
        let rowID = try XCTUnwrap(store.failedReportSaves.first?.id)
        let retryOut = dir.appendingPathComponent("retry-report.md")
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { target in
            try? Data("COMPETING-OTHER-BYTES".utf8).write(to: target, options: .atomic)
        }
        var retryResult: Bool?
        store.retrySaveFailedReportSnapshot(rowID, to: retryOut) { ok in retryResult = ok }
        XCTAssertTrue(waitUntil(timeout: 5.0) { retryResult != nil })
        XCTAssertEqual(retryResult, false, "F-02: Failed-save retry must fail when verification sees competing bytes")
        XCTAssertTrue(store.failedReportSaves.contains { $0.id == rowID }, "F-02: Failed-save row must NOT be retired on inconclusive verification")
    }

    // MARK: - F-03 (P1): Quit must not accept a stale material save after parent edited an inactive draft

    @MainActor
    func testF03_CloseSpillDetectsParentEditToInactiveAlternateAndPersistsNewestNotesAndDiagnostics() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f03-docs", isDirectory: true)
        let spillDir = isolation.rootDirectory.appendingPathComponent("f03-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        let docC = dir.appendingPathComponent("c.md")
        let pad = String(repeating: "z", count: 300)
        try ("# A\n" + pad).write(to: docA, atomically: true, encoding: .utf8)
        try ("# B\n" + pad).write(to: docB, atomically: true, encoding: .utf8)
        try ("# C\n" + pad).write(to: docC, atomically: true, encoding: .utf8)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "INITIAL-PARENT-NOTES"
        store.diagnostics = "INITIAL-PARENT-DIAG"
        let id = store.trackingIncident.id
        ErrorFeedback.liveGeneralDraftSnapshotProvider = { reqID in
            reqID == id ? store.liveMaterialDraft(for: reqID) : nil
        }

        let win = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        if let w = win.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.beginChooseDocumentForTesting(docA)
        XCTAssertTrue(waitUntil { win.editorTextForTesting.hasPrefix("# A") })
        win.beginChooseDocumentForTesting(docB)
        XCTAssertTrue(waitUntil { win.editorTextForTesting.hasPrefix("# B") })
        win.beginChooseDocumentForTesting(docC)
        XCTAssertTrue(waitUntil { win.editorTextForTesting.hasPrefix("# C") })

        // Switch Saved Draft to A so C remains parent owner while A is active.
        win.switchToAlternateSnapshotForTesting()
        XCTAssertTrue(win.editorTextForTesting.hasPrefix("# A"))

        // Suspend first close spill write, edit parent notes AND diagnostics while write is pending, then start quit flush!
        let firstWriteEntered = DispatchSemaphore(value: 0)
        let releaseFirstWrite = DispatchSemaphore(value: 0)
        var writeCount = 0
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            writeCount += 1
            if writeCount == 1 {
                firstWriteEntered.signal()
                _ = releaseFirstWrite.wait(timeout: .now() + 5.0)
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }

        let shouldCloseNow = win.windowShouldClose(try XCTUnwrap(win.window))
        XCTAssertFalse(shouldCloseNow)
        XCTAssertEqual(firstWriteEntered.wait(timeout: .now() + 5.0), .success)

        // Parent edits BOTH notes and diagnostics (targeting inactive alternate C!) while close write is pending.
        store.notes = "LATEST-PARENT-NOTES-AFTER-CLOSE-START"
        store.diagnostics = "LATEST-PARENT-DIAG-AFTER-CLOSE-START"
        if let liveDraft = store.liveMaterialDraft(for: id) {
            FeedbackMaterialWindow.syncLiveParentDraftIfOpen(liveDraft)
        }

        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        var quitOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 5.0) { quitOK = $0 }

        releaseFirstWrite.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { quitOK != nil })
        XCTAssertEqual(quitOK, false, "F-03: Quit MUST be held when parent edited an inactive alternate while close spill was in flight")
        XCTAssertFalse(win.isClosedForTesting, "F-03: Window MUST stay open after stale close spill")
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures, "F-03: Stale close spill must leave unresolved failure until re-persisted")

        // Retrying quit now persists a fresh spill containing the newest parent notes & diagnostics on inactive owner C!
        let batchID2 = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        var quitOK2: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID2, timeout: 5.0) { quitOK2 = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { quitOK2 != nil })
        XCTAssertEqual(quitOK2, true, "F-03: Retried termination flush must succeed once edits settle")
        XCTAssertGreaterThanOrEqual(writeCount, 2, "F-03: Retried quit must write a fresh spill with the edited inactive owner")
        let spillFiles = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertFalse(spillFiles.isEmpty)
        let decoded = try spillFiles.map { try JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: Data(contentsOf: $0)) }
        let hasNewestNotesAndDiag = decoded.contains { st in
            let owner = st.parentOwnerSnapshot()
            return owner.notes == "LATEST-PARENT-NOTES-AFTER-CLOSE-START"
                && owner.customDiagnostics == "LATEST-PARENT-DIAG-AFTER-CLOSE-START"
        }
        XCTAssertTrue(hasNewestNotesAndDiag, "F-03: Clean quit MUST persist newest parent notes and diagnostics in spill")
    }

    // MARK: - F-04 (P1): Archiving via New Report during recovery retry must preserve newly typed notes and warnings

    @MainActor
    func testF04_NewReportDuringRecoveryRetryPreservesTypedNotesAndWarningAcrossArchive() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f04-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let recoveredID = UUID()
        let oldDiskState = makePreservedState(
            id: recoveredID,
            sample: "# Saved sample",
            notes: "OLDER-DISK-NOTES-REV100",
            textRev: 100,
            includeDiagnostics: false,
            diagRev: 100,
            explicitDiag: true,
            customDiagnostics: "DISK-DIAG-REV100",
            diagContentRev: 100,
            userEditedDiag: true
        )
        let spillURL = spillDir.appendingPathComponent("\(recoveredID.uuidString).json")
        try JSONEncoder().encode(oldDiskState).write(to: spillURL, options: .atomic)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone })

        // First read fails transiently; retry is held behind a gate while user types fresh notes & starts New Report!
        var readAttempt = 0
        let retryEntered = DispatchSemaphore(value: 0)
        let releaseRetry = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            readAttempt += 1
            if readAttempt == 1 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            retryEntered.signal()
            _ = releaseRetry.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }

        _ = store.restoreRecoveredUnsentDraft(recoveredID, openMaterialsWindow: false)
        XCTAssertTrue(waitUntil { store.activeRecoveredDraftLoadFailure != nil })

        // Case A: Trigger Try Again -> type fresh notes -> archive via New Report -> release read -> restore archived!
        store.retryLoadingRecoveredDraft()
        XCTAssertEqual(retryEntered.wait(timeout: .now() + 5.0), .success)

        store.notes = "FRESH-TYPED-NOTES-DURING-RETRY"
        store.startNewReport(preserveCurrent: true)
        XCTAssertNotEqual(store.trackingIncident.id, recoveredID)

        releaseRetry.signal()
        XCTAssertTrue(waitUntil {
            store.previousDrafts.first(where: { $0.id == recoveredID })?.diagnostics == "DISK-DIAG-REV100"
        })

        let archived = try XCTUnwrap(store.previousDrafts.first(where: { $0.id == recoveredID }))
        XCTAssertEqual(archived.notes, "FRESH-TYPED-NOTES-DURING-RETRY", "F-04: Locally typed notes must NOT revert to older rev-100 disk notes")
        XCTAssertEqual(archived.includeDiagnostics, false, "F-04: Untouched diagnostics toggle should adopt from disk")
        XCTAssertEqual(archived.diagnostics, "DISK-DIAG-REV100", "F-04: Untouched diagnostics content should adopt from disk")

        // Case B: Archiving after a failed read WITHOUT a retry must retain the incomplete-state warning on restore!
        let failedID = UUID()
        let failedSpillURL = spillDir.appendingPathComponent("\(failedID.uuidString).json")
        try JSONEncoder().encode(makePreservedState(id: failedID, notes: "DISK-2", textRev: 50)).write(to: failedSpillURL, options: .atomic)
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        var scan2Done = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scan2Done = true }
        XCTAssertTrue(waitUntil { scan2Done })

        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        _ = store.restoreRecoveredUnsentDraft(failedID, openMaterialsWindow: false)
        XCTAssertTrue(waitUntil { store.activeRecoveredDraftLoadFailure != nil })
        store.notes = "TEMP-NOTES-2"
        store.startNewReport(preserveCurrent: true)

        let archivedFailed = try XCTUnwrap(store.previousDrafts.first(where: { $0.id == failedID }))
        XCTAssertTrue(store.restorePreviousDraft(archivedFailed.id))
        XCTAssertNotNil(store.activeRecoveredDraftLoadFailure, "F-04: Switching back to archived draft with failed read must preserve incomplete-state warning")
    }

    // MARK: - F-05 (P1): Rescan while close spill save is in flight must not strand parent in permanent loading state

    @MainActor
    func testF05_RescanWhileMaterialCloseSaveInFlightDoesNotStrandEditorLoading() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f05-docs", isDirectory: true)
        let spillDir = isolation.rootDirectory.appendingPathComponent("f05-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 256
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let targetID = UUID()
        let spillURL = spillDir.appendingPathComponent("\(targetID.uuidString).json")
        try JSONEncoder().encode(makePreservedState(id: targetID, notes: "INIT")).write(to: spillURL, options: .atomic)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone })

        // Remove backing file before restore so parent enters missing-draft failure with Rescan button.
        try FileManager.default.removeItem(at: spillURL)
        _ = store.restoreRecoveredUnsentDraft(targetID, openMaterialsWindow: false)
        XCTAssertTrue(waitUntil { store.activeRecoveredDraftLoadFailure?.isMissingDraft == true })

        // Open materials window, choose oversized document, and start close save suspended behind a barrier.
        let bigDoc = dir.appendingPathComponent("big.md")
        try String(repeating: "A", count: 400).write(to: bigDoc, atomically: true, encoding: .utf8)
        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        if let w = matWin.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })
        matWin.beginChooseDocumentForTesting(bigDoc)
        XCTAssertTrue(waitUntil { matWin.editorTextForTesting.count == 400 })

        let saveEntered = DispatchSemaphore(value: 0)
        let releaseSave = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            saveEntered.signal()
            _ = releaseSave.wait(timeout: .now() + 5.0)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        XCTAssertFalse(matWin.windowShouldClose(try XCTUnwrap(matWin.window)))
        XCTAssertEqual(saveEntered.wait(timeout: .now() + 5.0), .success)

        // Click Rescan while close save is in flight -> MUST NOT enter permanent loading state!
        var rescanAccepted: Bool?
        store.rescanMissingRecoveredDraft { rescanAccepted = $0 }
        XCTAssertTrue(waitUntil { rescanAccepted != nil })
        XCTAssertEqual(rescanAccepted, false, "F-05: Rescan deferred behind active save must not report probe started")
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft, "F-05: Parent must NOT stick on 'Restoring saved draft…' while close save owns slot")
        XCTAssertNotNil(store.activeRecoveredDraftLoadFailure, "F-05: Retryable failure banner must remain available")

        // Release close save -> window closes cleanly and report actions remain usable (not stuck loading).
        releaseSave.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { !store.isLoadingActiveRecoveredDraft && FeedbackMaterialWindow.retrySpillRestoreIfOpenDetailed(for: targetID) == .noOpenWindow })
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft)
    }

    // MARK: - F-06 (P1): Material displaced-file recovery survives edits, second conflicts, and late close failures

    @MainActor
    func testF06_MaterialPreservedConflictSurvivesResourceAndDocumentEditsAndMultipleRescues() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hidden1 = dir.appendingPathComponent(".flux-hidden-1.md")
        let hidden2 = dir.appendingPathComponent(".flux-hidden-2.md")
        let rescued1 = dir.appendingPathComponent("rescued-1.md")
        let rescued2 = dir.appendingPathComponent("rescued-2.md")
        let bytes1 = Data("HIDDEN-DISPLACED-BYTES-1".utf8)
        let bytes2 = Data("HIDDEN-DISPLACED-BYTES-2".utf8)
        try bytes1.write(to: hidden1)
        try bytes2.write(to: hidden2)

        let docA = dir.appendingPathComponent("doc-a.md")
        try "# Doc A".write(to: docA, atomically: true, encoding: .utf8)

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "f06")
        let draft = IncidentDraft(inc); draft.includeDiagnostics = false
        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        if let w = win.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting("Sample text")

        // Trigger plain-text save failure #1 with hidden preserved file 1.
        let dest1 = dir.appendingPathComponent("out1.md")
        win.savePlainTextDestinationProviderForTesting = { dest1 }
        win.plainTextFileWriterForTesting = { _, _ in
            throw DestinationPublicationError.destinationChangedPreservingFile(hidden1, isHiddenStaging: true)
        }
        var ok1: Bool?
        win.savePlainTextDraftForTesting { ok1 = $0 }
        XCTAssertTrue(waitUntil { ok1 != nil })
        XCTAssertEqual(ok1, false)
        XCTAssertEqual(FeedbackMaterialWindow.unresolvedPreservedConflictsForTesting(for: inc.id).count, 1)

        // Remove resources AND choose another document -> preserved conflict #1 MUST survive!
        win.removeResources()
        win.beginChooseDocumentForTesting(docA)
        XCTAssertTrue(waitUntil { win.editorTextForTesting == "# Doc A" })
        XCTAssertEqual(FeedbackMaterialWindow.unresolvedPreservedConflictsForTesting(for: inc.id).count, 1,
                       "F-06: Unrelated resource/document edits must NOT clear unresolved displaced-file rescue")
        XCTAssertEqual(win.activePreservedConflictForTesting?.isButtonHidden, false)

        // Trigger a second preserved conflict #2 -> BOTH records exist; completing #1 must leave #2 intact!
        let dest2 = dir.appendingPathComponent("out2.md")
        win.savePlainTextDestinationProviderForTesting = { dest2 }
        win.plainTextFileWriterForTesting = { _, _ in
            throw DestinationPublicationError.destinationChangedPreservingFile(hidden2, isHiddenStaging: true)
        }
        var ok2: Bool?
        win.savePlainTextDraftForTesting { ok2 = $0 }
        XCTAssertTrue(waitUntil { ok2 != nil })
        let both = FeedbackMaterialWindow.unresolvedPreservedConflictsForTesting(for: inc.id)
        XCTAssertEqual(both.count, 2)
        let id1 = both[0].id
        let id2 = both[1].id

        FeedbackMaterialWindow.preservedConflictDestinationProviderForTesting = { rescued1 }
        win.triggerPreservedConflictRecoveryForTesting(id: id1)
        XCTAssertTrue(waitUntil { FeedbackMaterialWindow.unresolvedPreservedConflictsForTesting(for: inc.id).count == 1 })
        XCTAssertEqual(try Data(contentsOf: rescued1), bytes1)
        XCTAssertEqual(FeedbackMaterialWindow.unresolvedPreservedConflictsForTesting(for: inc.id).first?.id, id2,
                       "F-06: Completing older rescue #1 must NOT clear pending rescue #2")

        // Rescue #2 as well.
        FeedbackMaterialWindow.preservedConflictDestinationProviderForTesting = { rescued2 }
        win.triggerPreservedConflictRecoveryForTesting(id: id2)
        XCTAssertTrue(waitUntil { FeedbackMaterialWindow.unresolvedPreservedConflictsForTesting(for: inc.id).isEmpty })
        XCTAssertEqual(try Data(contentsOf: rescued2), bytes2)

        // Late plain-text failure arriving AFTER window close must transfer to detached presenter!
        let hiddenLate = dir.appendingPathComponent(".flux-hidden-late.md")
        try Data("LATE-BYTES".utf8).write(to: hiddenLate)
        let lateEntered = DispatchSemaphore(value: 0)
        let releaseLate = DispatchSemaphore(value: 0)
        var detachedRecords: [FeedbackMaterialWindow.PreservedConflictRecord] = []
        FeedbackMaterialWindow.detachedPreservedConflictPresenterForTesting = { detachedRecords.append($0) }
        win.savePlainTextDestinationProviderForTesting = { dir.appendingPathComponent("out-late.md") }
        win.plainTextFileWriterForTesting = { _, _ in
            lateEntered.signal()
            _ = releaseLate.wait(timeout: .now() + 5.0)
            throw DestinationPublicationError.destinationChangedPreservingFile(hiddenLate, isHiddenStaging: true)
        }
        win.savePlainTextDraftForTesting { _ in }
        XCTAssertEqual(lateEntered.wait(timeout: .now() + 5.0), .success)
        win.window?.isReleasedWhenClosed = false
        win.close()
        releaseLate.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { detachedRecords.contains { $0.url == hiddenLate } },
                      "F-06: Late plain-text preserved conflict after close must reach detached recovery")
    }

    // MARK: - F-07 (P1): Document URL change and 4+ newer notices must not drop PDF/HTML preserved-file recovery

    @MainActor
    func testF07_URLChangeAndFourNewerNoticesPreservePDFAndHTMLConflictRecovery() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-export", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc1 = dir.appendingPathComponent("doc1.md")
        let doc2 = dir.appendingPathComponent("doc2.md")
        let hiddenHTML = dir.appendingPathComponent(".flux-hidden-html.html")
        let rescuedHTML = dir.appendingPathComponent("rescued.html")
        let hiddenBytes = Data("<html>PRESERVED-HTML-F07</html>".utf8)
        try "# Doc 1".write(to: doc1, atomically: true, encoding: .utf8)
        try "# Doc 2".write(to: doc2, atomically: true, encoding: .utf8)
        try hiddenBytes.write(to: hiddenHTML)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: doc1, rendererReady: true)

        var detachedPromoted: [MarkdownWebView.Coordinator.PendingExportPreservedConflict] = []
        MarkdownWebView.Coordinator.detachedPreservedConflictPresenterForTesting = { detachedPromoted.append($0) }
        MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = { rescuedHTML }

        coord.htmlFileWriterForTesting = { _, _, done in
            done(.failure(DestinationPublicationError.destinationChangedPreservingFile(hiddenHTML, isHiddenStaging: true)))
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>new</html>",
            to: dir.appendingPathComponent("target.html"),
            defaultFilename: "target.html",
            frozenScope: coord.errorRegistry.scope,
            frozenFileURL: doc1,
            frozenSettings: [:],
            frozenUILanguage: "en",
            attemptSequence: 1,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { coord.pendingPreservedConflictsForTesting.count == 1 })

        // Mount 4 distinct newer standard notices -> MUST NOT evict the preserved-conflict notice!
        for i in 1...4 {
            let inc = ErrorFeedback.capture(.link, stage: "extra-\(i)", useCachedPreferences: true)
            IncidentNotice.attach(to: webView, incident: inc, noticeGroupKey: "extra-group-\(i)")
        }
        XCTAssertTrue(
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains {
                $0.noticeGroupKey?.hasPrefix("preserved-conflict-") == true
            },
            "F-07: Four distinct newer notices must NOT evict an unresolved preserved-conflict notice"
        )

        // Transition coordinator to doc2 -> inline notice removed from doc2's view, recovery transferred to detached store!
        coord.transitionDocumentURLForTesting(to: doc2, in: webView)
        XCTAssertFalse(
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains {
                $0.noticeGroupKey?.hasPrefix("preserved-conflict-") == true
            },
            "F-07: Old document's conflict notice must not appear as a failure of doc2"
        )
        XCTAssertEqual(detachedPromoted.count, 1, "F-07: URL change must transfer pending recovery to detached store")
        detachedPromoted[0].recoveryAction()
        XCTAssertTrue(waitUntil(timeout: 3.0) { FileManager.default.fileExists(atPath: rescuedHTML.path) })
        XCTAssertEqual(try Data(contentsOf: rescuedHTML), hiddenBytes)
    }

    // MARK: - F-08 (P1): Cold host bootstrap does not block main queue and lets intervening edits win

    @MainActor
    func testF08_HostBootstrapRunsOffMainAndPreservesInterveningEdits() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f08-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("preferences.plist")
        let savedDict: [String: Any] = [
            "uiLanguage": "de",
            "preferredAppearanceMode": AppearanceMode.dark.rawValue,
            "_migratedFromAppGroup": true,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: savedDict, format: .binary, options: 0)
        try plistData.write(to: plistURL, options: .atomic)

        let readerEntered = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false, deferInitialDiskLoad: true)
        store.diskDataReaderForTesting = { url in
            readerEntered.signal()
            _ = releaseReader.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }

        let pref = AppearancePreference(
            sharedStore: store,
            localStore: isolation.defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false
        )

        var bootstrapDone = false
        pref.startAsyncHostBootstrap(migrateFromAppGroup: false) {
            bootstrapDone = true
        }
        XCTAssertEqual(readerEntered.wait(timeout: .now() + 3.0), .success)

        // Main queue remains completely responsive while disk loader is held!
        var heartbeatRan = false
        let hbExp = expectation(description: "main heartbeat")
        DispatchQueue.main.async {
            heartbeatRan = true
            hbExp.fulfill()
        }
        wait(for: [hbExp], timeout: 1.0)
        XCTAssertTrue(heartbeatRan, "F-08: Main queue must stay responsive while preference bootstrap waits on disk")
        XCTAssertFalse(bootstrapDone)

        // Release disk loader -> saved German language and Dark mode take effect once!
        releaseReader.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { bootstrapDone })
        XCTAssertEqual(pref.cachedUILanguage, "de")
        XCTAssertEqual(pref.currentMode, .dark)

        // Scenario B: Intervening user edit before bootstrap finishes MUST win!
        let reader2Entered = DispatchSemaphore(value: 0)
        let releaseReader2 = DispatchSemaphore(value: 0)
        let store2 = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false, deferInitialDiskLoad: true)
        store2.diskDataReaderForTesting = { url in
            reader2Entered.signal()
            _ = releaseReader2.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        let pref2 = AppearancePreference(
            sharedStore: store2,
            localStore: isolation.defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false
        )
        var bootstrap2Done = false
        pref2.startAsyncHostBootstrap(migrateFromAppGroup: false) { bootstrap2Done = true }
        XCTAssertEqual(reader2Entered.wait(timeout: .now() + 3.0), .success)

        pref2.uiLanguage = "fr"
        pref2.setAppearance(.light, source: .toolbar)
        releaseReader2.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { bootstrap2Done })
        XCTAssertEqual(pref2.cachedUILanguage, "fr", "F-08: Intervening user language edit must win over delayed bootstrap")
        XCTAssertEqual(pref2.currentMode, .light, "F-08: Intervening user appearance edit must win over delayed bootstrap")
    }

    // MARK: - F-09 (P1): UI failure presentation must never trigger synchronous disk preference reloads

    @MainActor
    func testF09_FailurePresentationUsesCachedPreferencesWithoutBlockingOnDiskReader() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("preferences.plist")
        let plistData = try PropertyListSerialization.data(fromPropertyList: ["uiLanguage": "en"], format: .binary, options: 0)
        try plistData.write(to: plistURL, options: .atomic)

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true, deferInitialDiskLoad: false)
        // Mutate file on disk so fingerprint changes, then gate disk reader!
        try PropertyListSerialization.data(fromPropertyList: ["uiLanguage": "de", "baseFontSize": 18], format: .binary, options: 0)
            .write(to: plistURL, options: .atomic)
        var diskReadHit = false
        store.diskDataReaderForTesting = { _ in
            diskReadHit = true
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: isolation.defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true
        )
        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { pref }
        defer { ErrorFeedback.preferenceProvider = prevProvider }

        // 1. FailedReportSave initialization must not call synchronous disk reader!
        let failedRow = GeneralFeedbackDraftStore.FailedReportSave(
            id: UUID(),
            originIncidentID: UUID(),
            originNotesRevision: 1,
            originDiagnosticsRevision: 1,
            originDiagnosticsContentRevision: 1,
            originSaveRequestID: 1,
            snapshot: "report body",
            defaultFilename: "report.md",
            isArchivedOldestDraft: false,
            needsMaterialReassembly: false,
            lastRetryErrorKey: nil,
            error: CocoaError(.fileWriteNoPermission)
        )
        XCTAssertEqual(failedRow.failureDraft.incident.kind, FailureKind.fileSave)
        XCTAssertFalse(diskReadHit, "F-09: FailedReportSave init must use cached preferences without reading disk")

        // 2. Help overlay failure capture in MarkdownWebView must not hit disk reader!
        let coord = MarkdownWebView.Coordinator(appearancePreferences: pref)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: nil, rendererReady: true)
        coord.helpJavaScriptEvaluatorForTesting = { _, cb in cb(false, nil) }
        coord.triggerToggleHelpForTesting()
        XCTAssertFalse(diskReadHit, "F-09: Help failure presentation must use cached preferences without reading disk")
    }

    // MARK: - F-10 (P2): ZIP panel fails completion and disables reveal when readback detects replacement

    @MainActor
    func testF10_ZIPPanelFailsAndDisablesRevealWhenPostReleaseReadbackDetectsReplacement() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f10-zip", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "f10")
        let draft = IncidentDraft(inc); draft.includeDiagnostics = false
        let sharedText = "# Sample for F-10"
        draft.materialContext = FeedbackMaterialContext(document: sharedText, sample: sharedText, originalURL: nil, provenance: "captured", mode: "sample")

        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        if let w = win.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setIncludeDiagnosticsForTesting(false)
        win.setSourceTextForTesting(sharedText)

        let zipDest = dir.appendingPathComponent("f10.zip")
        let pkg = try FeedbackReproduction.prepare(source: sharedText, mode: "sample", diagnostics: "", incident: inc.id)
        let genuineBytes = Data("PK\u{03}\u{04}GENUINE-F10".utf8)
        let replacedBytes = Data("REPLACED-AFTER-RELEASE".utf8)
        win.zipWriterWithDigestForTesting = { _, dest, _, beforeCommit in
            XCTAssertTrue(beforeCommit())
            try genuineBytes.write(to: dest, options: .atomic)
            return FeedbackAttachmentClient.digest(genuineBytes)
        }
        win.afterZIPPublicationReleaseForTesting = { dest in
            try? replacedBytes.write(to: dest, options: .atomic)
        }

        var replacedResult: Result<URL, Error>?
        win.writePackageAsync(to: zipDest, package: pkg) { replacedResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { replacedResult != nil })

        if case .failure = replacedResult {
            // Expected!
        } else {
            XCTFail("F-10: Replaced ZIP must fail completion instead of reporting .success; got \(String(describing: replacedResult))")
        }
        XCTAssertNil(win.packageURL, "F-10: packageURL must be cleared so Show ZIP in Finder stays disabled")
        XCTAssertFalse(win.isShowZIPEnabledForTesting, "F-10: Show ZIP in Finder must be disabled without clicking it")

        // Positive control: unchanged ZIP succeeds and enables Show ZIP in Finder!
        let cleanDest = dir.appendingPathComponent("f10-clean.zip")
        win.afterZIPPublicationReleaseForTesting = nil
        var cleanResult: Result<URL, Error>?
        win.writePackageAsync(to: cleanDest, package: pkg) { cleanResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { cleanResult != nil })
        if case .success(let url) = cleanResult {
            XCTAssertEqual(url, cleanDest)
        } else {
            XCTFail("F-10 control: Unchanged ZIP must succeed; got \(String(describing: cleanResult))")
        }
        XCTAssertEqual(win.packageURL, cleanDest)
        XCTAssertTrue(win.isShowZIPEnabledForTesting)
    }

    // MARK: - F-11 (P2): Cancelling alternate HTML destination preserves frozen export retry notice

    @MainActor
    func testF11_CancellingAlternateHTMLDestinationRetainsFrozenRetryNotice() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f11-html", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc = dir.appendingPathComponent("doc.md")
        try "# Original".write(to: doc, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)

        let frozenHTML = "<html><body>FROZEN-SNAPSHOT-V1</body></html>"
        var writeAttempts = 0
        var writtenPayloads: [(URL, String)] = []
        coord.htmlFileWriterForTesting = { html, dest, done in
            writeAttempts += 1
            if writeAttempts == 1 {
                done(.failure(CocoaError(.fileWriteNoPermission)))
            } else {
                writtenPayloads.append((dest, html))
                done(.success(()))
            }
        }

        let retryDest = dir.appendingPathComponent("retry-out.html")
        var panelCalls = 0
        coord.htmlSavePanelProviderForTesting = { _, cb in
            panelCalls += 1
            if panelCalls == 1 {
                cb(nil) // User cancels save panel!
            } else {
                cb(retryDest)
            }
        }

        coord.writeFrozenHTMLSnapshot(
            htmlString: frozenHTML,
            to: dir.appendingPathComponent("first-out.html"),
            defaultFilename: "doc.html",
            frozenScope: coord.errorRegistry.scope,
            frozenFileURL: doc,
            frozenSettings: [:],
            frozenUILanguage: "en",
            attemptSequence: 1,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains { $0.failureKind == .exportHTML }
        })
        let notice = try XCTUnwrap(webView.subviews.compactMap({ $0 as? IncidentNotice }).first { $0.failureKind == .exportHTML })

        // First click -> save panel cancelled -> notice MUST stay mounted!
        notice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(panelCalls, 1)
        XCTAssertTrue(notice.superview === webView, "F-11: Cancelling save panel must keep frozen export retry notice mounted")

        // Change live document on disk, click retry a second time -> writes ORIGINAL frozen bytes and retires notice!
        try "# Modified After Export".write(to: doc, atomically: true, encoding: .utf8)
        notice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { writtenPayloads.count == 1 })
        XCTAssertEqual(writtenPayloads.first?.0, retryDest)
        XCTAssertEqual(writtenPayloads.first?.1, frozenHTML, "F-11: Second retry must write exact original frozen HTML")
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            !webView.subviews.compactMap({ $0 as? IncidentNotice }).contains { $0.failureKind == .exportHTML }
        }, "F-11: Notice must retire after retry write succeeds")
    }

    // MARK: - F-12 (P2): Back/Forward commands queue while canonical path is pending and replay on bind

    @MainActor
    func testF12_NativeReadingNavigationQueuesUntilCanonicalBindAndClearsOnDocumentSwitch() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f12-nav", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        try "# A".write(to: docA, atomically: true, encoding: .utf8)
        try "# B".write(to: docB, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)

        var replayedDirections: [Int] = []
        coord.readingHistoryNavigatorForTesting = { replayedDirections.append($0) }

        // While canonical path is still unresolved (`nil`), Back (-1) and Forward (+1) queue instead of being dropped!
        coord.triggerReadingNavigationForTesting(direction: -1)
        XCTAssertTrue(replayedDirections.isEmpty, "F-12: Navigation must queue until canonical path binds")

        let genA = coord.errorRegistry.scope.uuidString
        coord.triggerPendingReadingNavigationReplayForTesting(in: webView, for: docA, canonicalPath: docA.path, generation: genA)
        XCTAssertEqual(replayedDirections, [-1], "F-12: Queued Back navigation must replay once canonical path binds")

        // Repeat for Forward (+1) on docB, then switch to docA before binding -> MUST clear and NOT fire!
        coord.transitionDocumentURLForTesting(to: docB, in: webView)
        coord.triggerReadingNavigationForTesting(direction: 1)
        XCTAssertEqual(replayedDirections, [-1])
        let genB = coord.errorRegistry.scope.uuidString
        coord.triggerPendingReadingNavigationReplayForTesting(in: webView, for: docB, canonicalPath: docB.path, generation: genB)
        XCTAssertEqual(replayedDirections, [-1, 1], "F-12: Queued Forward navigation must replay once canonical path binds")

        // Superseding document switch before bind drops the stale queued command.
        coord.transitionDocumentURLForTesting(to: docA, in: webView)
        coord.triggerReadingNavigationForTesting(direction: -1)
        coord.transitionDocumentURLForTesting(to: docB, in: webView)
        coord.triggerPendingReadingNavigationReplayForTesting(in: webView, for: docB, canonicalPath: docB.path, generation: coord.errorRegistry.scope.uuidString)
        XCTAssertEqual(replayedDirections, [-1, 1], "F-12: Queued navigation must NOT replay on a superseding document")
    }

    // MARK: - F-13 (P2): Superseded Find completion must not resolve symlinks synchronously on main thread

    @MainActor
    func testF13_SupersededFindCompletionPerformsZeroBlockingSymlinkResolutionAndPreservesOtherSearch() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f13-find", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc1 = dir.appendingPathComponent("doc1.md")
        let doc2 = dir.appendingPathComponent("doc2.md")
        try "# Doc 1".write(to: doc1, atomically: true, encoding: .utf8)
        try "# Doc 2".write(to: doc2, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: doc1, rendererReady: true)

        // Register search requests for BOTH doc1 and doc2.
        let req1 = try XCTUnwrap(DocumentPositionStore.searchRequests.setIfNewer(.search, for: doc1, canonicalPath: doc1.path, arrivalSequence: nil))
        let req2 = try XCTUnwrap(DocumentPositionStore.searchRequests.setIfNewer(.search, for: doc2, canonicalPath: doc2.path, arrivalSequence: nil))
        defer {
            DocumentPositionStore.searchRequests.discard(for: doc1, id: req1, allowBlockingResolve: false)
            DocumentPositionStore.searchRequests.discard(for: doc2, id: req2, allowBlockingResolve: false)
        }

        // Exercise both success AND error completions after a newer non-search arrival removes doc1's mapping!
        for isErrorCase in [false, true] {
            let activeReq = try XCTUnwrap(DocumentPositionStore.searchRequests.setIfNewer(.search, for: doc1, canonicalPath: doc1.path, arrivalSequence: nil))
            var capturedEvalCallback: ((Any?, Error?) -> Void)?
            coord.attemptPendingSearch(
                in: webView,
                for: doc1,
                requestID: activeReq,
                canonicalPath: nil,
                evaluator: { _, cb in capturedEvalCallback = cb }
            )
            // Newer non-search arrival removes doc1's mapping while doc2 remains pending.
            DocumentPositionStore.searchRequests.discard(for: doc1, id: activeReq, canonicalPath: doc1.path, allowBlockingResolve: false)

            var blockingResolveCount = 0
            DocumentPositionStore.searchRequests.onBlockingSymlinkResolveForTesting = { _ in blockingResolveCount += 1 }
            if isErrorCase {
                capturedEvalCallback?(nil, NSError(domain: "TestFind", code: 1))
            } else {
                capturedEvalCallback?(true, nil)
            }
            XCTAssertEqual(blockingResolveCount, 0, "F-13: Superseded Find callback (isError=\(isErrorCase)) must NOT invoke blocking symlink resolution")
            XCTAssertEqual(
                DocumentPositionStore.searchRequests.peek(for: doc2, canonicalPath: doc2.path, allowBlockingResolve: false)?.id,
                req2,
                "F-13: Unrelated second document's search request must survive"
            )
        }
    }

    // MARK: - F-14 (P2): Deferred Quick Look self-test preserves original settings/probe and delivers in order

    @MainActor
    func testF14_DeferredQuickLookSelfTestDeliversInChronologicalOrderWithOriginalIncidentContext() throws {
        let prevPref = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { self.isolation.preference }
        defer { ErrorFeedback.preferenceProvider = prevPref }

        let selfTest = QuickLookSelfTest()
        selfTest.defaultsStoreForTesting = isolation.defaults
        selfTest.pollDelayForTesting = 0.01
        selfTest.cleanupTimeoutForTesting = 5.0
        selfTest.extensionInfoProviderForTesting = {
            (URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"), "1.0", "1")
        }

        isolation.preference.baseFontSize = 15
        let lock = NSLock()
        var currentStatus: Int32 = -15
        var removeCount = 0
        var runACleanupEntered = false
        let releaseRunACleanup = DispatchSemaphore(value: 0)
        let holdRunBPoll = DispatchSemaphore(value: 0)
        var runBPollCount = 0
        defer {
            releaseRunACleanup.signal()
            holdRunBPoll.signal()
        }

        selfTest.logQueryRunnerForTesting = { _ in
            let (code, waitB) = lock.withLock { () -> (Int32, Bool) in
                if currentStatus == -1 {
                    runBPollCount += 1
                    return (-1, runBPollCount == 1)
                }
                return (currentStatus, false)
            }
            if waitB { _ = holdRunBPoll.wait(timeout: .now() + 5.0) }
            return RegistrationCommandResult(status: code, output: "")
        }
        selfTest.removeDirectoryForTesting = { url in
            let n = lock.withLock { () -> Int in
                removeCount += 1
                if removeCount == 1 { runACleanupEntered = true }
                return removeCount
            }
            if n == 1 { _ = releaseRunACleanup.wait(timeout: .now() + 5.0) }
            try? FileManager.default.removeItem(at: url)
        }

        var deliveryOrder: [String] = []
        var incidentA: ErrorIncident?
        var incidentB: ErrorIncident?

        // Start Run A (fails with ETIMEDOUT at baseFontSize=15); delay A's cleanup.
        selfTest.show(presentFailure: { inc in
            deliveryOrder.append("A")
            incidentA = inc
        })
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runACleanupEntered } })

        // Start Run B (fails with ENOENT), release A's cleanup while B is running, change baseFontSize=22!
        lock.withLock { currentStatus = -1 }
        isolation.preference.baseFontSize = 22
        selfTest.show(presentFailure: { inc in
            deliveryOrder.append("B")
            incidentB = inc
        })
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runBPollCount >= 1 } && selfTest.isRunning })

        releaseRunACleanup.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.08))
        XCTAssertTrue(deliveryOrder.isEmpty, "Run A must wait while Run B is active")

        // Finish Run B -> Run A MUST present BEFORE Run B with A's ORIGINAL baseFontSize=15 and ETIMEDOUT!
        holdRunBPoll.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { deliveryOrder.count == 2 })
        XCTAssertEqual(deliveryOrder, ["A", "B"], "F-14: Deferred Run A must present in chronological order before Run B")
        let incA = try XCTUnwrap(incidentA)
        let incB = try XCTUnwrap(incidentB)
        XCTAssertEqual(incA.settings["baseFontSize"], "15", "F-14: Run A must retain its original setting at finalize time")
        XCTAssertEqual(incB.settings["baseFontSize"], "22", "F-14: Run B must reflect the later setting")
        XCTAssertTrue(incA.codes.contains { $0.code == Int(ETIMEDOUT) })
        XCTAssertTrue(incB.codes.contains { $0.code == Int(ENOENT) })
    }

    // MARK: - F-15 (P2): Unlinking or resolving issue B restores issue A's failed notification incident on banner

    @MainActor
    func testF15_RemainingNotificationFailureReportsSurvivingIssueIncidentAfterUnlinkAndRetrySuccess() throws {
        let storageDir = isolation.rootDirectory.appendingPathComponent("f15-followup", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        let storageFile = storageDir.appendingPathComponent("followup-1.json")
        isolation.defaults.set(true, forKey: "feedback.followReplies")

        let incA = UUID()
        let incB = UUID()
        let now = Date()
        let issueA = FeedbackIssue(number: 101, title: "Issue A", body: "", author: "a", createdAt: now)
        let issueB = FeedbackIssue(number: 202, title: "Issue B", body: "", author: "b", createdAt: now)
        let replyA = FeedbackReply(id: 9001, author: "alice", body: "Reply A", createdAt: now, updatedAt: now)
        let replyB = FeedbackReply(id: 9002, author: "bob", body: "Reply B", createdAt: now, updatedAt: now)
        var st = FeedbackFollowUpState()
        st.register(incident: incA, date: now)
        st.register(incident: incB, date: now)
        try st.associate(incident: incA, candidates: [issueA], manual: true, compact: false)
        try st.associate(incident: incB, candidates: [issueB], manual: true, compact: false)
        st.merge(number: 101, replies: [replyA], compact: false)
        st.merge(number: 202, replies: [replyB], compact: false)
        try JSONEncoder().encode(st).write(to: storageFile)

        let ctrl = FeedbackFollowUpController(
            file: storageFile,
            defaults: isolation.defaults,
            attachmentJobsProvider: { [] },
            sharedPreference: isolation.preference
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrl.state.reports.count == 2 })
        ctrl.confirmUnlinkIssueForTesting = { _, _ in true }

        var pendingCallbacks: [Int: (Error?) -> Void] = [:]
        ctrl.notificationAdder = { req, cb in
            if req.identifier == "issue-101" {
                pendingCallbacks[101] = cb
            } else if req.identifier == "issue-202" {
                pendingCallbacks[202] = cb
            }
        }

        // Fail A (code 1111), then fail B (code 2222) -> banner currently points to B, A is saved in per-issue map.
        ctrl.notifyNewReplies()
        XCTAssertNotNil(pendingCallbacks[101])
        XCTAssertNotNil(pendingCallbacks[202])

        pendingCallbacks[101]?(NSError(domain: "NotifyTest", code: 1111))
        XCTAssertTrue(waitUntil { ctrl.scopedFailures[.notificationDelivery]?.incident.codes.contains { $0.code == 1111 } == true })
        let capturedIncidentAID = try XCTUnwrap(ctrl.scopedFailures[.notificationDelivery]?.incident.id)

        pendingCallbacks[202]?(NSError(domain: "NotifyTest", code: 2222))
        XCTAssertTrue(waitUntil { ctrl.scopedFailures[.notificationDelivery]?.incident.codes.contains { $0.code == 2222 } == true })

        // Unlink B -> remaining banner MUST immediately switch back to A's exact incident ID and code 1111!
        var unlinked: Bool?
        ctrl.unlinkIssue(for: incB, expectedIssueNumber: 202) { unlinked = $0 }
        XCTAssertTrue(waitUntil { unlinked == true })

        let remainingBanner = try XCTUnwrap(ctrl.scopedFailures[.notificationDelivery])
        XCTAssertEqual(remainingBanner.incident.id, capturedIncidentAID, "F-15: Remaining failure must report issue A's incident ID after B is unlinked")
        XCTAssertTrue(remainingBanner.incident.codes.contains { $0.code == 1111 }, "F-15: Remaining failure must preserve issue A's error code 1111")

        // Also test retry-success path: fresh controller with A and C -> fail A then C -> succeed C on retry -> banner reverts to A, clears only when A succeeds!
        let storageFile2 = storageDir.appendingPathComponent("followup-2.json")
        let incC = UUID()
        let issueC = FeedbackIssue(number: 303, title: "Issue C", body: "", author: "c", createdAt: now)
        let replyC = FeedbackReply(id: 9003, author: "carol", body: "Reply C", createdAt: now, updatedAt: now)
        var st2 = FeedbackFollowUpState()
        st2.register(incident: incA, date: now)
        st2.register(incident: incC, date: now)
        try st2.associate(incident: incA, candidates: [issueA], manual: true, compact: false)
        try st2.associate(incident: incC, candidates: [issueC], manual: true, compact: false)
        st2.merge(number: 101, replies: [replyA], compact: false)
        st2.merge(number: 303, replies: [replyC], compact: false)
        try JSONEncoder().encode(st2).write(to: storageFile2)

        let ctrl2 = FeedbackFollowUpController(
            file: storageFile2,
            defaults: isolation.defaults,
            attachmentJobsProvider: { [] },
            sharedPreference: isolation.preference
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrl2.state.reports.count == 2 })
        pendingCallbacks.removeAll()
        ctrl2.notificationAdder = { req, cb in
            if req.identifier == "issue-101" { pendingCallbacks[101] = cb }
            if req.identifier == "issue-303" { pendingCallbacks[303] = cb }
        }
        ctrl2.notifyNewReplies()
        pendingCallbacks[101]?(NSError(domain: "NotifyTest", code: 1111))
        XCTAssertTrue(waitUntil { ctrl2.scopedFailures[.notificationDelivery]?.incident.codes.contains { $0.code == 1111 } == true })
        let incidentA2ID = try XCTUnwrap(ctrl2.scopedFailures[.notificationDelivery]?.incident.id)
        pendingCallbacks[303]?(NSError(domain: "NotifyTest", code: 3333))
        XCTAssertTrue(waitUntil { ctrl2.scopedFailures[.notificationDelivery]?.incident.codes.contains { $0.code == 3333 } == true })

        // Retry: C succeeds, A stays failed -> banner reverts to A's incident!
        pendingCallbacks.removeAll()
        ctrl2.notifyNewReplies()
        pendingCallbacks[303]?(nil)
        XCTAssertTrue(waitUntil { ctrl2.scopedFailures[.notificationDelivery]?.incident.id == incidentA2ID })

        // Now A succeeds too -> banner clears completely!
        pendingCallbacks[101]?(nil)
        XCTAssertTrue(waitUntil { ctrl2.scopedFailures[.notificationDelivery] == nil })
    }

    // MARK: - F-16 (P3): CLI PDF preserved-conflict stderr recovery instructions are localized across all 6 languages

    @MainActor
    func testF16_CLIPreservedConflictStderrMessageIsLocalizedAcrossAllSixLanguagesAndRoutes() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f16-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inURL = dir.appendingPathComponent("doc.md")
        let outURL = dir.appendingPathComponent("out.pdf")
        let hiddenPreserved = dir.appendingPathComponent(".flux-hidden-f16.pdf")
        let visiblePreserved = dir.appendingPathComponent("out-conflict.pdf")
        try "# hi".write(to: inURL, atomically: true, encoding: .utf8)
        try Data("hidden".utf8).write(to: hiddenPreserved)
        try Data("visible".utf8).write(to: visiblePreserved)

        let expectedPrefixByLocale: [String: String] = [
            "en": "Error: Another save changed",
            "zh-Hans": "错误：PDF 导出期间另一项保存修改了",
            "de": "Fehler: Ein anderer Speichervorgang hat",
            "es": "Error: Otro guardado modificó",
            "fr": "Erreur : Un autre enregistrement a modifié",
            "ar": "خطأ: غيّرت عملية حفظ أخرى",
        ]

        for (lang, expectedPrefix) in expectedPrefixByLocale {
            for isHidden in [true, false] {
                for useTimeoutRoute in [true, false] {
                    let preserved = isHidden ? hiddenPreserved : visiblePreserved
                    var cliExit: Int32?
                    var cliMsg: String?
                    var cliReport: String?
                    let exporter = CLIExporter(
                        rawInputPath: inURL.path,
                        rawOutputPath: outURL.path,
                        timeoutSeconds: 2.0,
                        exitHandler: { cliExit = $0 }
                    )
                    exporter.messageOutputHandlerForTesting = { cliMsg = $0 }
                    exporter.reportOutputHandlerForTesting = { cliReport = $0 }
                    exporter.precomputeLocalizationForTesting(languagePreference: lang)

                    let conflict = PDFPublicationArbiter.PreservedConflict(url: preserved, isHidden: isHidden)
                    if useTimeoutRoute {
                        let arbiter = PDFPublicationArbiter()
                        XCTAssertTrue(arbiter.tryBeginCommit())
                        XCTAssertTrue(arbiter.finishCommit(succeeded: false, preservedConflict: conflict))
                        exporter.installActivePrintForTesting(arbiter: arbiter, cancelPrint: {})
                        exporter.triggerTimeoutForTesting()
                    } else {
                        exporter.triggerNormalPreservedConflictCompletionForTesting(conflict)
                    }

                    XCTAssertTrue(waitUntil(timeout: 5.0) { cliExit != nil })
                    XCTAssertEqual(cliExit, 1)
                    let stderrMsg = try XCTUnwrap(cliMsg)
                    XCTAssertTrue(
                        stderrMsg.contains(expectedPrefix),
                        "F-16: Expected localized prefix '\(expectedPrefix)' for lang=\(lang) hidden=\(isHidden) timeout=\(useTimeoutRoute); got: \(stderrMsg)"
                    )
                    XCTAssertTrue(stderrMsg.contains(outURL.path), "Exact destination path must appear on local stderr")
                    XCTAssertTrue(stderrMsg.contains(preserved.path), "Exact preserved path must appear on local stderr")
                    if lang != "en" {
                        XCTAssertFalse(
                            stderrMsg.contains("Error: Another save changed"),
                            "F-16: Non-English locale '\(lang)' must not fall back to literal English instructions"
                        )
                    }
                    if let report = cliReport {
                        XCTAssertFalse(report.contains(outURL.path), "Sanitized report must never leak destination path")
                        XCTAssertFalse(report.contains(preserved.path), "Sanitized report must never leak preserved path")
                    }
                }
            }
        }
    }
}
