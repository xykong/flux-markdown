import AppKit
import Foundation
import XCTest

final class Round49HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []
    private var retainedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r49-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        resetAllTestingHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        retainedMaterialWindows.removeAll()
        resetAllTestingHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllTestingHooks() {
        MainActor.assumeIsolated {
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
            FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
            GeneralFeedbackDraftStore.afterFailedSaveIndexPublishBeforeVerifyHookForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
            GeneralFeedbackDraftStore.shared.openMaterialsWindowHandlerForTesting = nil
            GeneralFeedbackDraftStore.shared.reset()
            GeneralFeedbackDraftStore.shared.resetRecoveryPersistenceForTesting()
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeSpillState(
        sampleText: String,
        notes: String,
        diagnostics: String,
        revision: UInt64
    ) -> FeedbackMaterialWindow.PreservedMaterialState {
        let snapID = UUID()
        return FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: snapID,
            liveParentOwnerSnapshotID: snapID,
            sampleSlot: .init(
                text: sampleText,
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "sample.md",
                resources: []
            ),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: revision,
            diagnosticsContentRevision: revision,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: diagnostics,
            notes: notes,
            textEditRevision: revision
        )
    }

    // MARK: - F-01 (P1): Keep Both and Use Restored with a remaining damaged sibling keep the parent recovery gate active

    @MainActor
    func testF01_DamagedSiblingKeepsParentRecoveryGateActiveAcrossKeepBothAndUseRestored() throws {
        // Subcase A: 2 readable versions + 1 damaged sibling -> Keep Both keeps parent recovery gate locked until damaged sibling is resolved.
        do {
            let spillDir = isolation.rootDirectory.appendingPathComponent("f01-keep-both", isDirectory: true)
            try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
            FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

            let id = UUID()
            try JSONEncoder().encode(makeSpillState(sampleText: "# Keep A", notes: "Notes A", diagnostics: "Diag A", revision: 2))
                .write(to: spillDir.appendingPathComponent("\(id.uuidString).json"))
            try JSONEncoder().encode(makeSpillState(sampleText: "# Keep B", notes: "Notes B", diagnostics: "Diag B", revision: 3))
                .write(to: spillDir.appendingPathComponent("\(id.uuidString).draft-2.json"))
            let corruptURL = spillDir.appendingPathComponent("\(id.uuidString).draft-3.json")
            try Data("{damaged-keep-both".utf8).write(to: corruptURL)

            let store = GeneralFeedbackDraftStore.shared
            var scanDone = false
            store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
            XCTAssertTrue(waitUntil { scanDone && store.recoveredUnsentDrafts.contains { $0.id == id } })

            var openedWin: FeedbackMaterialWindow?
            store.openMaterialsWindowHandlerForTesting = { [weak self] draft in
                let w = FeedbackMaterialWindow(draft)
                self?.retainedMaterialWindows.append(w)
                FeedbackMaterialWindow.registerRetainedForTesting(w)
                if let nsWin = w.window {
                    nsWin.isReleasedWhenClosed = false
                    self?.openedWindows.append(nsWin)
                }
                openedWin = w
            }
            XCTAssertTrue(store.restoreRecoveredUnsentDraft(id, openMaterialsWindow: true))
            let win = try XCTUnwrap(openedWin)
            XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
            XCTAssertTrue(store.isAwaitingRecoveredDraftChoice)
            XCTAssertEqual(store.activeRecoveredDraftConflict?.hasDamagedSibling, true)

            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
            store.resolveRecoveredDraftConflict()
            XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && !win.hasSpillConflictForTesting })

            // Parent gate MUST remain active because corruptURL is still protected & unreadable!
            XCTAssertTrue(FileManager.default.fileExists(atPath: corruptURL.path))
            XCTAssertTrue(win.hasProtectedUnreadableSpillForTesting)
            XCTAssertTrue(store.isAwaitingRecoveredDraftChoice, "F-01: Keep Both with damaged sibling must keep parent recovery gate active")
            XCTAssertTrue(store.isActiveReportIncompleteFromRecovery)
            XCTAssertEqual(store.activeRecoveredDraftConflict?.hasDamagedSibling, true)
            var copied: String?
            XCTAssertFalse(store.copyReport { copied = $0; return true })
            XCTAssertNil(copied)
            var openedURL: URL?
            XCTAssertFalse(store.openGitHubReport(followUp: .shared) { openedURL = $0; return true })
            XCTAssertNil(openedURL)

            // Removing damaged sibling and retrying resolves the gate cleanly.
            try FileManager.default.removeItem(at: corruptURL)
            XCTAssertTrue(FeedbackMaterialWindow.retrySpillRestoreIfOpen(for: id))
            XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && !store.isAwaitingRecoveredDraftChoice })
            XCTAssertTrue(store.copyReport { copied = $0; return true })
            XCTAssertNotNil(copied)
        }

        resetAllTestingHooks()

        // Subcase B: 2 readable versions + 1 damaged sibling -> Use Restored (leaving 1 readable + 1 damaged) keeps parent gate locked!
        do {
            let spillDir = isolation.rootDirectory.appendingPathComponent("f01-use-restored", isDirectory: true)
            try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
            FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

            let id = UUID()
            try JSONEncoder().encode(makeSpillState(sampleText: "# Choice One", notes: "Notes One", diagnostics: "Diag One", revision: 2))
                .write(to: spillDir.appendingPathComponent("\(id.uuidString).json"))
            try JSONEncoder().encode(makeSpillState(sampleText: "# Choice Two", notes: "Notes Two", diagnostics: "Diag Two", revision: 3))
                .write(to: spillDir.appendingPathComponent("\(id.uuidString).draft-2.json"))
            let corruptURL = spillDir.appendingPathComponent("\(id.uuidString).draft-3.json")
            try Data("{damaged-use-restored".utf8).write(to: corruptURL)

            let store = GeneralFeedbackDraftStore.shared
            var scanDone = false
            store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
            XCTAssertTrue(waitUntil { scanDone && store.recoveredUnsentDrafts.contains { $0.id == id } })

            var openedWin: FeedbackMaterialWindow?
            store.openMaterialsWindowHandlerForTesting = { [weak self] draft in
                let w = FeedbackMaterialWindow(draft)
                self?.retainedMaterialWindows.append(w)
                FeedbackMaterialWindow.registerRetainedForTesting(w)
                if let nsWin = w.window {
                    nsWin.isReleasedWhenClosed = false
                    self?.openedWindows.append(nsWin)
                }
                openedWin = w
            }
            XCTAssertTrue(store.restoreRecoveredUnsentDraft(id, openMaterialsWindow: true))
            let win = try XCTUnwrap(openedWin)
            XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
            FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
                choices.firstIndex { $0.sampleText == "# Choice One" } ?? 0
            }
            store.resolveRecoveredDraftConflict()
            XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && store.notes == "Notes One" })

            XCTAssertTrue(FileManager.default.fileExists(atPath: corruptURL.path))
            XCTAssertTrue(store.isAwaitingRecoveredDraftChoice, "F-01: Use Restored with remaining readable + damaged sibling must keep parent gate active")
            XCTAssertTrue(store.isActiveReportIncompleteFromRecovery)
            XCTAssertEqual(store.activeRecoveredDraftConflict?.hasDamagedSibling, true)
            XCTAssertFalse(store.copyReport { _ in true })

            // Once damaged sibling is resolved (removed) and user re-selects Choice One, exports unlock cleanly.
            try FileManager.default.removeItem(at: corruptURL)
            store.resolveRecoveredDraftConflict()
            XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && !store.isAwaitingRecoveredDraftChoice })
            var copied: String?
            XCTAssertTrue(store.copyReport { copied = $0; return true })
            XCTAssertTrue(copied?.contains("Notes One") == true)
        }
    }

    // MARK: - F-02 (P1): Post-commit payload disappearance rolls back stale index, retains warning, and startup preserves missing-target records

    @MainActor
    func testF02_PostCommitPayloadLossRollsBackIndexKeepsWarningAndStartupPreservesMissingTargetRecord() throws {
        // Part 1: Payload disappears AFTER index publish but BEFORE post-commit verification.
        let spillDir = isolation.rootDirectory.appendingPathComponent("f02-post-commit", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 16

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.includeDiagnostics = false
        store.notes = "Post-commit vanish report text that must never lose warning or leave stale index"

        var deletedInPostCommitWindow = false
        GeneralFeedbackDraftStore.afterFailedSaveIndexPublishBeforeVerifyHookForTesting = { _ in
            guard !deletedInPostCommitWindow else { return }
            let files = (try? FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)) ?? []
            for f in files where f.lastPathComponent.hasPrefix("failed-save-") && f.pathExtension == "md" {
                try? FileManager.default.removeItem(at: f)
                deletedInPostCommitWindow = true
            }
        }

        var saveResult: Bool?
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("nonexistent/report.md"),
            writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) },
            completion: { ok in saveResult = ok }
        )
        XCTAssertTrue(waitUntil { saveResult == false && !store.failedReportSaves.isEmpty })
        XCTAssertTrue(waitUntil { store.failedReportSaves.first?.isSpillWriteInFlight == false })

        XCTAssertTrue(deletedInPostCommitWindow, "Test hook must delete payload in post-commit window")
        let row = try XCTUnwrap(store.failedReportSaves.first)
        XCTAssertTrue(row.hasUnrepairedBrokenSpill)
        XCTAssertFalse(row.snapshot.isEmpty, "F-02: RAM snapshot must survive post-commit verification failure")
        XCTAssertTrue(store.hasPendingRecoveryPersistence, "F-02: Recovery persistence failure must remain pending")
        XCTAssertEqual(
            store.statusKey,
            "Could not save recovery metadata for failed reports. Keep this window open and save a copy.",
            "F-02: Post-commit verification failure must keep recovery warning active"
        )

        // The rolled-back index on disk MUST NOT contain the unverified vanished record!
        let indexURL = spillDir.appendingPathComponent("failed-saves-index.json")
        if let rawIndex = try? Data(contentsOf: indexURL),
           let idxText = String(data: rawIndex, encoding: .utf8) {
            XCTAssertFalse(idxText.contains(row.id.uuidString), "F-02: Rolled-back index must not retain post-commit unverified record")
        }

        // Part 2: Even if a stale index with a missing-target record and zero sibling files exists on disk at startup,
        // launch reconciliation MUST surface an incomplete-inventory failure and preserve the record in the index!
        let startupDir = isolation.rootDirectory.appendingPathComponent("f02-startup-missing", isDirectory: true)
        try FileManager.default.createDirectory(at: startupDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = startupDir
        GeneralFeedbackDraftStore.afterFailedSaveIndexPublishBeforeVerifyHookForTesting = nil

        let missingID = UUID()
        let missingIndexURL = startupDir.appendingPathComponent("failed-saves-index.json")
        let staleIndex: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": missingID.uuidString,
                "originIncidentID": UUID().uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 0,
                "originDiagnosticsContentRevision": 0,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(Data("vanished-bytes".utf8)),
                "snapshotByteSize": 14,
                "spilledFilename": "failed-save-\(missingID.uuidString)-g1.md",
                "storageGeneration": 1,
                "metadataRevision": 1,
                "defaultFilename": "FluxMarkdown-report.md",
                "isArchivedOldestDraft": false,
                "needsMaterialReassembly": false,
                "unverifiableMaterialBaseline": false,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "snapshotCorrupted": false,
                "includeFailureDiagnostics": false,
                "isOverflow": false
            ]],
            "retiredEntries": []
        ]
        try JSONSerialization.data(withJSONObject: staleIndex).write(to: missingIndexURL)

        let relaunched = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var startupDone = false
        relaunched.reconcilePersistedFailedSavesOnLaunch { startupDone = true }
        XCTAssertTrue(waitUntil { startupDone })

        XCTAssertNotNil(relaunched.failedSaveInventoryFailure, "F-02: Missing-target record with no sibling must report incomplete inventory")
        XCTAssertTrue(FileManager.default.fileExists(atPath: missingIndexURL.path), "F-02: Index file must not be removed on missing-target record")
        let retainedIndexText = try String(contentsOf: missingIndexURL, encoding: .utf8)
        XCTAssertTrue(retainedIndexText.contains(missingID.uuidString), "F-02: Startup must not silently drop missing-target record from index")
    }

    // MARK: - F-03 (P2): Quick Look reconciliation keeps ledger intact and returns unresolved if terminal committed readback fails

    func testF03_QuickLookReconciliationPreservesLedgerWhenCommittedStateReadbackFails() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("f03-ql-ledger.json")
        let activeLedger: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-f03-readback-fail",
            "transactionState": "active",
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed"
        ]
        try JSONSerialization.data(withJSONObject: activeLedger).write(to: ledgerURL)

        var removeCalled = false
        let outcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            removeLedgerProvider: { _ in
                removeCalled = true
                try FileManager.default.removeItem(at: ledgerURL)
            },
            transactionIDReaderForTesting: { _ in "tx-f03-readback-fail" },
            transactionStateReaderForTesting: { _ in nil }
        )

        XCTAssertEqual(outcome, QuickLookRegistration.StartupReconciliationOutcome.unresolved, "F-03: Failed/timed-out committed state readback must return .unresolved")
        XCTAssertFalse(removeCalled, "F-03: Present ledger must NOT be unlinked without verified terminal committed state")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path), "F-03: Ledger must stay on disk for next recovery pass")

        // When committed state readback succeeds, reconciliation removes the ledger and returns .reconciled.
        var removeSucceeded = false
        let recoveredOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            removeLedgerProvider: { url in
                removeSucceeded = true
                try FileManager.default.removeItem(at: url)
            }
        )
        XCTAssertEqual(recoveredOutcome, QuickLookRegistration.StartupReconciliationOutcome.reconciled)
        XCTAssertTrue(removeSucceeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path))
    }
}
