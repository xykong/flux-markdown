import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 38 Wave R38-3 (Host App & CLI: H-01..H-16).
final class Round38HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r38-host")
        resetHooks()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: AppDelegate.self) }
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
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
            FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
            FeedbackMaterialWindow.oversizedCloseAlertPresenterForTesting = nil
            FeedbackMaterialWindow.resourceBudgetProbeForTesting = nil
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
            FeedbackFollowUpController.defaultAttachmentScanTimeoutForTesting = nil
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        WindowAccessor.canonicalPathResolverForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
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
        let suite = "com.xykong.Markdown.test.r38host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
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

    // MARK: - H-01 (P0): Quitting after Switch Saved Draft preserves selected version's notes and edited diagnostics

    @MainActor
    func testH01_QuittingAfterSwitchSavedDraftPreservesSelectedVersionsNotesAndEditedDiagnostics() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let inc = ErrorIncident(kind: .general, source: .app)
        let id = inc.id

        // Put version B (revs 2/3) on disk, open live editor with version A (revs 9/10) while initial
        // probe fails transiently, edit sample A, then resolve with Keep Both -> one combined file
        // with active A (revs 9/10) and alternate B (revs 2/3).
        let stateB = makePreservedState(
            sample: "SAMPLE_BODY_B",
            notes: "NOTES_B_REV2",
            textRev: 2,
            includeDiagnostics: true,
            diagRev: 2,
            explicitDiag: true,
            userEditedDiag: true,
            customDiag: "EDITED_DIAG_B_REV3",
            diagContentRev: 3
        )
        let fileB = spillDir.appendingPathComponent("\(id.uuidString).json")
        try JSONEncoder().encode(stateB).write(to: fileB)

        // Live parent supplies A with textRev=9, diagContentRev=10.
        let parentDraft = IncidentDraft(inc)
        parentDraft.restoreNotes("NOTES_A_REV9")
        parentDraft.textEditRevision = 9
        parentDraft.includeDiagnostics = true
        parentDraft.diagnosticsEditRevision = 9
        parentDraft.explicitDiagnosticsChoice = true
        parentDraft.userEditedDiagnostics = true
        parentDraft.customDiagnostics = "EDITED_DIAG_A_REV10"
        parentDraft.diagnosticsContentRevision = 10
        ErrorFeedback.liveGeneralDraftSnapshotProvider = { requestedID in
            requestedID == id ? parentDraft : nil
        }

        // Open materials window with transient initial read failure so live edits A coexist with disk B.
        var blockProbe = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if blockProbe {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try Data(contentsOf: url)
        }
        let matDraft = IncidentDraft(inc)
        matDraft.restoreNotes("NOTES_A_REV9")
        matDraft.textEditRevision = 9
        matDraft.includeDiagnostics = true
        matDraft.diagnosticsEditRevision = 9
        matDraft.explicitDiagnosticsChoice = true
        matDraft.userEditedDiagnostics = true
        matDraft.customDiagnostics = "EDITED_DIAG_A_REV10"
        matDraft.diagnosticsContentRevision = 10

        let win = FeedbackMaterialWindow(matDraft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })
        win.setSourceTextForTesting("SAMPLE_BODY_A")

        blockProbe = false
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil {
            !win.isSpillRestoreInFlightForTesting
                && !win.isSpillSaveInFlightForTesting
                && !win.hasSpillConflictForTesting
                && !win.hasProtectedUnreadableSpillForTesting
                && win.isSwitchAlternateSnapshotVisibleForTesting
        })

        // Active is A; switch once so B becomes active and A moves to alternates!
        XCTAssertEqual(win.editorTextForTesting, "SAMPLE_BODY_A")
        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.editorTextForTesting, "SAMPLE_BODY_B")
        XCTAssertEqual(win.draftNotesForTesting, "NOTES_B_REV2")
        XCTAssertEqual(win.draftCustomDiagnosticsForTesting, "EDITED_DIAG_B_REV3")

        // Quit with the materials window open (calls syncFromLiveParent() before saving!).
        let priorFilename = try XCTUnwrap(win.adoptedBackingFilenameForTesting)
        _ = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertTrue(waitUntil { !win.isSpillSaveInFlightForTesting && !FeedbackMaterialWindow.hasPendingSpillSaves })

        // Close and reopen in a clean window to inspect persisted versions after prior file retirement.
        win.window?.isReleasedWhenClosed = false
        win.window?.close()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !FeedbackMaterialWindow.hasPendingSpillSaves })
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

        let survivingFiles = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(survivingFiles.count, 1, "H-01: Single combined file should survive after prior file retirement (prior=\(priorFilename))")

        let reopenedDraft = IncidentDraft(inc)
        let reopened = FeedbackMaterialWindow(reopenedDraft)
        FeedbackMaterialWindow.registerRetainedForTesting(reopened)
        XCTAssertTrue(waitUntil { reopened.hasCompletedInitialSpillProbeForTesting })
        XCTAssertFalse(reopened.hasSpillConflictForTesting)

        // Collect both versions by switching once.
        var versions: [String: (notes: String, diag: String?)] = [:]
        versions[reopened.editorTextForTesting] = (reopened.draftNotesForTesting, reopened.draftCustomDiagnosticsForTesting)
        reopened.switchToAlternateSnapshotForTesting()
        versions[reopened.editorTextForTesting] = (reopened.draftNotesForTesting, reopened.draftCustomDiagnosticsForTesting)

        XCTAssertEqual(versions["SAMPLE_BODY_B"]?.notes, "NOTES_B_REV2", "H-01: Version B's independent notes must survive quit")
        XCTAssertEqual(versions["SAMPLE_BODY_B"]?.diag, "EDITED_DIAG_B_REV3", "H-01: Version B's edited diagnostics must survive quit")
        XCTAssertEqual(versions["SAMPLE_BODY_A"]?.notes, "NOTES_A_REV9", "H-01: Version A's notes must survive quit")
        XCTAssertEqual(versions["SAMPLE_BODY_A"]?.diag, "EDITED_DIAG_A_REV10", "H-01: Version A's edited diagnostics must survive quit")

        reopened.window?.isReleasedWhenClosed = false
        reopened.window?.close()
    }

    // MARK: - H-02 (P0): Dead-owner damaged payloads survive two launches with mismatch; absence leaves no phantom

    @MainActor
    func testH02_DeadOwnerDamagedPayloadsSurviveTwoLaunchesAndAbsenceLeavesNoPhantom() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h02-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let deadPID: Int32 = 99_999_991

        func writeDeadOwnerFixture(id: UUID, originalText: String, diskPayload: Data?) throws -> URL {
            let originalData = Data(originalText.utf8)
            let digest = FeedbackAttachmentClient.digest(originalData)
            let filename = "failed-save-\(id.uuidString)-g1.md"
            let payloadURL = spillDir.appendingPathComponent(filename)
            if let diskPayload {
                try diskPayload.write(to: payloadURL)
            }
            let marker: [String: Any] = [
                "version": 1,
                "id": id.uuidString,
                "spilledFilename": filename,
                "storageGeneration": 1,
                "snapshotByteSize": originalData.count,
                "snapshotDigestSHA256": digest,
                "ownerPID": deadPID
            ]
            let markerData = try JSONSerialization.data(withJSONObject: marker)
            let markerURL = spillDir.appendingPathComponent("failed-save-pending-\(id.uuidString)-g1.json")
            try markerData.write(to: markerURL)
            return payloadURL
        }

        // 1. Missing first byte ('I' stripped from "Incident: <UUID>").
        let idHeaderDamaged = UUID()
        let fullHeaderText = "Incident: \(idHeaderDamaged.uuidString)\nImportant user notes body 1\n"
        let headerDamagedBytes = Data(fullHeaderText.dropFirst().utf8)
        let headerDamagedURL = try writeDeadOwnerFixture(id: idHeaderDamaged, originalText: fullHeaderText, diskPayload: headerDamagedBytes)

        // 2. Missing tail (header intact, tail truncated).
        let idTailTruncated = UUID()
        let fullTailText = "Incident: \(idTailTruncated.uuidString)\nFirst line\nImportant trailing details that were cut off\n"
        let tailTruncatedBytes = Data("Incident: \(idTailTruncated.uuidString)\nFirst line\n".utf8)
        let tailTruncatedURL = try writeDeadOwnerFixture(id: idTailTruncated, originalText: fullTailText, diskPayload: tailTruncatedBytes)

        // 3. Absent payload file.
        let idAbsent = UUID()
        _ = try writeDeadOwnerFixture(id: idAbsent, originalText: "Incident: \(idAbsent.uuidString)\nNever written\n", diskPayload: nil)

        // Launch #1
        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var done1 = false
        store1.reconcilePersistedFailedSavesOnLaunch { done1 = true }
        XCTAssertTrue(waitUntil { done1 })

        XCTAssertTrue(FileManager.default.fileExists(atPath: headerDamagedURL.path), "H-02: Header-damaged body must NOT be swept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tailTruncatedURL.path), "H-02: Tail-truncated body must survive")
        XCTAssertEqual(try Data(contentsOf: headerDamagedURL), headerDamagedBytes)
        XCTAssertEqual(try Data(contentsOf: tailTruncatedURL), tailTruncatedBytes)

        let rowHeader1 = try XCTUnwrap(store1.failedReportSaves.first(where: { $0.id == idHeaderDamaged }))
        let rowTail1 = try XCTUnwrap(store1.failedReportSaves.first(where: { $0.id == idTailTruncated }))
        XCTAssertTrue(rowHeader1.snapshotCorrupted, "H-02: Header-damaged file must be quarantined as corrupted")
        XCTAssertTrue(rowTail1.snapshotCorrupted, "H-02: Tail-truncated file must be quarantined as corrupted (NOT promoted as valid!)")
        XCTAssertEqual(rowTail1.snapshotByteSize, Data(fullTailText.utf8).count, "H-02: Original expected length must be preserved")
        XCTAssertNil(store1.failedReportSaves.first(where: { $0.id == idAbsent }), "H-02: Absent file must leave no phantom report")
        XCTAssertTrue(store1.hasCorruptedFailedSaveWarning)

        // Launch #2 (from published index with markers retired!)
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var done2 = false
        store2.reconcilePersistedFailedSavesOnLaunch { done2 = true }
        XCTAssertTrue(waitUntil { done2 })

        XCTAssertTrue(FileManager.default.fileExists(atPath: headerDamagedURL.path), "H-02: Header-damaged file must survive launch #2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tailTruncatedURL.path), "H-02: Tail-truncated file must survive launch #2")
        let rowHeader2 = try XCTUnwrap(store2.failedReportSaves.first(where: { $0.id == idHeaderDamaged }))
        let rowTail2 = try XCTUnwrap(store2.failedReportSaves.first(where: { $0.id == idTailTruncated }))
        XCTAssertTrue(rowHeader2.snapshotCorrupted)
        XCTAssertTrue(rowTail2.snapshotCorrupted)
        XCTAssertNil(store2.failedReportSaves.first(where: { $0.id == idAbsent }))

        // Normal non-salvage copy must reject both damaged records!
        XCTAssertFalse(store2.copyFailedReportSnapshot(idHeaderDamaged, allowCorruptedSalvage: false))
        XCTAssertFalse(store2.copyFailedReportSnapshot(idTailTruncated, allowCorruptedSalvage: false))
    }

    // MARK: - H-03 (P1): Editor reconciliation rejects unsupported schema / empty-by-filtering baselines and accepts valid shapes

    func testH03_EditorReconciliationRejectsUnsupportedOrEmptyByFilteringBaselineAndAcceptsValidShapes() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h03", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")

        var setterCalls = 0
        let readRoles: (String) -> QuickLookRegistration.EditorRoleHandlers = { _ in
            .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
        }
        let setRoles: (String, LSRolesMask, String) -> OSStatus = { _, _, _ in
            setterCalls += 1
            return noErr
        }

        // 1. Unsupported schemaVersion 99 claiming editorsRestored: true -> MUST FAIL with zero setter calls!
        let badSchema = dir.appendingPathComponent("bad-schema.json")
        try #"{"schemaVersion":99,"editorsRestored":true}"#.write(to: badSchema, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: badSchema,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
        )
        XCTAssertEqual(setterCalls, 0)

        // 2. Unsupported UTI under preEditors -> MUST FAIL with zero setter calls!
        let badUTI = dir.appendingPathComponent("bad-uti.json")
        try #"{"preEditors":{"unsupported.type":"com.example.Editor"}}"#.write(to: badUTI, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: badUTI,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
        )
        XCTAssertEqual(setterCalls, 0)

        // 3. Invalid role name under preEditorRoles -> MUST FAIL with zero setter calls!
        let badRole = dir.appendingPathComponent("bad-role.json")
        try #"{"preEditorRoles":{"public.markdown":{"bogusRole":"com.example.Editor"}}}"#.write(to: badRole, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: badRole,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
        )
        XCTAssertEqual(setterCalls, 0)

        // 4. Valid committed schema-2 ledger -> succeeds with zero setter calls!
        let validCommitted = dir.appendingPathComponent("valid-committed.json")
        try #"{"schemaVersion":2,"transactionID":"tx-1","transactionState":"committed","editorsRestored":true}"#.write(to: validCommitted, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: validCommitted,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .succeeded
        )
        XCTAssertEqual(setterCalls, 0)

        // 5. Valid empty flat snapshot {} -> succeeds with zero setter calls!
        let emptyFlat = dir.appendingPathComponent("empty-flat.json")
        try #"{}"#.write(to: emptyFlat, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: emptyFlat,
                roleHandlersProvider: readRoles,
                setRoleHandlerProvider: setRoles
            ),
            .succeeded
        )
        XCTAssertEqual(setterCalls, 0)

        // 6. Valid active flat snapshot requiring readback -> restores and checks post-write readback!
        let activeFlat = dir.appendingPathComponent("active-flat.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: activeFlat, atomically: true, encoding: .utf8)
        var liveHandler = "com.xykong.Markdown"
        let activeResult = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: activeFlat,
            currentEditorProvider: { _ in liveHandler },
            roleHandlersProvider: { _ in .init(all: liveHandler, viewer: liveHandler, editor: liveHandler) },
            setRoleHandlerProvider: { _, _, bundle in
                setterCalls += 1
                liveHandler = bundle
                return noErr
            }
        )
        XCTAssertEqual(activeResult, .succeeded)
        XCTAssertGreaterThan(setterCalls, 0)
        XCTAssertEqual(liveHandler, "com.example.Editor")
    }

    // MARK: - H-04 (P1): Reconciliation CLI errors have dedicated mode, localized usage, and safe stages in all 6 languages

    func testH04_ReconciliationErrorsUseDedicatedModeLocalizedUsageAndSafeStagesAcrossAllSixLanguages() {
        // Missing operand and inline operand both assign mode "--reconcile-editor-state" (NEVER "--repair-quicklook"!).
        for args in [
            ["FluxMarkdown", "--reconcile-editor-state"],
            ["FluxMarkdown", "--reconcile-editor-state=/tmp/secret-user-path.json"]
        ] {
            let parsed = CLIArgumentRouter.parse(args)
            guard case .invalid(let msg, let mode) = parsed else {
                return XCTFail("Expected .invalid for \(args)")
            }
            XCTAssertEqual(mode, "--reconcile-editor-state")
            XCTAssertEqual(msg, "Usage: FluxMarkdown --reconcile-editor-state <path>")

            for lang in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
                let text = CLIErrorGuidance.formatInvalidInvocation(message: msg, mode: mode, languagePreference: lang)
                XCTAssertTrue(text.contains("Stage: reconcile-validate-arguments"), "H-04 (\(lang)): must emit reconcile-validate-arguments")
                XCTAssertTrue(text.contains("--reconcile-editor-state"), "H-04 (\(lang)): must direct retries to --reconcile-editor-state")
                XCTAssertFalse(text.contains("--repair-quicklook"), "H-04 (\(lang)): must NEVER suggest --repair-quicklook")
                XCTAssertFalse(text.contains("secret-user-path"), "H-04 (\(lang)): must never echo private path")
                XCTAssertTrue(text.contains("https://github.com/xykong/flux-markdown/issues/new"), "H-04 (\(lang)): must include contextual report URL")
            }
        }

        // Safe failure stages for lock, read, and restore across all 6 languages.
        for (stage, reason) in [
            ("reconcile-lock-busy", IncidentReason.operationFailed),
            ("reconcile-read-baseline", IncidentReason.invalidInput),
            ("reconcile-restore-failed", IncidentReason.operationFailed),
        ] {
            for lang in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
                let text = CLIErrorGuidance.formatReconcileEditorStateFailure(stage: stage, reason: reason, languagePreference: lang)
                XCTAssertTrue(text.contains("Stage: \(stage)"), "H-04 (\(lang)): expected stage \(stage)")
                XCTAssertTrue(text.contains("--reconcile-editor-state"))
                XCTAssertFalse(text.contains("--repair-quicklook"))
                XCTAssertTrue(text.contains("https://github.com/xykong/flux-markdown/issues/new"))
            }
        }
    }

    // MARK: - H-05 (P1): Failed-save inventory failure captures path-free incident, distinct guidance, reveal & report actions

    @MainActor
    func testH05_FailedSaveInventoryFailureExposesDistinctGuidancePathFreeIncidentAndReportAction() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h05-secret-path-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        // 1. Malformed failed-saves-index.json with healthy materials directory.
        let indexURL = spillDir.appendingPathComponent("failed-saves-index.json")
        try "{not-valid-json".write(to: indexURL, atomically: true, encoding: .utf8)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var done1 = false
        store.reconcilePersistedFailedSavesOnLaunch { done1 = true }
        XCTAssertTrue(waitUntil { done1 })

        XCTAssertTrue(store.hasIncompleteFailedSaveInventory)
        let corruptFailure = try XCTUnwrap(store.failedSaveInventoryFailure)
        XCTAssertEqual(corruptFailure.kind, .corruptIndex)
        XCTAssertEqual(corruptFailure.failureDraft.incident.stage, "failed-save-scan")
        XCTAssertFalse(corruptFailure.failureDraft.report.contains("h05-secret-path-dir"), "H-05: Incident report must be path-free")

        // Verify reveal and report actions work directly without mutating the unreadable index.
        var revealedURL: URL?
        store.revealFailedSavesFolderForTesting = { revealedURL = $0 }
        store.revealFailedSavesFolder()
        XCTAssertEqual(revealedURL, spillDir)

        var reportedDraft: IncidentDraft?
        store.discardFailureReportHandlerForTesting = { d, _ in reportedDraft = d }
        store.reportFailedSaveInventoryFailure(review: false)
        XCTAssertEqual(reportedDraft?.incident.id, corruptFailure.failureDraft.incident.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path), "H-05: Malformed index must remain preserved on disk")

        // 2. Transient read failure yields distinct `.readFailure` guidance.
        GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        var done2 = false
        store.reconcilePersistedFailedSavesOnLaunch { done2 = true }
        XCTAssertTrue(waitUntil { done2 })
        XCTAssertEqual(store.failedSaveInventoryFailure?.kind, .readFailure)
        XCTAssertNotEqual(store.failedSaveInventoryFailure?.messageKey, corruptFailure.messageKey)
        GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil

        // 3. Lock timeout yields distinct `.lockTimeout` guidance.
        try FileManager.default.removeItem(at: indexURL)
        let lockURL = spillDir.appendingPathComponent(".failed-saves-index.lock")
        let lockFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        defer {
            _ = flock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
        }
        XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)
        GeneralFeedbackDraftStore.failedSaveLockTimeoutForTesting = 0.08

        var done3 = false
        store.reconcilePersistedFailedSavesOnLaunch { done3 = true }
        XCTAssertTrue(waitUntil { done3 })
        XCTAssertEqual(store.failedSaveInventoryFailure?.kind, .lockTimeout)
        XCTAssertNotEqual(store.failedSaveInventoryFailure?.messageKey, corruptFailure.messageKey)

        // 4. Release lock -> healthy rescan clears notice and incident!
        _ = flock(lockFD, LOCK_UN)
        var done4 = false
        store.reconcilePersistedFailedSavesOnLaunch { done4 = true }
        XCTAssertTrue(waitUntil { done4 })
        XCTAssertFalse(store.hasIncompleteFailedSaveInventory)
        XCTAssertNil(store.failedSaveInventoryFailure)
    }

    // MARK: - H-06 (P1): Notes-only close-time spill failure offers Save Report respecting opted-out diagnostics

    @MainActor
    func testH06_NotesOnlyCloseTimeSpillFailureOffersSaveReportRespectingDiagnosticsOptOut() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h06-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let inc = ErrorIncident(kind: .general, source: .app, environment: ["appVersion": "9.99.9999"])
        let id = inc.id

        // Restored notes-only fixture on disk (empty sample, no document).
        let restoredNotesOnly = makePreservedState(
            sample: "",
            notes: "ORIGINAL_NOTES",
            textRev: 1,
            includeDiagnostics: false,
            diagRev: 2,
            explicitDiag: true
        )
        try JSONEncoder().encode(restoredNotesOnly).write(to: spillDir.appendingPathComponent("\(id.uuidString).json"))

        let draft = IncidentDraft(inc)
        draft.restoreNotes("ORIGINAL_NOTES")
        draft.textEditRevision = 1
        draft.includeDiagnostics = false
        draft.diagnosticsEditRevision = 2
        draft.explicitDiagnosticsChoice = true

        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        // Update parent notes while materials window is open (opt-out diagnostics stays false!)
        // and sync into the open materials window (matching live parent editor updates).
        let updatedParent = IncidentDraft(inc)
        updatedParent.restoreNotes("UPDATED_NOTES_H06_ONLY")
        updatedParent.textEditRevision = 5
        updatedParent.includeDiagnostics = false
        updatedParent.diagnosticsEditRevision = 3
        updatedParent.explicitDiagnosticsChoice = true
        ErrorFeedback.liveGeneralDraftSnapshotProvider = { $0 == id ? updatedParent : nil }
        win.sync(from: updatedParent)

        // Fail automatic close-time spill write!
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }

        let reportOutURL = isolation.rootDirectory.appendingPathComponent("h06-saved-report.md")
        var offeredButtonTitles: [String] = []
        var chooseSaveReport = false
        FeedbackMaterialWindow.oversizedCloseAlertPresenterForTesting = { alert, _ in
            offeredButtonTitles = alert.buttons.map(\.title)
            // Button 0 = Keep Open, Button 1 = Save Report…
            return chooseSaveReport ? .alertSecondButtonReturn : .alertFirstButtonReturn
        }

        // Attempt 1: cancel Save Report -> edits remain intact and Save Plain Text is NOT offered!
        win.savePlainTextDestinationProviderForTesting = { nil }
        chooseSaveReport = true
        _ = win.windowShouldClose(try XCTUnwrap(win.window))
        XCTAssertTrue(waitUntil { !offeredButtonTitles.isEmpty })
        XCTAssertTrue(FeedbackMaterialWindow.lastOversizedCloseOfferedSaveReportForTesting)
        XCTAssertFalse(FeedbackMaterialWindow.lastOversizedCloseOfferedPlainTextForTesting, "H-06: Must suppress Save Plain Text when no populated slots exist")
        XCTAssertTrue(offeredButtonTitles.contains(ErrorFeedback.text("Save Report…")))
        XCTAssertFalse(offeredButtonTitles.contains(ErrorFeedback.text("Save Plain Text…")))
        XCTAssertEqual(win.draftNotesForTesting, "UPDATED_NOTES_H06_ONLY", "H-06: Cancelling must keep latest edits intact")

        // Attempt 2: select Save Report… with real destination -> file contains latest notes and EXCLUDES diagnostics!
        offeredButtonTitles.removeAll()
        win.savePlainTextDestinationProviderForTesting = { reportOutURL }
        _ = win.windowShouldClose(try XCTUnwrap(win.window))
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: reportOutURL.path) })
        let savedText = try String(contentsOf: reportOutURL, encoding: .utf8)
        XCTAssertTrue(savedText.contains("UPDATED_NOTES_H06_ONLY"), "H-06: Saved report must contain latest notes")
        XCTAssertFalse(savedText.contains("9.99.9999"), "H-06: Saved report must exclude opted-out diagnostics")

        win.window?.isReleasedWhenClosed = false
        win.window?.close()
    }

    // MARK: - H-07 (P2): Retrying a cancelled quit reuses verified backing and handles parent edit & external conflict

    @MainActor
    func testH07_RetryingCancelledQuitReusesVerifiedBackingAndHandlesEditOrExternalConflict() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h07-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let inc = ErrorIncident(kind: .general, source: .app)
        let id = inc.id
        let draft = IncidentDraft(inc)
        draft.restoreNotes("PARENT_NOTES_V1")
        draft.textEditRevision = 2

        // Open and close a small new sample so slots stay in `preservedStates`.
        let mat = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(mat)
        XCTAssertTrue(waitUntil { mat.hasCompletedInitialSpillProbeForTesting })
        mat.setSourceTextForTesting("SMALL_SAMPLE_H07")
        mat.window?.isReleasedWhenClosed = false
        mat.window?.close()
        XCTAssertTrue(FeedbackMaterialWindow.hasClosedPreservedState(for: id))

        // Quit #1 completes spill, then quit is cancelled.
        XCTAssertTrue(FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: "PARENT_NOTES_V1",
            notesEditRevision: 2,
            includeDiagnostics: true,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: false,
            userEditedDiagnostics: false,
            customDiagnostics: nil
        ))
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        XCTAssertFalse(FeedbackMaterialWindow.hasClosedPreservedState(for: id), "H-07: Matching preserved revision must be retired after verified backing is stored")
        XCTAssertTrue(FeedbackMaterialWindow.hasClosedVerifiedBacking(for: id))

        let filesAfterQuit1 = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(filesAfterQuit1.count, 1)
        let revAfterQuit1 = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: filesAfterQuit1[0]))

        // Quit #2 and #3 with unchanged parent -> revalidates on-disk backing without rewriting and keeps exactly 1 intact file (H-07, R40 F-03)!
        XCTAssertTrue(FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: "PARENT_NOTES_V1",
            notesEditRevision: 2,
            includeDiagnostics: true,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: false,
            userEditedDiagnostics: false,
            customDiagnostics: nil
        ))
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        let filesAfterQuit2 = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(filesAfterQuit2.count, 1, "H-07: Unchanged retry must NOT create duplicate conflict files")
        XCTAssertEqual(PrivateFileWriter.lstatRevision(at: filesAfterQuit2[0]), revAfterQuit1, "R40 F-03: Intact backing must be reused without rewriting")

        // Quit #4 WITH a parent edit -> atomically replaces verified backing (still 1 file, containing BOTH sample + V2 notes!).
        XCTAssertTrue(FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: "PARENT_NOTES_V2",
            notesEditRevision: 3,
            includeDiagnostics: true,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: false,
            userEditedDiagnostics: false,
            customDiagnostics: nil
        ))
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        let filesAfterEdit = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(filesAfterEdit.count, 1)
        let decodedAfterEdit = try JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: Data(contentsOf: filesAfterEdit[0]))
        XCTAssertEqual(decodedAfterEdit.sampleSlot.text, "SMALL_SAMPLE_H07")
        XCTAssertEqual(decodedAfterEdit.notes, "PARENT_NOTES_V2")

        // Quit #5 WITH an external replacement of that file -> preserves external version AND saves new version (2 files, genuine conflict)!
        let externalState = makePreservedState(sample: "EXTERNAL_VERSION", notes: "EXT_NOTES", textRev: 9)
        try JSONEncoder().encode(externalState).write(to: filesAfterEdit[0], options: .atomic)
        XCTAssertTrue(FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: "PARENT_NOTES_V3",
            notesEditRevision: 4,
            includeDiagnostics: true,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: false,
            userEditedDiagnostics: false,
            customDiagnostics: nil
        ))
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        let filesAfterExternalConflict = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(filesAfterExternalConflict.count, 2, "H-07: Genuine external replacement must still trigger conflict preservation")
    }

    // MARK: - H-08 (P2): Retry Loading Saved Reports updates corruption status on visible rows immediately

    @MainActor
    func testH08_RetryLoadingSavedReportsUpdatesCorruptionStatusAndWarningForVisibleRows() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h08-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let idA = UUID()
        let idB = UUID()
        let bytesA = Data("Incident: \(idA.uuidString)\nIntact body A\n".utf8)
        let bytesB = Data("Incident: \(idB.uuidString)\nIntact body B\n".utf8)
        let fileA = spillDir.appendingPathComponent("failed-save-\(idA.uuidString)-g1.md")
        let fileB = spillDir.appendingPathComponent("failed-save-\(idB.uuidString)-g1.md")
        try bytesA.write(to: fileA)
        try bytesB.write(to: fileB)

        func makeIndexEntry(id: UUID, filename: String, data: Data) -> [String: Any] {
            [
                "id": id.uuidString,
                "originIncidentID": id.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 0,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(data),
                "snapshotByteSize": data.count,
                "spilledFilename": filename,
                "storageGeneration": 1,
                "metadataRevision": 0,
                "defaultFilename": "FluxMarkdown-report.md",
                "isArchivedOldestDraft": false,
                "needsMaterialReassembly": false,
                "unverifiableMaterialBaseline": false,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "snapshotCorrupted": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false
            ]
        }
        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [
                makeIndexEntry(id: idA, filename: fileA.lastPathComponent, data: bytesA),
                makeIndexEntry(id: idB, filename: fileB.lastPathComponent, data: bytesB),
            ]
        ]
        try JSONSerialization.data(withJSONObject: indexObj).write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        // Scan #1: A reads cleanly, B fails transiently with EIO.
        var failB = true
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            if failB && url.lastPathComponent == fileB.lastPathComponent {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try Data(contentsOf: url)
        }
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scan1Done = false
        store.reconcilePersistedFailedSavesOnLaunch { scan1Done = true }
        XCTAssertTrue(waitUntil { scan1Done })
        XCTAssertEqual(store.failedReportSaves.first(where: { $0.id == idA })?.snapshotCorrupted, false)
        XCTAssertFalse(store.hasCorruptedFailedSaveWarning)
        XCTAssertTrue(store.hasIncompleteFailedSaveInventory)

        // Damage A on disk and restore B, then Retry Loading Saved Reports!
        try Data("Incident: \(idA.uuidString)\nTRUNC".utf8).write(to: fileA)
        failB = false
        var scan2Done = false
        store.reconcilePersistedFailedSavesOnLaunch { scan2Done = true }
        XCTAssertTrue(waitUntil { scan2Done })
        XCTAssertEqual(store.failedReportSaves.first(where: { $0.id == idA })?.snapshotCorrupted, true, "H-08: Existing row A must refresh to corrupted immediately")
        XCTAssertNotNil(store.failedReportSaves.first(where: { $0.id == idB }))
        XCTAssertTrue(store.hasCorruptedFailedSaveWarning, "H-08: Aggregate warning must turn ON immediately")

        // Repair A byte-for-byte on disk and rescan -> clears corruption & aggregate warning immediately!
        try bytesA.write(to: fileA)
        var scan3Done = false
        store.reconcilePersistedFailedSavesOnLaunch { scan3Done = true }
        XCTAssertTrue(waitUntil { scan3Done })
        XCTAssertEqual(store.failedReportSaves.first(where: { $0.id == idA })?.snapshotCorrupted, false, "H-08: Repaired row A must clear corrupted immediately")
        XCTAssertFalse(store.hasCorruptedFailedSaveWarning, "H-08: Aggregate warning must clear immediately after repair")
    }

    // MARK: - H-09 (P2): Delayed canonical lookup from symlink target A never delivers A to retargeted B

    @MainActor
    func testH09_DelayedCanonicalLookupFromSymlinkTargetANeverDeliversAToRetargetedB() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h09", isDirectory: true)
        let dirA = dir.appendingPathComponent("targetA", isDirectory: true)
        let dirB = dir.appendingPathComponent("targetB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let realA = dirA.appendingPathComponent("data.tsv")
        let realB = dirB.appendingPathComponent("data.tsv")
        try "col1\tcol2\nA1\tA2\n".write(to: realA, atomically: true, encoding: .utf8)
        try "col1\tcol2\nB1\tB2\n".write(to: realB, atomically: true, encoding: .utf8)

        let linkDir = dir.appendingPathComponent("current")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: dirA)
        let linkFile = linkDir.appendingPathComponent("data.tsv")

        let canonA = realA.resolvingSymlinksInPath().path
        let canonB = realB.resolvingSymlinksInPath().path
        ReadingJourneyStore.shared.save(.init(id: "", hash: "", index: 0, top: 0, scrollY: 111, zoom: 1.2), for: realA, canonicalPath: canonA)
        ReadingJourneyStore.shared.save(.init(id: "", hash: "", index: 0, top: 0, scrollY: 777, zoom: 1.5), for: realB, canonicalPath: canonB)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator()
        coord.tsvCanonicalGraceSecondsForTesting = 0.02

        let lock = NSLock()
        var resolverCalls = 0
        var releaseA = DispatchSemaphore(value: 0)
        var enteredA = false
        defer { releaseA.signal() }
        coord.canonicalPathResolverForTesting = { _ in
            let callIndex: Int = lock.withLock {
                resolverCalls += 1
                return resolverCalls
            }
            if callIndex == 1 {
                lock.withLock { enteredA = true }
                _ = releaseA.wait(timeout: .now() + 5.0)
                return canonA
            }
            return canonB
        }

        var boundDocIDs: [String] = []
        coord.bindReadingIdentityEvaluatorForTesting = { docID, _, _ in
            boundDocIDs.append(docID)
        }

        coord.bindForTesting(webView: webView, fileURL: linkFile, rendererReady: true)
        coord.triggerRenderForTesting(content: "col1\tcol2\nA1\tA2\n", in: webView, fileURL: linkFile)
        XCTAssertTrue(waitUntil { lock.withLock { enteredA } && coord.isDOMMountedForTesting })

        // Seed initial revision for A so the retargeted reload sees a revision change, then retarget symlink A -> B!
        var initReloadDone = false
        coord.triggerReloadFromDiskForTesting(url: linkFile, force: true, isReconciliation: true) { _ in initReloadDone = true }
        XCTAssertTrue(waitUntil { initReloadDone })

        try FileManager.default.removeItem(at: linkDir)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: dirB)

        var reloadBDone = false
        coord.triggerReloadFromDiskForTesting(url: linkFile, force: true) { _ in reloadBDone = true }
        XCTAssertTrue(waitUntil { reloadBDone })

        // Release stale A resolver AFTER B!
        releaseA.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let docIDA = ReadingJourneyStore.documentID(canonicalPath: canonA)
        let docIDB = ReadingJourneyStore.documentID(canonicalPath: canonB)
        XCTAssertFalse(boundDocIDs.contains(docIDA), "H-09: Stale target A must NEVER be bound after retargeting to B")
        XCTAssertTrue(coord.currentCanonicalFilePathForTesting == canonB || boundDocIDs.contains(docIDB), "H-09: Target B must be bound")
        _ = releaseA
    }

    // MARK: - H-10 (P2): Initial matching disk reconciliation retains pending canonical reading restore

    @MainActor
    func testH10_InitialMatchingDiskReconciliationRetainsPendingCanonicalReadingRestore() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h10", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tsv = dir.appendingPathComponent("table.tsv")
        let body = "a\tb\n1\t2\n"
        try body.write(to: tsv, atomically: true, encoding: .utf8)

        let canon = tsv.resolvingSymlinksInPath().path
        ReadingJourneyStore.shared.save(.init(id: "", hash: "", index: 0, top: 0, scrollY: 333, zoom: 1.25), for: tsv, canonicalPath: canon)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator()
        coord.tsvCanonicalGraceSecondsForTesting = 0.02

        let lock = NSLock()
        var resolverEntered = false
        let releaseResolver = DispatchSemaphore(value: 0)
        defer { releaseResolver.signal() }
        coord.canonicalPathResolverForTesting = { _ in
            lock.withLock { resolverEntered = true }
            _ = releaseResolver.wait(timeout: .now() + 5.0)
            return canon
        }

        var boundDocIDs: [String] = []
        coord.bindReadingIdentityEvaluatorForTesting = { docID, _, _ in
            boundDocIDs.append(docID)
        }

        coord.bindForTesting(webView: webView, fileURL: tsv, rendererReady: true)
        coord.triggerRenderForTesting(content: body, in: webView, fileURL: tsv)
        XCTAssertTrue(waitUntil { lock.withLock { resolverEntered } && coord.isDOMMountedForTesting })

        // Finish matching initial disk reconciliation (previousKnownRev == nil) BEFORE resolver returns!
        var reconDone = false
        coord.triggerReloadFromDiskForTesting(url: tsv, force: true, isReconciliation: true) { _ in reconDone = true }
        XCTAssertTrue(waitUntil { reconDone })

        // Now release resolver -> current document canonical identity MUST bind and restore!
        releaseResolver.signal()
        let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: canon)
        XCTAssertTrue(waitUntil(timeout: 3.0) { boundDocIDs.contains(expectedDocID) }, "H-10: Pending canonical reading restore must survive initial matching disk reconciliation")
        XCTAssertEqual(boundDocIDs.filter { $0 == expectedDocID }.count, 1)
    }

    // MARK: - H-11 (P2): Authoritative direct path invalidates stale async lookup and preserves deferred placement

    @MainActor
    func testH11_AuthoritativeDirectPathInvalidatesStaleAsyncWindowLookupAndPreservesDeferredPlacement() {
        let store = DocumentWindowPlacementStore()
        let pURL = isolation.rootDirectory.appendingPathComponent("link.md")
        let canonA = isolation.rootDirectory.appendingPathComponent("realA.md").path
        let canonB = isolation.rootDirectory.appendingPathComponent("realB.md").path

        let win = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        openedWindows.append(win)

        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = pURL
        coord.monitor(window: win, startupPhase: .applyingDefault, ownedFrameVersion: nil)

        // Queue a placement for B and pause A's async lookup.
        let placementB = SearchWindowPlacement(
            frame: NSRect(x: 200, y: 200, width: 700, height: 500),
            displayID: 1
        )!
        store.set(placementB, for: pURL, canonicalPath: canonB)

        let lock = NSLock()
        var enteredA = false
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }
        WindowAccessor.canonicalPathResolverForTesting = { _ in
            lock.withLock { enteredA = true }
            _ = releaseA.wait(timeout: .now() + 5.0)
            return canonA
        }

        var lookupACompleted = false
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(
            for: win,
            url: pURL,
            coordinator: coord,
            store: store
        ) { _ in
            lookupACompleted = true
        }
        XCTAssertTrue(waitUntil { lock.withLock { enteredA } })

        // Authoritative direct path B arrives while window is in simulated full screen -> caches B and defers B's placement!
        _ = WindowAccessor.applyPendingSearchPlacement(
            to: win,
            for: pURL,
            canonicalPath: canonB,
            store: store,
            ownerID: coord.attachmentID,
            fullScreenContextProvider: { _ in true }
        )
        XCTAssertEqual(WindowAccessor.cachedCanonicalPathForTesting(for: win, url: pURL), canonB)
        XCTAssertEqual(WindowAccessor.deferredSearchPlacementCanonicalPathForTesting(for: win), canonB)

        // Release delayed A lookup -> MUST NOT overwrite cache with A or discard B's deferred placement!
        releaseA.signal()
        XCTAssertTrue(waitUntil { lookupACompleted })
        XCTAssertEqual(WindowAccessor.cachedCanonicalPathForTesting(for: win, url: pURL), canonB, "H-11: Cache must remain B")
        XCTAssertEqual(WindowAccessor.deferredSearchPlacementCanonicalPathForTesting(for: win), canonB, "H-11: Deferred placement B must survive delayed A lookup")

        // Leaving simulated full screen consumes B's placement exactly once!
        let screens = [SearchWindowPlacement.Screen(id: 1, visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900))]
        let applied = WindowAccessor.applyPendingSearchPlacement(
            to: win,
            for: pURL,
            canonicalPath: nil,
            store: store,
            ownerID: coord.attachmentID,
            fullScreenContextProvider: { _ in false },
            screensProvider: { screens }
        )
        XCTAssertNotNil(applied, "H-11: Placement B must be applied after leaving full screen")
        XCTAssertNil(store.peekID(for: pURL, canonicalPath: canonB, allowBlockingResolve: false), "H-11: Placement B must be consumed once")
        coord.stopMonitoring()
    }

    // MARK: - H-12 (P2): Attachment Review rejects draft superseded by intervening successful refresh

    @MainActor
    func testH12_AttachmentReviewRejectsDraftSupersededByInterveningSuccessfulRefresh() throws {
        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "load-renderer")
        let keyK = String(repeating: "a", count: 64)
        let jobV1 = FeedbackAttachmentJob(
            incident: inc,
            notes: "V1",
            includeDiagnostics: true,
            document: "",
            displayName: "doc.md",
            fingerprint: String(repeating: "b", count: 64),
            key: keyK,
            receipt: nil,
            sharePublic: false,
            opened: false,
            linked: false,
            created: Date(),
            zipSHA256: String(repeating: "c", count: 64),
            zipSize: 128,
            uploadState: .staged,
            revision: 1
        )
        let jobV2SameKey = FeedbackAttachmentJob(
            incident: inc,
            notes: "V2_UPDATED",
            includeDiagnostics: true,
            document: "",
            displayName: "doc.md",
            fingerprint: String(repeating: "b", count: 64),
            key: keyK,
            receipt: nil,
            sharePublic: false,
            opened: false,
            linked: false,
            created: Date(),
            zipSHA256: String(repeating: "c", count: 64),
            zipSize: 128,
            uploadState: .staged,
            revision: 2
        )

        func runScenario(refreshedJobs: [FeedbackAttachmentJob], expectOpened: Bool) {
            let file = isolation.rootDirectory.appendingPathComponent("fu-\(UUID().uuidString).json")
            var currentListed = [jobV1]
            let controller = FeedbackFollowUpController(
                file: file,
                openURL: { _ in true },
                defaults: makeIsolatedDefaults(),
                attachmentJobsProvider: { currentListed }
            )
            var initialLoaded = false
            controller.reloadAttachmentJobs { initialLoaded = true }
            XCTAssertTrue(waitUntil { initialLoaded })

            let lock = NSLock()
            var loadCount = 0
            var enteredSecondRead = false
            let releaseSecondRead = DispatchSemaphore(value: 0)
            defer { releaseSecondRead.signal() }
            controller.attachmentMetadataLoaderForTesting = { _ in
                let count = lock.withLock {
                    loadCount += 1
                    return loadCount
                }
                if count == 2 {
                    lock.withLock { enteredSecondRead = true }
                    _ = releaseSecondRead.wait(timeout: .now() + 5.0)
                }
                return jobV1
            }

            var presented = 0
            controller.showReviewedDraftHandler = { _ in presented += 1 }

            var outcome: AttachmentReviewOutcome?
            controller.reviewAttachmentJobWithOutcome(jobV1) { outcome = $0 }
            XCTAssertTrue(waitUntil { lock.withLock { enteredSecondRead } })

            // Intervening successful refresh completes BEFORE Review's second read finishes!
            currentListed = refreshedJobs
            var refreshed = false
            controller.reloadAttachmentJobs { refreshed = true }
            XCTAssertTrue(waitUntil { refreshed })

            releaseSecondRead.signal()
            XCTAssertTrue(waitUntil { outcome != nil })

            if expectOpened {
                XCTAssertEqual(outcome, .opened)
                XCTAssertEqual(presented, 1)
            } else {
                XCTAssertEqual(outcome, .changedOrRemoved)
                XCTAssertEqual(presented, 0)
            }
        }

        runScenario(refreshedJobs: [], expectOpened: false)
        runScenario(refreshedJobs: [jobV2SameKey], expectOpened: false)
        runScenario(refreshedJobs: [jobV1], expectOpened: true)
    }

    // MARK: - H-13 (P2): Relaunch gates both deferred & immediate branches on standard UserDefaults synchronization

    @MainActor
    func testH13_RelaunchAbortsIntoRecoveryWhenStandardDefaultsSynchronizeFailsInBothModes() {
        for deferred in [false, true] {
            var standardSyncOK = false
            var launchCalls = 0
            var terminateCalls = 0
            var failureStages: [String] = []
            var retryClosure: (() -> Void)?

            let coord = AppRelaunchCoordinator(
                flushPreferencesDetailed: { cb in
                    cb(.init(preferencesSaved: true, historySaved: true, historyUnreadableOnDisk: false))
                },
                launchReplacement: { _, done in
                    launchCalls += 1
                    done(true, nil)
                },
                terminateApp: {
                    terminateCalls += 1
                },
                presentFailure: { incident, _, retry in
                    failureStages.append(incident.stage ?? "")
                    retryClosure = retry
                },
                deferLaunchUntilTerminationConfirmed: deferred,
                synchronizeStandardDefaults: { standardSyncOK }
            )

            coord.requestRelaunch()
            XCTAssertTrue(waitUntil { !failureStages.isEmpty })
            XCTAssertEqual(failureStages, ["preference-save"], "H-13 (deferred=\(deferred)): must route false standard sync to preference-save failure")
            XCTAssertEqual(launchCalls, 0)
            XCTAssertEqual(terminateCalls, 0)
            XCTAssertFalse(coord.isRelaunching)
            XCTAssertFalse(coord.hasPendingConfirmedRelaunch)

            // Recover standard sync and invoke retry -> succeeds once!
            standardSyncOK = true
            retryClosure?()
            if deferred {
                XCTAssertTrue(waitUntil { terminateCalls == 1 && coord.hasPendingConfirmedRelaunch })
                XCTAssertEqual(launchCalls, 0)
            } else {
                XCTAssertTrue(waitUntil { launchCalls == 1 && terminateCalls == 1 })
            }
        }
    }

    // MARK: - H-14 (P2): Editor reconciliation bounds slow/growing baseline reads under global lock

    func testH14_EditorReconciliationUsesBoundedLedgerReaderUnderLockForStalledOrGrowingFile() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h14", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")

        let baseline = dir.appendingPathComponent("baseline.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: baseline, atomically: true, encoding: .utf8)

        // 1. Stalled reader bounded by shortened deadline releases lock cleanly!
        let releaseSlow = DispatchSemaphore(value: 0)
        defer { releaseSlow.signal() }
        QuickLookRegistration.ledgerReadTimeoutForTesting = 0.08
        QuickLookRegistration.ledgerFileReaderForTesting = { _, _ in
            _ = releaseSlow.wait(timeout: .now() + 5.0)
            return .data(Data(#"{"public.markdown":"com.example.Editor"}"#.utf8))
        }
        var roleWrites = 0
        let start = ProcessInfo.processInfo.systemUptime
        let outcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baseline,
            setRoleHandlerProvider: { _, _, _ in roleWrites += 1; return noErr }
        )
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertEqual(outcome, .failed(stage: "reconcile-read-baseline", reason: .operationFailed))
        XCTAssertEqual(roleWrites, 0)
        XCTAssertLessThan(elapsed, 2.0, "H-14: Stalled baseline read must time out boundedly")
        releaseSlow.signal()

        // 2. Second operation can immediately acquire global lock and succeed cleanly!
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        let validCommitted = dir.appendingPathComponent("committed.json")
        try #"{"schemaVersion":2,"transactionID":"tx-h14","transactionState":"committed","editorsRestored":true}"#.write(to: validCommitted, atomically: true, encoding: .utf8)
        XCTAssertEqual(QuickLookRegistration.reconcileEditorBaselineDetailed(from: validCommitted), .succeeded)

        // 3. Oversized file exceeding maxLedgerBytes (256 KiB) fails closed without role writes!
        let oversized = dir.appendingPathComponent("oversized.json")
        let hugePayload = Data(repeating: 0x20, count: QuickLookRegistration.maxLedgerBytes + 1024)
        try hugePayload.write(to: oversized)
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(
                from: oversized,
                setRoleHandlerProvider: { _, _, _ in roleWrites += 1; return noErr }
            ),
            .failed(stage: "reconcile-read-baseline", reason: .operationFailed)
        )
        XCTAssertEqual(roleWrites, 0)
    }

    // MARK: - H-15 (P2): Reopened Settings retains original contextual reporting incident for failed usage preference write

    @MainActor
    func testH15_ReopenedSettingsRetainsContextualReportingIncidentForFailedUsagePreferenceWrite() throws {
        let coordinator = UsageTelemetryWriteCoordinator()
        var writeCalls = 0
        var shouldSave = false
        var alertIncidentID: UUID?

        let controller1 = UsageTelemetrySettingController(
            telemetry: .shared,
            initialLoadState: .resolved(.disabled),
            writeCoordinator: coordinator,
            readAvailability: { cb in cb(.disabled) },
            writeEnabled: { _, cb in
                writeCalls += 1
                cb(shouldSave)
            },
            presentFailure: { _, _ in
                alertIncidentID = coordinator.failedWrite(for: .shared)?.incident.id
            }
        )

        // Fail preference write on controller1.
        controller1.applyEnabled(true)
        XCTAssertTrue(waitUntil { alertIncidentID != nil && controller1.lastFailedWrite != nil })
        let originalIncidentID = try XCTUnwrap(alertIncidentID)
        XCTAssertEqual(controller1.lastFailedWrite?.incident.stage, "usage-enable")
        XCTAssertEqual(writeCalls, 1)

        // Recreate Settings controller (simulating closing & reopening Settings window!).
        let controller2 = UsageTelemetrySettingController(
            telemetry: .shared,
            initialLoadState: .resolved(.disabled),
            writeCoordinator: coordinator,
            readAvailability: { cb in cb(.disabled) },
            writeEnabled: { _, cb in
                writeCalls += 1
                cb(shouldSave)
            },
            presentFailure: { _, _ in }
        )

        var reportedDraft: IncidentDraft?
        controller2.failedWriteReportHandlerForTesting = { d, _ in reportedDraft = d }
        controller2.reportFailedWrite(review: false)

        let reported = try XCTUnwrap(reportedDraft)
        XCTAssertEqual(reported.incident.id, originalIncidentID, "H-15: Reopened Settings must report the exact original incident")
        XCTAssertEqual(reported.incident.stage, "usage-enable")
        XCTAssertEqual(writeCalls, 1, "H-15: Reporting from inline notice must NOT trigger another preference write")

        // Successful retry clears failed write notice and incident!
        shouldSave = true
        controller2.applyEnabled(true)
        XCTAssertTrue(waitUntil { controller2.lastFailedWrite == nil && coordinator.failedWrite(for: .shared) == nil })
        XCTAssertEqual(writeCalls, 2)
    }

    // MARK: - H-16 (P3): Settled link click targets are pruned while held older same-target clicks stay blocked

    @MainActor
    func testH16_LinkClickTargetBookkeepingPrunesSettledTargetsWhileBlockingDelayedOlderClicks() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h16", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let origin = dir.appendingPathComponent("origin.md")
        try "# Origin\n".write(to: origin, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator()
        coord.bindForTesting(webView: webView, fileURL: origin, rendererReady: true)
        coord.setCanonicalFilePathForTesting(origin.resolvingSymlinksInPath().path)

        let heldTarget = dir.appendingPathComponent("race.md")
        try "# Race\n".write(to: heldTarget, atomically: true, encoding: .utf8)

        var heldFirstOpenCallback: ((Error?) -> Void)?
        var completedUnique = 0
        coord.documentOpenerForTesting = { url, done in
            if url.lastPathComponent == "race.md" && heldFirstOpenCallback == nil {
                heldFirstOpenCallback = done
                return
            }
            completedUnique += 1
            done(nil)
        }

        // Start click 1 on race.md (held in flight), then click 2 on race.md (completes immediately).
        coord.handleLinkClickForTesting(href: "race.md")
        XCTAssertTrue(waitUntil { heldFirstOpenCallback != nil })
        coord.handleLinkClickForTesting(href: "race.md")
        XCTAssertTrue(waitUntil { completedUnique == 1 })

        // Complete 25 unique link targets -> all settled targets must be pruned so only held race.md remains!
        for i in 0..<25 {
            let f = dir.appendingPathComponent("target-\(i).md")
            try "# T\(i)\n".write(to: f, atomically: true, encoding: .utf8)
            coord.handleLinkClickForTesting(href: "target-\(i).md")
        }
        XCTAssertTrue(waitUntil { completedUnique == 26 && coord.retainedLinkClickTargetCountForTesting == 1 }, "H-16: All 25 settled targets must be pruned, leaving only held race.md")

        // Now deliver delayed failure on held click 1 of race.md -> must be ignored (no failure notice!) and prune race.md!
        heldFirstOpenCallback?(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError))
        XCTAssertTrue(waitUntil { coord.retainedLinkClickTargetCountForTesting == 0 })
        let notices = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertTrue(notices.isEmpty, "H-16: Delayed older click 1 failure must NOT surface after newer click 2 succeeded")
    }
}
