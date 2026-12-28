import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 40 Wave R40-3 (Host App & CLI: F-01..F-13 + role-aware CLI capture).
final class Round40HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r40-host")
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
            FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
            FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
            FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
            FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
            FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
            FeedbackMaterialWindow.oversizedCloseAlertPresenterForTesting = nil
            FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
            FeedbackMaterialWindow.resourceBudgetProbeForTesting = nil
            FeedbackMaterialWindow.maxConcurrentZIPPreparesForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveLockTimeoutForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = nil
            GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            GeneralFeedbackDraftStore.shared.reset()
        }
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        WindowAccessor.startupPersistenceSettlementDelayForTesting = nil
        WindowAccessor.framePersistenceHandlerForTesting = nil
        WindowAccessor.canonicalPathResolverForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makePreservedState(
        id: UUID = UUID(),
        liveParentOwnerSnapshotID: UUID? = nil,
        sample: String = "",
        notes: String = "",
        textRev: UInt64 = 1,
        includeDiagnostics: Bool = true,
        diagRev: UInt64 = 1,
        explicitDiag: Bool = false,
        userEditedDiag: Bool = false,
        customDiag: String? = nil,
        diagContentRev: UInt64 = 0,
        notesCopiedFromParent: Bool = true,
        alternates: [FeedbackMaterialWindow.RetainedConflictSnapshot] = []
    ) -> FeedbackMaterialWindow.PreservedMaterialState {
        FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: id,
            liveParentOwnerSnapshotID: liveParentOwnerSnapshotID,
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
            textEditRevision: textRev,
            notesCopiedFromParent: notesCopiedFromParent,
            alternateSnapshot: alternates.first,
            additionalAlternates: Array(alternates.dropFirst())
        )
    }

    // MARK: - F-01 (P0): Save Oldest Draft preserves Keep Both independent note before AND after Switch Saved Draft

    @MainActor
    func testF01_SaveOldestDraftPreservesKeepBothIndependentNoteBeforeAndAfterSwitching() throws {
        for switchToB in [false, true] {
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            let sub = isolation.rootDirectory.appendingPathComponent("f01-\(switchToB ? "after" : "before")", isDirectory: true)
            let spillDir = sub.appendingPathComponent("spills", isDirectory: true)
            try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
            FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

            let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
            store.includeDiagnostics = false
            store.notes = "LIVE_PARENT_NOTE_A_REV10"
            // Advance parent note revision above B's revision 5.
            for _ in 0..<10 {
                _ = ErrorFeedback.nextEditRevision(for: store.trackingIncident.id)
            }
            store.notes = "LIVE_PARENT_NOTE_A_REV10_FINAL"
            let oldestID = store.trackingIncident.id
            let parentRev = store.notesEditRevision
            XCTAssertGreaterThan(parentRev, 5)

            // Seed disk version B with independent note at revision 5 and different sample, identical diagnostics, no resources.
            let stateB = makePreservedState(
                sample: "INDEPENDENT_SAMPLE_B",
                notes: "INDEPENDENT_KEEP_BOTH_NOTE_B_REV5",
                textRev: 5,
                includeDiagnostics: false,
                diagRev: store.diagnosticsEditRevision,
                explicitDiag: false,
                userEditedDiag: false,
                customDiag: nil,
                diagContentRev: store.diagnosticsContentRevision
            )
            try JSONEncoder().encode(stateB).write(to: spillDir.appendingPathComponent("\(oldestID.uuidString).json"))

            var failProbe = true
            FeedbackMaterialWindow.spillFileReaderForTesting = { url in
                if failProbe { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                return try Data(contentsOf: url)
            }
            let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
            FeedbackMaterialWindow.registerRetainedForTesting(matWin)
            if let w = matWin.window { openedWindows.append(w) }
            XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting && matWin.hasProtectedUnreadableSpillForTesting })
            matWin.setSourceTextForTesting("LIVE_SAMPLE_A")

            failProbe = false
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
            matWin.clickRetrySpillRestoreForTesting()
            XCTAssertTrue(waitUntil {
                !matWin.isSpillRestoreInFlightForTesting
                    && !matWin.isSpillSaveInFlightForTesting
                    && !matWin.hasSpillConflictForTesting
                    && matWin.isSwitchAlternateSnapshotVisibleForTesting
            })

            if switchToB {
                matWin.switchToAlternateSnapshotForTesting()
                XCTAssertEqual(matWin.editorTextForTesting, "INDEPENDENT_SAMPLE_B")
            }

            // Archive parent + 9 fillers so target is oldest at the 10-draft limit, leaving editor open!
            for i in 1...10 {
                store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
                store.notes = "Filler draft \(i)"
            }
            XCTAssertEqual(store.oldestEvictableDraftIfStartingNewReport?.id, oldestID)

            let exportURL = sub.appendingPathComponent("oldest-export.md")
            store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
            store.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL }
            var completed = false
            store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
                if ok { completed = true }
            }
            XCTAssertTrue(waitUntil(timeout: 5.0) { completed })
            XCTAssertTrue(waitUntil(timeout: 5.0) { !FeedbackMaterialWindow.hasPendingSpillSaves })

            let exported = try String(contentsOf: exportURL, encoding: .utf8)
            XCTAssertTrue(exported.contains("LIVE_PARENT_NOTE_A_REV10_FINAL"), "F-01 (switch=\(switchToB)): parent note A must survive")
            XCTAssertTrue(exported.contains("INDEPENDENT_KEEP_BOTH_NOTE_B_REV5"), "F-01 (switch=\(switchToB)): Keep Both independent note B must survive")
            XCTAssertTrue(exported.contains("INDEPENDENT_SAMPLE_B"), "F-01 (switch=\(switchToB)): sample B must survive")
            XCTAssertTrue(exported.contains("LIVE_SAMPLE_A"), "F-01 (switch=\(switchToB)): sample A must survive")
        }
    }

    // MARK: - F-02 (P1): Corrupt snapshotByteSize (negative / Int.max) never traps; legitimate >32 MiB snapshot passes

    @MainActor
    func testF02_InvalidSnapshotByteSizesIsolateCleanlyAndLegitimateOver32MiBSucceeds() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f02-failed", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = dir

        // 1. Index records with Int.max and -1 alongside short readable files -> isolate as corrupted without trapping!
        let idMax = UUID()
        let idNeg = UUID()
        let idMarkerMax = UUID()
        let idMarkerNeg = UUID()
        let shortPayload = Data("Incident: \(idMax.uuidString)\nShort readable payload\n".utf8)
        let shortDigest = FeedbackAttachmentClient.digest(shortPayload)
        for (uid, gen) in [(idMax, 1), (idNeg, 1), (idMarkerMax, 1), (idMarkerNeg, 1)] {
            try shortPayload.write(to: dir.appendingPathComponent("failed-save-\(uid.uuidString)-g\(gen).md"))
        }

        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [
                [
                    "id": idMax.uuidString,
                    "originIncidentID": idMax.uuidString,
                    "originNotesRevision": 1,
                    "originDiagnosticsRevision": 1,
                    "originDiagnosticsContentRevision": 0,
                    "originSaveRequestID": 1,
                    "snapshotDigestSHA256": shortDigest,
                    "snapshotByteSize": Int.max,
                    "spilledFilename": "failed-save-\(idMax.uuidString)-g1.md",
                    "storageGeneration": 1,
                    "metadataRevision": 1,
                    "defaultFilename": "max.md",
                    "isArchivedOldestDraft": false,
                    "needsMaterialReassembly": false,
                    "materialsDriftDetected": false,
                    "includeFailureDiagnostics": true,
                    "isOverflow": false,
                ],
                [
                    "id": idNeg.uuidString,
                    "originIncidentID": idNeg.uuidString,
                    "originNotesRevision": 1,
                    "originDiagnosticsRevision": 1,
                    "originDiagnosticsContentRevision": 0,
                    "originSaveRequestID": 1,
                    "snapshotDigestSHA256": shortDigest,
                    "snapshotByteSize": -1,
                    "spilledFilename": "failed-save-\(idNeg.uuidString)-g1.md",
                    "storageGeneration": 1,
                    "metadataRevision": 1,
                    "defaultFilename": "neg.md",
                    "isArchivedOldestDraft": false,
                    "needsMaterialReassembly": false,
                    "materialsDriftDetected": false,
                    "includeFailureDiagnostics": true,
                    "isOverflow": false,
                ],
            ],
            "retiredEntries": [],
        ]
        try JSONSerialization.data(withJSONObject: indexObj)
            .write(to: dir.appendingPathComponent("failed-saves-index.json"))

        // Pending ownership markers with Int.max and -1 -> isolated cleanly without trapping!
        for (uid, badSize) in [(idMarkerMax, Int.max), (idMarkerNeg, -1)] {
            let markerObj: [String: Any] = [
                "version": 1,
                "id": uid.uuidString,
                "spilledFilename": "failed-save-\(uid.uuidString)-g1.md",
                "storageGeneration": 1,
                "snapshotByteSize": badSize,
                "snapshotDigestSHA256": shortDigest,
                "ownerPID": 999999,
            ]
            try JSONSerialization.data(withJSONObject: markerObj)
                .write(to: dir.appendingPathComponent(".pending-spill-\(uid.uuidString)-g1.json"))
        }

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var done = false
        store.reconcilePersistedFailedSavesOnLaunch { done = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { done })

        XCTAssertEqual(store.failedReportSaves.first(where: { $0.id == idMax })?.snapshotCorrupted, true,
                       "F-02: Int.max index entry must be quarantined as corrupted instead of trapping")
        XCTAssertEqual(store.failedReportSaves.first(where: { $0.id == idNeg })?.snapshotCorrupted, true,
                       "F-02: Negative index entry must be quarantined as corrupted instead of trapping")
        XCTAssertTrue(store.hasCorruptedFailedSaveWarning)

        // 2. Legitimate >32 MiB snapshot (33 MiB) verifies and reconciles cleanly!
        let largeDir = isolation.rootDirectory.appendingPathComponent("f02-large", isDirectory: true)
        try FileManager.default.createDirectory(at: largeDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = largeDir

        let idLarge = UUID()
        let largeSize = (32 * 1024 * 1024) + 65536
        var largeBytes = Data("Incident: \(idLarge.uuidString)\n".utf8)
        largeBytes.append(Data(repeating: 0x41, count: largeSize - largeBytes.count))
        let largeDigest = FeedbackAttachmentClient.digest(largeBytes)
        let largeFilename = "failed-save-\(idLarge.uuidString)-g1.md"
        try largeBytes.write(to: largeDir.appendingPathComponent(largeFilename))

        let largeIndex: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": idLarge.uuidString,
                "originIncidentID": idLarge.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 0,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": largeDigest,
                "snapshotByteSize": largeBytes.count,
                "spilledFilename": largeFilename,
                "storageGeneration": 1,
                "metadataRevision": 1,
                "defaultFilename": "large.md",
                "isArchivedOldestDraft": false,
                "needsMaterialReassembly": false,
                "materialsDriftDetected": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false,
            ]],
            "retiredEntries": [],
        ]
        try JSONSerialization.data(withJSONObject: largeIndex)
            .write(to: largeDir.appendingPathComponent("failed-saves-index.json"))

        let largeStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var largeDone = false
        largeStore.reconcilePersistedFailedSavesOnLaunch { largeDone = true }
        XCTAssertTrue(waitUntil(timeout: 10.0) { largeDone })
        let recoveredLarge = try XCTUnwrap(largeStore.failedReportSaves.first(where: { $0.id == idLarge }))
        XCTAssertFalse(recoveredLarge.snapshotCorrupted, "F-02: Valid >32 MiB snapshot must verify cleanly")
    }

    // MARK: - F-03 (P1): Retrying quit revalidates backing file under lock (intact / absent / externally modified)

    @MainActor
    func testF03_RetryQuitRevalidatesBackingFileAcrossIntactAbsentAndDivergentCases() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f03-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let inc = ErrorIncident(kind: .general, source: .app)
        let id = inc.id

        // Quit #1 saves notes-only draft cleanly, then quit is cancelled.
        XCTAssertTrue(FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: "SOLE_IN_MEMORY_NOTES",
            notesEditRevision: 2,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil
        ))
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        let files1 = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(files1.count, 1)
        let intactRev = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: files1[0]))

        // Case A (Intact): Quit #2 with unchanged parent reuses intact file without rewriting.
        XCTAssertTrue(FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: "SOLE_IN_MEMORY_NOTES",
            notesEditRevision: 2,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil
        ))
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        let filesIntact = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(filesIntact.count, 1)
        XCTAssertEqual(PrivateFileWriter.lstatRevision(at: filesIntact[0]), intactRev,
                       "F-03: Intact backing file must be reused without rewriting")

        // Case B (Absent): Recovery file disappears before Quit #3 -> unchanged parent MUST save again!
        try FileManager.default.removeItem(at: filesIntact[0])
        XCTAssertTrue(FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: "SOLE_IN_MEMORY_NOTES",
            notesEditRevision: 2,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil
        ))
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        let filesRewritten = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(filesRewritten.count, 1, "F-03: Missing recovery file must be saved again on retry quit")
        let decodedRewritten = try JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: Data(contentsOf: filesRewritten[0]))
        XCTAssertEqual(decodedRewritten.notes, "SOLE_IN_MEMORY_NOTES")

        // Case C (Divergent): Backing file externally changed before Quit #4 -> preserves divergent copy AND writes notes to new file!
        let external = makePreservedState(sample: "EXTERNAL_SAMPLE", notes: "EXTERNAL_NOTES", textRev: 99)
        try JSONEncoder().encode(external).write(to: filesRewritten[0], options: .atomic)
        XCTAssertTrue(FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: "SOLE_IN_MEMORY_NOTES",
            notesEditRevision: 2,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil
        ))
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        let filesDivergent = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(filesDivergent.count, 2, "F-03: Externally modified backing file must be preserved alongside saved notes")
        let allNotes = try Set(filesDivergent.map {
            try JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: Data(contentsOf: $0)).notes
        })
        XCTAssertEqual(allNotes, Set(["EXTERNAL_NOTES", "SOLE_IN_MEMORY_NOTES"]))
    }

    // MARK: - F-04 (P1): Failed memory eviction stays retryable on quit once storage recovers

    @MainActor
    func testF04_FailedMemoryEvictionRetriesCleanlyOnQuitAndRecoversExactRevision() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f04-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        // Tiny budget so closing a second edited window evicts the first!
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 4096

        let inc1 = ErrorIncident(kind: .mermaid, source: .app)
        let inc2 = ErrorIncident(kind: .typst, source: .app)
        let body1 = "EVICTED_REVISION_ONE_" + String(repeating: "A", count: 2500)
        let body2 = "TRIGGER_EVICTION_TWO_" + String(repeating: "B", count: 2500)

        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        if let w = win1.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting })
        win1.setSourceTextForTesting(body1)
        win1.window?.isReleasedWhenClosed = false
        win1.window?.close()
        XCTAssertTrue(FeedbackMaterialWindow.hasClosedPreservedState(for: inc1.id))

        // Fail eviction writes while closing win2!
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        if let w = win2.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting })
        win2.setSourceTextForTesting(body2)
        win2.window?.isReleasedWhenClosed = false
        win2.window?.close()

        // Eviction write failed -> inc1 restored to RAM AND unresolved failure active.
        XCTAssertTrue(waitUntil {
            FeedbackMaterialWindow.hasUnresolvedSpillFailures
                && FeedbackMaterialWindow.hasClosedPreservedState(for: inc1.id)
        })

        // Storage recovers! Quit pass MUST retry inc1 (and inc2), clear unresolved failures, and persist exact revision!
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        let batchID = FeedbackMaterialWindow.persistClosedPreservedMaterialsOnTermination()
        XCTAssertNotNil(batchID)
        var quitOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 5.0) { ok in
            quitOK = ok
        }
        XCTAssertTrue(waitUntil { quitOK != nil })
        XCTAssertEqual(quitOK, true, "F-04: Recovered quit must flush failed evicted entry and approve clean quit")
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures)

        var recovered: FeedbackMaterialWindow.PreservedMaterialState?
        FeedbackMaterialWindow.readRecoveredDraftStateAsync(for: inc1.id) { state in
            recovered = state
        }
        XCTAssertTrue(waitUntil { recovered != nil })
        XCTAssertEqual(recovered?.sampleSlot.text, body1, "F-04: Exact evicted revision must recover from disk")
    }

    // MARK: - F-05 (P1): --reconcile-editor-state accepts valid >256 KiB..2 MiB schema-2 ledger and rejects invalid / >2 MiB

    func testF05_ReconcileEditorStateAcceptsValid300KiBSchema2LedgerAndRejectsInvalidOrOver2MiB() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f05-ledger", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")

        // Build a valid ~340 KiB schema-2 active ledger with long preDisplayOrder and editorsRestored=false.
        let longOrder = (0..<9000).map { "com.example.quicklook.plugin.\(String(format: "%06d", $0))" }
        let valid300KiB: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex",
            "editorsRestored": false,
            "preEditors": ["net.daringfireball.markdown": "com.example.PriorEditor"],
            "preEditorRoles": [
                "net.daringfireball.markdown": [
                    "all": "com.example.PriorEditor",
                    "viewer": "com.example.PriorViewer",
                    "editor": "com.example.PriorEditor",
                ]
            ],
            "preDisplayOrder": longOrder,
            "hasPreDisplayOrder": true,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "displayOrderObservedComplete": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "userHasOrderedObservedComplete": false,
            "priorPluginElection": "unknown",
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "unknown",
        ]
        let valid300Data = try JSONSerialization.data(withJSONObject: valid300KiB)
        XCTAssertGreaterThan(valid300Data.count, QuickLookRegistration.maxLedgerBytes)
        XCTAssertLessThan(valid300Data.count, 2 * 1024 * 1024)
        let valid300URL = dir.appendingPathComponent("ledger-300k.json")
        try valid300Data.write(to: valid300URL)

        var live = QuickLookRegistration.EditorRoleHandlers(
            all: "com.xykong.Markdown",
            viewer: "com.xykong.Markdown",
            editor: "com.xykong.Markdown"
        )
        let outcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: valid300URL,
            currentEditorProvider: { _ in live.all },
            roleHandlersProvider: { _ in live },
            setRoleHandlerProvider: { _, role, bundleID in
                if role == .all { live.all = bundleID; live.viewer = bundleID; live.editor = bundleID }
                if role == .viewer { live.viewer = bundleID }
                if role == .editor { live.editor = bundleID }
                return noErr
            }
        )
        XCTAssertEqual(outcome, .succeeded, "F-05: Valid 300 KiB schema-2 ledger must reconcile and restore handlers")
        XCTAssertEqual(live.editor, "com.example.PriorEditor")
        XCTAssertEqual(live.viewer, "com.example.PriorViewer")

        // Reject invalid >256 KiB schema-2 ledger (missing required v2 fields).
        let invalid300: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "preDisplayOrder": longOrder,
        ]
        let invalid300URL = dir.appendingPathComponent("invalid-300k.json")
        try JSONSerialization.data(withJSONObject: invalid300).write(to: invalid300URL)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: invalid300URL),
            .failed(stage: "reconcile-read-baseline", reason: .operationFailed)
        )

        // Reject valid schema-2 ledger exceeding 2 MiB.
        var over2MiB = valid300KiB
        over2MiB["preDisplayOrder"] = (0..<60000).map { "com.example.quicklook.plugin.\(String(format: "%06d", $0))" }
        let over2MiBData = try JSONSerialization.data(withJSONObject: over2MiB)
        XCTAssertGreaterThan(over2MiBData.count, 2 * 1024 * 1024)
        let over2MiBURL = dir.appendingPathComponent("over-2m.json")
        try over2MiBData.write(to: over2MiBURL)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: over2MiBURL),
            .failed(stage: "reconcile-read-baseline", reason: .operationFailed)
        )
    }

    // MARK: - F-06 (P2): Dismissing failed report retires BOTH indexed and pending replacement files

    @MainActor
    func testF06_DismissingFailedReportRetiresBothIndexedAndPendingReplacementFiles() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f06-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "DISMISSED_REPORT_BODY_F06"
        let dest = isolation.rootDirectory.appendingPathComponent("dest-f06.md")

        // 1. Fail save #1 -> creates indexed g1 payload.
        var done1 = false
        store.saveReportAsyncDetailed(
            to: dest,
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _, _ in done1 = true }
        )
        XCTAssertTrue(waitUntil { done1 && !store.hasPendingRecoveryPersistence })
        XCTAssertEqual(store.failedReportSaves.count, 1)
        let rowID = store.failedReportSaves[0].id
        let g1URL = try XCTUnwrap(store.failedReportSaves[0].spilledSnapshotURL)

        // 2. Lose g1 on disk, then fail save #2 with replacement g2 write succeeding while index write FAILS once!
        try FileManager.default.removeItem(at: g1URL)
        var failIndexOnce = true
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { data, url in
            if failIndexOnce {
                failIndexOnce = false
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try PrivateFileWriter.writeAtomic(data, to: url)
        }
        var done2 = false
        store.saveReportAsyncDetailed(
            to: dest,
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _, _ in done2 = true }
        )
        XCTAssertTrue(waitUntil {
            done2 && store.failedReportSaves.first(where: { $0.id == rowID })?.pendingUnindexedSpillURL != nil
        })
        let rowAfterFail = try XCTUnwrap(store.failedReportSaves.first(where: { $0.id == rowID }))
        let g2URL = try XCTUnwrap(rowAfterFail.pendingUnindexedSpillURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: g2URL.path))

        // 3. Dismiss the failed report -> MUST remove g2 AND retire both generations so relaunch does NOT resurrect it!
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
        var dismissed = false
        store.dismissFailedReportSave(rowID) { dismissed = true }
        XCTAssertTrue(waitUntil { dismissed && !store.hasPendingRecoveryPersistence })
        XCTAssertFalse(FileManager.default.fileExists(atPath: g2URL.path), "F-06: Replacement payload g2 must be removed on dismiss")

        // 4. Simulate relaunch reconciliation -> neither payload nor row returns!
        let relaunched = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconDone = false
        relaunched.reconcilePersistedFailedSavesOnLaunch { reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })
        XCTAssertTrue(relaunched.failedReportSaves.isEmpty, "F-06: Dismissed report must NEVER return after relaunch")
    }

    // MARK: - F-07 (P2): Standalone .mmd packages as document.mmd with Mermaid metadata in BOTH Preview and Source views

    @MainActor
    func testF07_StandaloneMermaidPackagesAsMermaidInBothPreviewAndSourceViewsWithOffsetsOnlyInPreview() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-mmd", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mmdURL = dir.appendingPathComponent("diagram.mmd")
        let mmdSource = "graph TD\n    A --> B\n    B --> C\n"
        try mmdSource.write(to: mmdURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView

        for viewMode in [ViewMode.source, ViewMode.preview] {
            let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
            coord.currentWebView = webView
            var rendered = false
            coord.renderJavaScriptEvaluatorForTesting = { _, cb in
                rendered = true
                cb(.success(["status": "completed"]))
            }
            coord.simulateRendererReadyForTesting()
            coord.render(
                webView: webView,
                content: mmdSource,
                fileURL: mmdURL,
                viewMode: viewMode,
                appearanceMode: .light,
                baseFontSize: 14,
                enableMermaid: true,
                enableKatex: true,
                enableEmoji: true,
                enableTypst: true,
                codeHighlightTheme: "default",
                collapseBlockquotesByDefault: false,
                showLineNumbers: true,
                showCopyButtons: true,
                nativeToolbarWidth: 296
            )
            XCTAssertTrue(waitUntil { rendered })

            var presentedDraft: IncidentDraft?
            ErrorFeedback.materialPresenter = { draft in presentedDraft = draft }
            let gen = coord.errorRegistry.scope.uuidString
            let errKind = viewMode == .source ? "source" : "mermaid"
            coord.errorRegistry.handle([
                "action": "record",
                "kind": errKind,
                "generation": gen,
                "id": "1",
                "reason": "operationFailed",
                "lineStart": 2,
                "lineEnd": 3,
            ])
            coord.errorRegistry.handle([
                "action": "materials",
                "kind": errKind,
                "generation": gen,
                "id": "1",
                "reason": "operationFailed",
                "lineStart": 2,
                "lineEnd": 3,
            ])

            let draft = try XCTUnwrap(presentedDraft, "F-07 (\(viewMode)): materials draft must be presented")
            let ctx = try XCTUnwrap(draft.materialContext)
            XCTAssertEqual(ctx.sourceFormat, .mermaid, "F-07 (\(viewMode)): standalone .mmd must keep .mermaid format")

            let pkg = try FeedbackReproduction.prepare(
                source: try XCTUnwrap(ctx.document),
                mode: "document",
                diagnostics: "",
                incident: draft.incident.id,
                originalURL: ctx.originalURL,
                resources: [],
                provenance: ctx.provenance,
                sourceFormat: ctx.sourceFormat,
                windowScope: ctx.windowScope,
                startLineOffset: ctx.startLineOffset,
                startLineUnknown: ctx.startLineUnknown
            )
            XCTAssertTrue(pkg.entries.contains { $0.name == "document.mmd" }, "F-07 (\(viewMode)): ZIP must contain document.mmd")
            XCTAssertFalse(pkg.entries.contains { $0.name == "document.md" }, "F-07 (\(viewMode)): ZIP must NOT misname .mmd as document.md")
            let manifestEntry = try XCTUnwrap(pkg.entries.first { $0.name == "manifest.json" })
            let manifestJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: manifestEntry.data) as? [String: Any])
            XCTAssertEqual(manifestJSON["sourceFormat"] as? String, "mermaid")

            // Wrapper line offsets apply ONLY in Preview (where virtual ```mermaid wrapper lines exist)!
            if viewMode == .preview {
                // In Preview, lines 2..3 map back to raw lines 1..2 ("graph TD\n    A --> B").
                XCTAssertTrue(ctx.sample?.contains("graph TD") == true, "F-07 (preview): wrapper offset must map line 2 back to line 1")
            } else {
                // In Source view, lines 2..3 map directly to raw lines 2..3 ("    A --> B\n    B --> C").
                XCTAssertTrue(ctx.sample?.contains("B --> C") == true, "F-07 (source): Source view must NOT subtract virtual wrapper lines")
            }
        }
    }

    // MARK: - F-08 (P2): Parent note edit or diagnostics toggle during slow Save Report triggers earlier-snapshot warning

    @MainActor
    func testF08_SaveReportDetectsMidWriteParentNotesEditAndDiagnosticsToggle() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f08", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        enum EditScenario { case parentNotes, toggleDiagnostics, unchanged }
        for scenario in [EditScenario.parentNotes, .toggleDiagnostics, .unchanged] {
            let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
            store.notes = "INITIAL_NOTES_F08"
            store.includeDiagnostics = true
            let id = store.trackingIncident.id
            ErrorFeedback.liveGeneralDraftSnapshotProvider = { requested in
                requested == id ? store.makeMaterialDraft() : nil
            }

            let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
            FeedbackMaterialWindow.registerRetainedForTesting(matWin)
            if let w = matWin.window { openedWindows.append(w) }
            XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })

            let outURL = dir.appendingPathComponent("report-\(scenario).md")
            matWin.savePlainTextDestinationProviderForTesting = { outURL }
            let writerEntered = DispatchSemaphore(value: 0)
            let releaseWriter = DispatchSemaphore(value: 0)
            matWin.plainTextFileWriterForTesting = { text, url in
                writerEntered.signal()
                _ = releaseWriter.wait(timeout: .now() + 5.0)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }

            var saveFinished = false
            matWin.saveReportDraftForTesting { _ in saveFinished = true }
            XCTAssertEqual(writerEntered.wait(timeout: .now() + 3.0), .success)

            switch scenario {
            case .parentNotes:
                store.notes = "EDITED_WHILE_SAVING_F08"
            case .toggleDiagnostics:
                matWin.setIncludeDiagnosticsForTesting(false)
            case .unchanged:
                break
            }

            releaseWriter.signal()
            XCTAssertTrue(waitUntil(timeout: 5.0) { saveFinished })

            if scenario == .unchanged {
                XCTAssertEqual(matWin.statusTextForTesting, ErrorFeedback.text("Saved report copy locally."))
            } else {
                XCTAssertEqual(
                    matWin.statusTextForTesting,
                    ErrorFeedback.text("Saved previous draft snapshot locally. Current edits are not in that file."),
                    "F-08 (\(scenario)): Mid-write edit must warn that saved copy is an earlier snapshot"
                )
            }
            matWin.window?.isReleasedWhenClosed = false
            matWin.window?.close()
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        }
    }

    // MARK: - F-09 (P2): Manual text/report save & spill failures capture .fileSave (not .fileRead) preserving stage

    @MainActor
    func testF09_WriteAndSpillFailuresCaptureFileSaveIncidentAndGuidance() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Manual plain-text save failure -> .fileSave + "material-plain-save".
        let inc1 = ErrorIncident(kind: .general, source: .app)
        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        if let w = win1.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting })
        win1.setSourceTextForTesting("Sample text to save")
        win1.savePlainTextDestinationProviderForTesting = { dir.appendingPathComponent("plain-fail.md") }
        win1.plainTextFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        var plainDone = false
        win1.savePlainTextDraftForTesting { _ in plainDone = true }
        XCTAssertTrue(waitUntil { plainDone })
        let plainIncident = try XCTUnwrap(win1.lastFailureIncidentForTesting)
        XCTAssertEqual(plainIncident.kind, .fileSave)
        XCTAssertEqual(plainIncident.stage, "material-plain-save")
        XCTAssertEqual(plainIncident.displayTitle, "File could not be saved")
        XCTAssertTrue(plainIncident.guidance.contains("writable folder"))

        // 2. Manual report save failure -> .fileSave + "material-plain-save".
        let inc2 = ErrorIncident(kind: .general, source: .app)
        let draft2 = IncidentDraft(inc2)
        draft2.notes = "Notes only failure"
        let win2 = FeedbackMaterialWindow(draft2)
        if let w = win2.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting })
        win2.savePlainTextDestinationProviderForTesting = { dir.appendingPathComponent("report-fail.md") }
        win2.plainTextFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        var reportDone = false
        win2.saveReportDraftForTesting { _ in reportDone = true }
        XCTAssertTrue(waitUntil { reportDone })
        let reportIncident = try XCTUnwrap(win2.lastFailureIncidentForTesting)
        XCTAssertEqual(reportIncident.kind, .fileSave)
        XCTAssertEqual(reportIncident.stage, "material-plain-save")

        // 3. Automatic storage exhaustion during oversized close -> .fileSave + "material-spill-save".
        FeedbackMaterialWindow.spillDirectoryForTesting = dir.appendingPathComponent("spill", isDirectory: true)
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .keepOpen }
        let inc3 = ErrorIncident(kind: .general, source: .app)
        let win3 = FeedbackMaterialWindow(IncidentDraft(inc3))
        if let w = win3.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { win3.hasCompletedInitialSpillProbeForTesting })
        win3.setSourceTextForTesting(String(repeating: "Z", count: 1024))
        _ = win3.windowShouldClose(try XCTUnwrap(win3.window))
        XCTAssertTrue(waitUntil { FeedbackMaterialWindow.lastOversizedCloseIncidentForTesting != nil })
        let spillIncident = try XCTUnwrap(FeedbackMaterialWindow.lastOversizedCloseIncidentForTesting)
        XCTAssertEqual(spillIncident.kind, .fileSave)
        XCTAssertEqual(spillIncident.stage, "material-spill-save")
        XCTAssertEqual(spillIncident.displayTitle, "File could not be saved")
    }

    // MARK: - F-10 (P2): Unrepresentable handler directs users to Finder Get Info -> Open With across all 6 locales

    func testF10_UnrepresentableHandlerDirectsUsersToFinderFirstInAllSixLocales() throws {
        // Single-component invalid handler rejected consistently by BOTH --default-md-state and --repair-quicklook!
        let capState = QuickLookRegistration.captureValidatedEditorState(current: { _ in "Editor" }, handlers: [])
        XCTAssertEqual(capState, .unrepresentable(types: QuickLookRegistration.types.sorted()))

        let dir = isolation.rootDirectory.appendingPathComponent("f10", isDirectory: true)
        let fakeApp = dir.appendingPathComponent("FluxMarkdown.app")
        try FileManager.default.createDirectory(at: fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex"), withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        let repairRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            runner: { exe, _ in exe.hasSuffix("codesign") ? .init(status: 0, output: "") : .init(status: 0, output: "") },
            roleHandlersProvider: { _ in .init(all: "Editor", viewer: nil, editor: nil) },
            ledgerURL: dir.appendingPathComponent("ledger.json")
        )
        XCTAssertFalse(repairRes.succeeded)
        XCTAssertEqual(repairRes.failureStage, "repair-baseline-unrepresentable")

        let expectedFinderFragmentByLocale: [String: String] = [
            "en": "Finder (Get Info > Open With)",
            "zh-Hans": "访达（显示简介 > 打开方式）",
            "de": "Finder (Informationen > Öffnen mit)",
            "es": "Finder (Obtener información > Abrir con)",
            "fr": "Finder (Lire les informations > Ouvrir avec)",
            "ar": "Finder (إحضار المعلومات > فتح باستخدام)",
        ]
        for (lang, finderHint) in expectedFinderFragmentByLocale {
            let msg = CLIErrorGuidance.formatUnrepresentableEditorState(
                invalidTypes: ["net.daringfireball.markdown"],
                languagePreference: lang
            )
            XCTAssertTrue(msg.contains(finderHint), "F-10 (\(lang)): must direct user to Finder Get Info > Open With first")
            XCTAssertFalse(msg.contains("without `--editor-state`"), "F-10 (\(lang)): must NOT advise repeating failing command without explicit state")
        }
    }

    // MARK: - F-11 (P2): Global vs adjacent lock failures report distinct scopes and localized guidance

    func testF11_ReconcileDistinguishesGlobalAndAdjacentLockFailuresAndContentionAcrossAllSixLocales() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f11", isDirectory: true)
        let globalDir = dir.appendingPathComponent("app-support", isDirectory: true)
        let baselineDir = dir.appendingPathComponent("baseline", isDirectory: true)
        try FileManager.default.createDirectory(at: globalDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baselineDir, withIntermediateDirectories: true)
        QuickLookRegistration.lockAcquireTimeoutForTesting = 0.06

        let baselineFile = baselineDir.appendingPathComponent("baseline.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: baselineFile, atomically: true, encoding: .utf8)

        // 1. Global lock path collision (directory at global lock) -> reconcile-global-lock-failed!
        let globalLockDir = globalDir.appendingPathComponent("QuickLookRepairGlobal.lock")
        try FileManager.default.createDirectory(at: globalLockDir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = globalLockDir
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineFile),
            .failed(stage: "reconcile-global-lock-failed", reason: .operationFailed)
        )

        // 2. Global lock contention (flock held on global lock) -> reconcile-global-lock-busy!
        let globalBusyLock = globalDir.appendingPathComponent("QuickLookRepairGlobalBusy.lock")
        QuickLookRegistration.globalRepairLockURLForTesting = globalBusyLock
        let gfd = Darwin.open(globalBusyLock.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(gfd, 0)
        XCTAssertEqual(flock(gfd, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineFile),
            .failed(stage: "reconcile-global-lock-busy", reason: .operationFailed)
        )
        _ = flock(gfd, LOCK_UN)
        Darwin.close(gfd)

        // 3. Adjacent baseline lock collision (global lock writable!) -> reconcile-lock-failed!
        QuickLookRegistration.globalRepairLockURLForTesting = globalDir.appendingPathComponent("global-ok.lock")
        let adjacentLockDir = URL(fileURLWithPath: baselineFile.path + ".lock")
        try FileManager.default.createDirectory(at: adjacentLockDir, withIntermediateDirectories: true)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineFile),
            .failed(stage: "reconcile-lock-failed", reason: .operationFailed)
        )

        // Verify distinct localized messages across all 6 locales for all 4 lock outcomes!
        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            let gFail = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: "reconcile-global-lock-failed", reason: .operationFailed, languagePreference: lang)
            let bFail = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: "reconcile-lock-failed", reason: .operationFailed, languagePreference: lang)
            let gBusy = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: "reconcile-global-lock-busy", reason: .operationFailed, languagePreference: lang)
            let bBusy = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: "reconcile-lock-busy", reason: .operationFailed, languagePreference: lang)
            XCTAssertTrue(gFail.contains("Application Support"), "F-11 (\(lang)): global lock failure must mention Application Support")
            XCTAssertNotEqual(gFail, bFail, "F-11 (\(lang)): global and adjacent lock failure guidance must differ")
            XCTAssertNotEqual(gBusy, bBusy, "F-11 (\(lang)): global and adjacent lock contention guidance must differ")
            XCTAssertNotEqual(gFail, gBusy, "F-11 (\(lang)): global lock failure and contention guidance must differ")
        }
    }

    // MARK: - F-12 (P2): Deferred search placement after full-screen exit does not block later didResize-only frame saves

    @MainActor
    func testF12_DeferredSearchPlacementAfterFullScreenExitAllowsLaterNonLiveResizePersistence() throws {
        WindowAccessor.startupPersistenceSettlementDelayForTesting = 0.05
        var persistedFrames: [CGRect] = []
        WindowAccessor.framePersistenceHandlerForTesting = { persistedFrames.append($0) }
        let docURL = isolation.rootDirectory.appendingPathComponent("f12.md")
        try "# Fullscreen exit".write(to: docURL, atomically: true, encoding: .utf8)
        let canonical = docURL.standardizedFileURL.resolvingSymlinksInPath().path

        let screenVisible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let initialFrame = NSRect(x: screenVisible.minX + 60, y: screenVisible.minY + 60, width: 640, height: 480)
        let deferredFrame = NSRect(x: screenVisible.minX + 100, y: screenVisible.minY + 100, width: 720, height: 520)
        let resizedFrame = NSRect(x: screenVisible.minX + 100, y: screenVisible.minY + 100, width: 820, height: 600)

        let win = NSWindow(contentRect: initialFrame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.representedURL = docURL
        openedWindows.append(win)
        let coordinator = WindowAccessor.Coordinator()
        coordinator.currentFileURL = docURL
        coordinator.monitor(window: win, startupPhase: .applyingDefault)

        // Wait past the startup settlement timer so coordinator is settled.
        XCTAssertTrue(waitUntil(timeout: 1.0) { coordinator.isStartupSettledForTesting })

        // Queue a deferred search placement while window is full-screen, then simulate delayed full-screen exit!
        let placement = try XCTUnwrap(SearchWindowPlacement(frame: deferredFrame, displayID: 1))
        let placementID = DocumentWindowPlacementStore.shared.set(placement, for: docURL, canonicalPath: canonical)
        defer { DocumentWindowPlacementStore.shared.discard(id: placementID) }
        XCTAssertNil(WindowAccessor.applyPendingSearchPlacement(
            to: win,
            for: docURL,
            canonicalPath: canonical,
            fullScreenContextProvider: { _ in true }
        ))
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: win)
        XCTAssertTrue(coordinator.isStartupSettledForTesting, "F-12: Already-settled window must stay settled after deferred placement")

        // Now deliver a subsequent valid resize via `didResizeNotification` ALONE (no live-resize notifications)!
        persistedFrames.removeAll()
        win.setFrame(resizedFrame, display: false)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: win)

        let stored = try XCTUnwrap(persistedFrames.last)
        XCTAssertEqual(stored.width, resizedFrame.width, accuracy: 2.0, "F-12: Subsequent didResize-only resize must persist frame")
        XCTAssertEqual(stored.height, resizedFrame.height, accuracy: 2.0)
        coordinator.stopMonitoring()
    }

    // MARK: - F-13 (P3): ZIP worker contention (EBUSY) is distinct from resource-read timeout in all 6 locales

    @MainActor
    func testF13_ZIPWorkerContentionShowsBusyGuidanceDistinctFromTimeoutAcrossAllSixLocales() throws {
        FeedbackMaterialWindow.maxConcurrentZIPPreparesForTesting = 1

        let inc1 = ErrorIncident(kind: .general, source: .app)
        let inc2 = ErrorIncident(kind: .general, source: .app)
        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        if let w = win1.window { openedWindows.append(w) }
        if let w = win2.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting && win2.hasCompletedInitialSpillProbeForTesting })

        win1.setSourceTextForTesting("# First sample")
        win2.setSourceTextForTesting("# Second text-only sample")

        let slotHeld = DispatchSemaphore(value: 0)
        let releaseSlot = DispatchSemaphore(value: 0)
        win1.zipPreparerForTesting = { src, mode, diag, id, url, res, prov, fmt, scope, off, unk, _ in
            slotHeld.signal()
            _ = releaseSlot.wait(timeout: .now() + 5.0)
            return try FeedbackReproduction.prepare(
                source: src, mode: mode, diagnostics: diag, incident: id,
                originalURL: url, resources: res, provenance: prov,
                sourceFormat: fmt, windowScope: scope, startLineOffset: off, startLineUnknown: unk
            )
        }
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = { _ in .alertSecondButtonReturn }
        win1.triggerSaveZIPForTesting()
        XCTAssertEqual(slotHeld.wait(timeout: .now() + 3.0), .success)

        // Start second ZIP preparation while slot is full -> immediate EBUSY with busy (NOT timeout!) guidance!
        win2.triggerSaveZIPForTesting()
        let busyMsg = win2.statusTextForTesting
        let timeoutMsg = ErrorFeedback.text("Preparing the ZIP timed out while reading selected resources. Retry, remove resources, or paste a smaller sample.")
        XCTAssertEqual(busyMsg, ErrorFeedback.text("Other ZIP preparations are already in progress. Wait a moment and retry."))
        XCTAssertNotEqual(busyMsg, timeoutMsg, "F-13: Worker contention must NOT show resource-read timeout guidance")
        XCTAssertEqual(win2.lastFailureIncidentForTesting?.codes.first?.code, Int(EBUSY))

        releaseSlot.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { FeedbackMaterialWindow.activePhysicalZIPPrepareCountForTesting == 0 })

        // Verify distinct localized strings in all 6 languages!
        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            let locBusy = LocalizationManager.localizedString("Other ZIP preparations are already in progress. Wait a moment and retry.", languagePreference: lang)
            let locTimeout = LocalizationManager.localizedString("Preparing the ZIP timed out while reading selected resources. Retry, remove resources, or paste a smaller sample.", languagePreference: lang)
            XCTAssertNotEqual(locBusy, locTimeout, "F-13 (\(lang)): busy and timeout strings must differ")
            if lang != "en" {
                XCTAssertNotEqual(locBusy, "Other ZIP preparations are already in progress. Wait a moment and retry.",
                                  "F-13 (\(lang)): must have non-English translation")
            }
        }
    }

    // MARK: - Role-Aware CLI Capture (--default-md-roles) & Reconciliation (for build_scripts_tests F-02)

    func testRoleAwareDefaultMDRolesCaptureParseAndReconcilePreserveSplitViewerAndEditor() throws {
        XCTAssertEqual(CLIArgumentRouter.parse(["FluxMarkdown", "--default-md-roles"]), .defaultMDRoles)
        if case .invalid(_, let mode) = CLIArgumentRouter.parse(["FluxMarkdown", "--default-md-roles", "extra"]) {
            XCTAssertEqual(mode, "--default-md-roles")
        } else {
            XCTFail("Expected invalid args for --default-md-roles extra")
        }

        // Split handlers: Writer as all/editor, Viewer as viewer!
        let cap = QuickLookRegistration.captureValidatedEditorRoleState(
            roleHandlers: { uti in
                uti == "net.daringfireball.markdown"
                    ? .init(all: "com.example.Writer", viewer: "com.example.Viewer", editor: "com.example.Writer")
                    : .init(all: "com.example.Writer", viewer: "com.example.Writer", editor: "com.example.Writer")
            },
            handlers: []
        )
        guard case .valid(let roles) = cap else {
            return XCTFail("Expected valid split role capture")
        }
        XCTAssertEqual(roles["net.daringfireball.markdown"]?["viewer"], "com.example.Viewer")
        XCTAssertEqual(roles["net.daringfireball.markdown"]?["editor"], "com.example.Writer")

        // Round-trip through JSON payload into --reconcile-editor-state AND --repair-quicklook --editor-state parser!
        let payloadObj: [String: Any] = [
            "format": "role-handlers",
            "schemaVersion": 1,
            "roles": roles,
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObj, options: [.sortedKeys])
        let payloadStr = try XCTUnwrap(String(data: payloadData, encoding: .utf8))
        let parsed = try XCTUnwrap(QuickLookRegistration.parseExplicitEditorStateArgument(payloadStr))
        XCTAssertEqual(parsed.roleMap?["net.daringfireball.markdown"]?["viewer"], "com.example.Viewer")
        XCTAssertEqual(parsed.roleMap?["net.daringfireball.markdown"]?["editor"], "com.example.Writer")

        let dir = isolation.rootDirectory.appendingPathComponent("roles-reconcile", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        let baselineURL = dir.appendingPathComponent("roles-baseline.json")
        try payloadData.write(to: baselineURL)

        // Simulate viewer-only takeover by FluxMarkdown while editor stayed Writer -> MUST restore viewer to Viewer (NOT Writer)!
        var live = QuickLookRegistration.EditorRoleHandlers(
            all: "com.example.Writer",
            viewer: "com.xykong.Markdown",
            editor: "com.example.Writer"
        )
        let recOutcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baselineURL,
            currentEditorProvider: { _ in live.all },
            roleHandlersProvider: { _ in live },
            setRoleHandlerProvider: { _, role, bundleID in
                if role == .all { live.all = bundleID; live.viewer = bundleID; live.editor = bundleID }
                if role == .viewer { live.viewer = bundleID }
                if role == .editor { live.editor = bundleID }
                return noErr
            }
        )
        XCTAssertEqual(recOutcome, .succeeded)
        XCTAssertEqual(live.viewer, "com.example.Viewer", "Role-aware reconcile must restore viewer to Viewer, not flatten to Writer")
        XCTAssertEqual(live.editor, "com.example.Writer")
        XCTAssertEqual(live.all, "com.example.Writer")
    }
}
