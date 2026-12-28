import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 42 Wave R42-3 (Host App: F-01..F-17).
final class Round42HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r42-host")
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
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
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
            FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = nil
            FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
            FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = nil
            GeneralFeedbackDraftStore.recoveredDraftReadTimeoutForTesting = nil
            GeneralFeedbackDraftStore.shared.reset()
        }
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.inheritedGlobalLockFDForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        ErrorFeedback.materialPresenter = nil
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
        userEditedDiag: Bool = false,
        customDiag: String? = nil,
        diagContentRev: UInt64 = 0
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
            notesCopiedFromParent: true,
            alternateSnapshot: nil,
            additionalAlternates: []
        )
    }

    /// R43 F-16: Route ZIP extraction through the shared bounded subprocess runner.
    private func extractZIPEntryBytes(from zipURL: URL, entry: String) throws -> Data {
        try extractZIPEntryBytesBounded(from: zipURL, entry: entry)
    }

    /// R43 F-27: Verify both raw-byte absence AND valid UTF-8 decoding so a malformed/invalid-UTF-8
    /// prefix before a leaked marker can never falsely pass cleared-history checks.
    private func validateCleanUTF8DiagnosticsBytes(_ data: Data, forbidding marker: String) -> String? {
        if data.range(of: Data(marker.utf8)) != nil {
            return "Raw diagnostics bytes contain forbidden marker '\(marker)'"
        }
        guard let decoded = String(data: data, encoding: .utf8) else {
            return "Diagnostics entry is not valid UTF-8 (\(data.count) bytes)"
        }
        if decoded.contains(marker) {
            return "Decoded diagnostics text contains forbidden marker '\(marker)'"
        }
        return nil
    }

    // MARK: - F-01 (P0): Retrying a failed draft load never overwrites newer local notes/diagnostics with higher disk rev

    @MainActor
    func testF01_RetryAfterFailedLoadPreservesNewerLocalNotesAndDiagnosticsOptOutOverHigherDiskRevision() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let highDiskRev = ErrorFeedback.nextEditRevision(for: incidentID) + 500
        let spillURL = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        let diskState = makePreservedState(
            sample: "# Saved sample",
            notes: "Old disk notes at high rev",
            textRev: highDiskRev,
            includeDiagnostics: true,
            diagRev: highDiskRev,
            explicitDiag: true,
            userEditedDiag: true,
            customDiag: "Old disk custom diagnostics at high rev",
            diagContentRev: highDiskRev
        )
        try JSONEncoder().encode(diskState).write(to: spillURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30)],
            ofItemAtPath: spillURL.path
        )

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        let scanDone = expectation(description: "f01 scan")
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone.fulfill() }
        wait(for: [scanDone], timeout: 3.0)
        XCTAssertTrue(store.recoveredUnsentDrafts.contains(where: { $0.incidentID == incidentID }))

        // Fail initial materials read so process edit counter for incidentID has NOT been rebased to highDiskRev.
        var failReads = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if failReads {
                throw CocoaError(.fileReadNoPermission)
            }
            return try Data(contentsOf: url)
        }

        var matWindow: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { draft in
            let w = FeedbackMaterialWindow(draft)
            if let nsWin = w.window { self.openedWindows.append(nsWin) }
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            matWindow = w
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            matWindow?.hasCompletedInitialSpillProbeForTesting == true
                && store.activeRecoveredDraftLoadFailure != nil
        })

        // Type replacement notes at low local revision (< highDiskRev) AND opt out of diagnostics!
        store.notes = "Fresh replacement notes typed after failure"
        store.includeDiagnostics = false
        XCTAssertLessThan(store.notesEditRevision, highDiskRev)
        XCTAssertLessThan(store.diagnosticsEditRevision, highDiskRev)

        // Make file readable and trigger Try Again in parent.
        failReads = false
        let retryDone = expectation(description: "f01 retry")
        var retryOK = false
        store.retryLoadingRecoveredDraft { ok in
            retryOK = ok
            retryDone.fulfill()
        }
        wait(for: [retryDone], timeout: 3.0)
        XCTAssertTrue(retryOK)

        // Replacement notes and diagnostics opt-out MUST survive with revisions strictly > highDiskRev!
        XCTAssertEqual(store.notes, "Fresh replacement notes typed after failure")
        XCTAssertFalse(store.includeDiagnostics)
        XCTAssertGreaterThan(store.notesEditRevision, highDiskRev)
        XCTAssertGreaterThan(store.diagnosticsEditRevision, highDiskRev)

        // Unedited diagnostics text from disk may adopt without overriding opt-out.
        XCTAssertEqual(store.diagnostics, "Old disk custom diagnostics at high rev")

        // Open materials window AND quit snapshot must reflect the fresh replacement notes and opt-out!
        if let w = matWindow {
            XCTAssertEqual(w.draftNotesForTesting, "Fresh replacement notes typed after failure")
            XCTAssertFalse(w.includeDiagnosticsStateForTesting)
        }
        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        let flushDone = expectation(description: "f01 quit flush")
        var flushed = false
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 3.0) { ok in
            flushed = ok
            flushDone.fulfill()
        }
        wait(for: [flushDone], timeout: 4.0)
        XCTAssertTrue(flushed)

        let spillFiles = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(incidentID.uuidString) && $0.pathExtension == "json" }
        let savedOwners = spillFiles.compactMap { url -> FeedbackMaterialWindow.RetainedConflictSnapshot? in
            guard let data = try? Data(contentsOf: url),
                  let state = try? JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: data) else { return nil }
            return state.parentOwnerSnapshot()
        }
        XCTAssertTrue(
            savedOwners.contains(where: { $0.notes == "Fresh replacement notes typed after failure" && !$0.includeDiagnostics }),
            "F-01: Quit snapshot must persist replacement notes and diagnostics opt-out"
        )
    }

    // MARK: - F-02 (P1): Missing target generation never blesses shortened or foreign-origin sibling as exact copy

    @MainActor
    func testF02_MissingTargetQuarantinesShortenedSameOriginSiblingAndRejectsDifferentOriginSibling() throws {
        // Case A: Shortened same-origin sibling -> quarantined (snapshotCorrupted = true, original digest/size kept)
        let dirA = isolation.rootDirectory.appendingPathComponent("f02-shortened", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = dirA

        let rowID = UUID()
        let originID = UUID()
        let originalBody = "Incident: \(originID.uuidString)\nFull original unsaved report text with lots of details."
        let originalBytes = Data(originalBody.utf8)
        let originalDigest = FeedbackAttachmentClient.digest(originalBytes)
        let truncatedBody = "Incident: \(originID.uuidString)\nTrunc"
        let g1URL = dirA.appendingPathComponent("failed-save-\(rowID.uuidString)-g1.md")
        try Data(truncatedBody.utf8).write(to: g1URL)

        let idxA: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": rowID.uuidString,
                "originIncidentID": originID.uuidString,
                "originNotesRevision": 2,
                "originDiagnosticsRevision": 0,
                "originDiagnosticsContentRevision": 0,
                "originSaveRequestID": 2,
                "snapshotDigestSHA256": originalDigest,
                "snapshotByteSize": originalBytes.count,
                "spilledFilename": "failed-save-\(rowID.uuidString)-g2.md",
                "storageGeneration": 2,
                "metadataRevision": 2,
                "defaultFilename": "FluxMarkdown-report.md",
                "isArchivedOldestDraft": false,
                "needsMaterialReassembly": false,
                "unverifiableMaterialBaseline": false,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "snapshotCorrupted": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: idxA).write(to: dirA.appendingPathComponent("failed-saves-index.json"))

        let storeA = GeneralFeedbackDraftStore()
        let doneA = expectation(description: "f02a")
        storeA.reconcilePersistedFailedSavesOnLaunch { doneA.fulfill() }
        wait(for: [doneA], timeout: 3.0)

        XCTAssertNotNil(storeA.failedSaveInventoryFailure)
        let recoveredA = try XCTUnwrap(storeA.failedReportSaves.first)
        XCTAssertTrue(recoveredA.snapshotCorrupted, "F-02: Truncated same-origin sibling must be quarantined as snapshotCorrupted=true")
        XCTAssertEqual(recoveredA.snapshotDigestSHA256, originalDigest, "F-02: Original digest must be preserved")
        XCTAssertEqual(recoveredA.snapshotByteSize, originalBytes.count, "F-02: Original byte size must be preserved")

        // Attempting ordinary Save Elsewhere (non-salvage) must NOT succeed or retire the row!
        let exportDest = isolation.rootDirectory.appendingPathComponent("f02a-out.md")
        let retryDone = expectation(description: "f02a retry")
        var retrySucceeded = true
        storeA.retrySaveFailedReportSnapshot(
            recoveredA.id,
            to: exportDest
        ) { ok in
            retrySucceeded = ok
            retryDone.fulfill()
        }
        wait(for: [retryDone], timeout: 3.0)
        XCTAssertFalse(retrySucceeded, "F-02: Normal Save Elsewhere must refuse quarantined mismatched sibling")
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportDest.path))
        XCTAssertEqual(storeA.failedReportSaves.count, 1, "F-02: Quarantined row must not retire via normal Save Elsewhere")

        // Case B: Sibling with a DIFFERENT valid Incident UUID -> must NOT be adopted under rowB's parent metadata!
        let dirB = isolation.rootDirectory.appendingPathComponent("f02-foreign-origin", isDirectory: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = dirB

        let rowIDB = UUID()
        let expectedOriginB = UUID()
        let foreignOriginB = UUID()
        let foreignBody = "Incident: \(foreignOriginB.uuidString)\nCompletely unrelated foreign report"
        let g1URLB = dirB.appendingPathComponent("failed-save-\(rowIDB.uuidString)-g1.md")
        try Data(foreignBody.utf8).write(to: g1URLB)

        let idxB: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": rowIDB.uuidString,
                "originIncidentID": expectedOriginB.uuidString,
                "originNotesRevision": 5,
                "originDiagnosticsRevision": 0,
                "originDiagnosticsContentRevision": 0,
                "originSaveRequestID": 5,
                "snapshotDigestSHA256": originalDigest,
                "snapshotByteSize": originalBytes.count,
                "spilledFilename": "failed-save-\(rowIDB.uuidString)-g2.md",
                "storageGeneration": 2,
                "metadataRevision": 2,
                "defaultFilename": "FluxMarkdown-report.md",
                "isArchivedOldestDraft": false,
                "needsMaterialReassembly": false,
                "unverifiableMaterialBaseline": false,
                "materialsDriftDetected": false,
                "materialReadFailed": false,
                "snapshotCorrupted": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: idxB).write(to: dirB.appendingPathComponent("failed-saves-index.json"))

        let storeB = GeneralFeedbackDraftStore()
        let doneB = expectation(description: "f02b")
        storeB.reconcilePersistedFailedSavesOnLaunch { doneB.fulfill() }
        wait(for: [doneB], timeout: 3.0)

        XCTAssertNotNil(storeB.failedSaveInventoryFailure)
        // Foreign-origin sibling must NEVER be adopted under expectedOriginB!
        XCTAssertFalse(
            storeB.failedReportSaves.contains(where: { $0.originIncidentID == expectedOriginB && $0.spilledSnapshotURL == g1URLB }),
            "F-02: Sibling with a different Incident UUID must not be adopted under rowB's origin metadata"
        )
    }

    // MARK: - F-03 (P1): Delayed metadata-only promotion retires superseded generation N so dismissed row never returns

    @MainActor
    func testF03_MetadataOnlyPromotionOfPendingReplacementRetiresSupersededGenerationSoDismissedRowNeverResurrects() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f03-failed-saves", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = dir

        let store = GeneralFeedbackDraftStore()
        store.notes = "Failed report content for F-03"
        let dest = isolation.rootDirectory.appendingPathComponent("f03-target.md")

        // 1) First failed save produces indexed generation 1.
        let fail1 = expectation(description: "fail 1")
        store.saveReportAsyncDetailed(
            to: dest,
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        ) { _, _ in fail1.fulfill() }
        wait(for: [fail1], timeout: 3.0)
        XCTAssertTrue(waitUntil(timeout: 3.0) { store.failedReportSaves.first?.spilledSnapshotURL != nil })
        let g1URL = try XCTUnwrap(store.failedReportSaves.first?.spilledSnapshotURL)
        let rowID = try XCTUnwrap(store.failedReportSaves.first?.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: g1URL.path))

        // 2) Make g1 temporarily unreadable for duplicate verification AND fail index write once on save #2
        //    so generation 2 is written as pending-unindexed while g1 stays intact on disk!
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            if url.lastPathComponent == g1URL.lastPathComponent {
                throw CocoaError(.fileReadNoPermission)
            }
            return try Data(contentsOf: url)
        }
        var failNextIndexWrite = true
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { data, url in
            if failNextIndexWrite {
                failNextIndexWrite = false
                throw CocoaError(.fileWriteNoPermission)
            }
            try data.write(to: url, options: .atomic)
        }

        let fail2 = expectation(description: "fail 2")
        store.saveReportAsyncDetailed(
            to: dest,
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        ) { _, _ in fail2.fulfill() }
        wait(for: [fail2], timeout: 3.0)
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            store.failedReportSaves.first?.pendingUnindexedSpillURL != nil
                && store.failedReportSaves.first?.pendingUnindexedSpillURL != g1URL
        })
        let g2URL = try XCTUnwrap(store.failedReportSaves.first?.pendingUnindexedSpillURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: g1URL.path), "g1 should still exist before metadata promotion")
        XCTAssertTrue(FileManager.default.fileExists(atPath: g2URL.path), "g2 should exist on disk")

        // 3) Restore normal I/O and toggle failure diagnostics -> triggers metadata-only persistFailedSaveIndexAsync
        //    which promotes pending g2 AND MUST durably retire & unlink superseded g1!
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
        store.setFailedReportSaveIncludeDiagnostics(rowID, false)
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            !FileManager.default.fileExists(atPath: g1URL.path)
                && store.failedReportSaves.first?.spilledSnapshotURL == g2URL
        }, "F-03: Metadata-only promotion of g2 must retire and unlink superseded g1")

        // 4) Dismiss the row after commit and relaunch a fresh store -> MUST NOT resurrect!
        let dismissDone = expectation(description: "f03 dismiss")
        store.dismissFailedReportSave(rowID) { dismissDone.fulfill() }
        wait(for: [dismissDone], timeout: 3.0)
        XCTAssertTrue(store.failedReportSaves.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: g2URL.path))

        let relaunched = GeneralFeedbackDraftStore()
        let relaunchDone = expectation(description: "f03 relaunch")
        relaunched.reconcilePersistedFailedSavesOnLaunch { relaunchDone.fulfill() }
        wait(for: [relaunchDone], timeout: 3.0)
        XCTAssertTrue(relaunched.failedReportSaves.isEmpty, "F-03: Dismissed report must NEVER return on relaunch")
    }

    // MARK: - F-04 (P1): Sparse role-handlers snapshot with only `all` set restores external default when live is self

    func testF04_SparseAllOnlyRoleSnapshotRestoresExternalDefaultAcrossRepairDelayedVerifyAndInterruptedLedger() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f04-ql", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let appexURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: appexURL, withIntermediateDirectories: true)

        let selfID = "com.xykong.Markdown"
        let externalID = "com.example.Editor"
        let thirdPartyViewer = "com.example.DistinctViewer"

        // Live roles all start at self (and stay at self across lsregister).
        var liveAll: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, selfID) })
        var liveViewer: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, selfID) })
        var liveEditor: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, selfID) })

        // Sparse snapshot: ONLY "all" set (omitting "viewer" and "editor", just like captureRoleHandlers omits nil roles).
        var sparseRoles: [String: [String: String]] = [:]
        var flatEditors: [String: String] = [:]
        for uti in QuickLookRegistration.types {
            sparseRoles[uti] = ["all": externalID]
            flatEditors[uti] = externalID
        }
        // Keep one UTI with a distinct live third-party viewer to verify it is still preserved!
        let distinctUTI = "net.daringfireball.markdown"
        liveViewer[distinctUTI] = thirdPartyViewer

        let extID = QuickLookRegistration.identifier
        let mockOrderSnapshot = QuickLookRegistration.OrderPreferencesSnapshot(
            displayOrder: .valid([extID]),
            userHasOrdered: .valid(true)
        )
        let mockPluginKitOutput = "+    \(extID)(1.0)\tUUID\t\(appexURL.path)\n"
        let ledgerURL = dir.appendingPathComponent("ledger.json")

        let res = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: flatEditors,
            explicitEditorRoles: sparseRoles,
            captureEditors: { liveAll },
            currentEditorProvider: { liveAll[$0] },
            setEditorProvider: { uti, handler in
                liveAll[uti] = handler
                liveViewer[uti] = handler
                liveEditor[uti] = handler
                return noErr
            },
            orderSnapshotProvider: { mockOrderSnapshot },
            runner: { cmd, args in
                if cmd.hasSuffix("pluginkit"), args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: mockPluginKitOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { uti in
                QuickLookRegistration.EditorRoleHandlers(all: liveAll[uti], viewer: liveViewer[uti], editor: liveEditor[uti])
            },
            setRoleHandlerProvider: { uti, mask, handler in
                if mask == .all {
                    liveAll[uti] = handler
                    liveViewer[uti] = handler
                    liveEditor[uti] = handler
                } else if mask == .viewer {
                    liveViewer[uti] = handler
                } else if mask == .editor {
                    liveEditor[uti] = handler
                }
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(res.succeeded, "F-04 sparse repair errors: \(res.errors)")
        XCTAssertEqual(res.editorVerificationStatus, QuickLookRepairResult.EditorVerificationStatus.preserved)
        XCTAssertEqual(liveAll["public.markdown"], externalID)
        XCTAssertEqual(liveViewer["public.markdown"], externalID, "F-04: Omitted viewer role must fall back to saved `all` when live is self")
        XCTAssertEqual(liveEditor["public.markdown"], externalID, "F-04: Omitted editor role must fall back to saved `all` when live is self")
        XCTAssertEqual(liveViewer[distinctUTI], thirdPartyViewer, "F-04: Distinct live third-party viewer must still be preserved")
        XCTAssertEqual(liveEditor[distinctUTI], externalID)

        // Explicit self choice in viewer MUST still be preserved when explicitly present in snapshot!
        var explicitSelfRoles = sparseRoles
        explicitSelfRoles["public.markdown"] = ["all": externalID, "viewer": selfID]
        liveAll["public.markdown"] = selfID
        liveViewer["public.markdown"] = selfID
        liveEditor["public.markdown"] = selfID
        let resExplicitSelf = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: flatEditors,
            explicitEditorRoles: explicitSelfRoles,
            captureEditors: { liveAll },
            currentEditorProvider: { liveAll[$0] },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { mockOrderSnapshot },
            runner: { cmd, args in
                if cmd.hasSuffix("pluginkit"), args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: mockPluginKitOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { uti in
                QuickLookRegistration.EditorRoleHandlers(all: liveAll[uti], viewer: liveViewer[uti], editor: liveEditor[uti])
            },
            setRoleHandlerProvider: { uti, mask, handler in
                if mask == .all { liveAll[uti] = handler }
                if mask == .viewer { liveViewer[uti] = handler }
                if mask == .editor { liveEditor[uti] = handler }
                return noErr
            },
            ledgerURL: dir.appendingPathComponent("ledger-explicit-self.json")
        )
        XCTAssertTrue(resExplicitSelf.succeeded, "F-04 explicit self errors: \(resExplicitSelf.errors)")
        XCTAssertEqual(liveViewer["public.markdown"], selfID, "F-04: Explicit self viewer choice must be preserved")
        XCTAssertEqual(liveEditor["public.markdown"], externalID, "F-04: Omitted editor role must still restore saved `all`")
    }

    // MARK: - F-05 (P1): Clearing settings history while draft A is archived strips cleared event from open materials ZIP

    @MainActor
    func testF05_ClearSettingsHistoryOnArchivedDraftStripsClearedEventFromOpenMaterialsWindowZIPWhilePreservingManualEdits() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f05-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        ErrorFeedback.liveGeneralDraftSnapshotProvider = { id in
            store.liveMaterialDraft(for: id)
        }

        // Report A: notes + untouched generated diagnostics containing UNIQUE-CLEARED-EVENT + explicit toggle ON.
        store.notes = "Report A notes"
        let idA = store.trackingIncident.id
        _ = store.applyGeneratedDiagnostics("Settings history: UNIQUE-CLEARED-EVENT-F05")
        store.includeDiagnostics = false
        store.includeDiagnostics = true
        XCTAssertTrue(store.explicitDiagnosticsChoice)

        // Open materials window for A.
        let matA = FeedbackMaterialWindow(store.makeMaterialDraft())
        if let w = matA.window { openedWindows.append(w) }
        FeedbackMaterialWindow.registerRetainedForTesting(matA)
        XCTAssertTrue(waitUntil(timeout: 3.0) { matA.hasCompletedInitialSpillProbeForTesting })
        matA.setEditorTextForTesting("# Sample for A\n")

        // Begin clearing history, archive A by switching to B before clear completes, then complete clear.
        let reqID = store.beginClearSettingsHistoryRequest()
        let capturedUserRev = store.userDiagnosticsEditRevision
        store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        store.notes = "Report B notes"
        XCTAssertEqual(store.previousDrafts.first?.id, idA)

        store.applyClearSettingsHistoryResult(
            cleared: true,
            expectingIncidentID: idA,
            requestID: reqID,
            expectingUserDiagnosticsEditRevision: capturedUserRev,
            regenerate: {}
        )

        // Save Reproduction ZIP from A's still-open materials window -> MUST NOT contain UNIQUE-CLEARED-EVENT-F05!
        let zipURL = isolation.rootDirectory.appendingPathComponent("f05-a.zip")
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = { _ in .alertFirstButtonReturn }
        matA.saveZIPDestinationProviderForTesting = { zipURL }
        matA.triggerSaveZIPForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: zipURL.path) })

        let diagBytes = try extractZIPEntryBytes(from: zipURL, entry: "diagnostics.txt")
        XCTAssertNil(validateCleanUTF8DiagnosticsBytes(diagBytes, forbidding: "UNIQUE-CLEARED-EVENT-F05"),
                     "F-05/R43 F-27: Cleared settings history must NOT be packaged into ZIP and diagnostics.txt must decode as valid UTF-8")
        // R43 F-27 controls: invalid-UTF-8 prefix before leaked marker MUST fail, while clean UTF-8 passes!
        var poisonedBytes = Data([0xFF])
        poisonedBytes.append(Data("UNIQUE-CLEARED-EVENT-F05".utf8))
        XCTAssertNotNil(validateCleanUTF8DiagnosticsBytes(poisonedBytes, forbidding: "UNIQUE-CLEARED-EVENT-F05"),
                        "R43 F-27: Invalid UTF-8 prefix before leaked marker must be caught")
        XCTAssertNotNil(validateCleanUTF8DiagnosticsBytes(Data([0xFF, 0xFE]), forbidding: "UNIQUE-CLEARED-EVENT-F05"),
                        "R43 F-27: Invalid UTF-8 diagnostics bytes must be rejected")
        XCTAssertNil(validateCleanUTF8DiagnosticsBytes(Data("Clean settings report\n".utf8), forbidding: "UNIQUE-CLEARED-EVENT-F05"))

        // Contrast: manually edited diagnostics in an archived draft MUST survive Clear Settings History!
        let storeM = GeneralFeedbackDraftStore.shared
        storeM.reset()
        storeM.notes = "Manual edit report"
        let idM = storeM.trackingIncident.id
        storeM.diagnostics = "User manually kept this note: KEEP-MANUAL-F05"
        let matM = FeedbackMaterialWindow(storeM.makeMaterialDraft())
        if let w = matM.window { openedWindows.append(w) }
        FeedbackMaterialWindow.registerRetainedForTesting(matM)
        XCTAssertTrue(waitUntil(timeout: 3.0) { matM.hasCompletedInitialSpillProbeForTesting })
        matM.setEditorTextForTesting("# Sample M\n")

        let reqM = storeM.beginClearSettingsHistoryRequest()
        let userRevM = storeM.userDiagnosticsEditRevision
        storeM.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        storeM.applyClearSettingsHistoryResult(
            cleared: true,
            expectingIncidentID: idM,
            requestID: reqM,
            expectingUserDiagnosticsEditRevision: userRevM,
            regenerate: {}
        )
        let zipM = isolation.rootDirectory.appendingPathComponent("f05-m.zip")
        matM.saveZIPDestinationProviderForTesting = { zipM }
        matM.triggerSaveZIPForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: zipM.path) })
        let diagBytesM = try extractZIPEntryBytes(from: zipM, entry: "diagnostics.txt")
        let diagTextM = try XCTUnwrap(String(data: diagBytesM, encoding: .utf8),
                                      "F-05/R43 F-27: Manual diagnostics.txt must decode as valid UTF-8")
        XCTAssertTrue(diagTextM.contains("KEEP-MANUAL-F05"),
                      "F-05: Manually edited diagnostics must survive Clear Settings History")
    }

    // MARK: - F-06 (P1): Discarding report B never strands archived report A in loading state

    @MainActor
    func testF06_DiscardingReportBDoesNotStrandCompletedRecoveryOfArchivedReportAInLoadingState() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f06-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let idA = UUID()
        let spillA = spillDir.appendingPathComponent("\(idA.uuidString).json")
        try JSONEncoder().encode(makePreservedState(sample: "# Sample A", notes: "Saved A notes", textRev: 10)).write(to: spillA)

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        let scanDone = expectation(description: "f06 scan")
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone.fulfill() }
        wait(for: [scanDone], timeout: 3.0)

        // Fail initial load of A so we can start a controlled retry on A.
        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        var mode = 0 // 0 = fail, 1 = block then succeed
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if mode == 0 {
                throw CocoaError(.fileReadNoPermission)
            }
            if url.lastPathComponent.hasPrefix(idA.uuidString) {
                readEntered.signal()
                _ = readRelease.wait(timeout: .now() + 3.0)
            }
            return try Data(contentsOf: url)
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(idA, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 3.0) { store.activeRecoveredDraftLoadFailure != nil })

        // Type note so A will be archived, then start Try Again (held at readRelease).
        store.notes = "Draft A local note"
        mode = 1
        let retryDone = expectation(description: "f06 retry A")
        var retryResult = false
        store.retryLoadingRecoveredDraft { ok in
            retryResult = ok
            retryDone.fulfill()
        }
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)

        // Switch to new report B (archiving A while A's read is in flight) and start discarding B.
        store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        store.notes = "Report B notes"
        let idB = store.trackingIncident.id
        let spillB = spillDir.appendingPathComponent("\(idB.uuidString).json")
        try JSONEncoder().encode(makePreservedState(notes: "Report B notes")).write(to: spillB)
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(idB)

        let discardEntered = DispatchSemaphore(value: 0)
        let discardRelease = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = { id in
            guard id == idB else { return }
            discardEntered.signal()
            _ = discardRelease.wait(timeout: .now() + 3.0)
        }

        let discardDone = expectation(description: "f06 discard B")
        store.discardCurrentDraft { _ in discardDone.fulfill() }
        XCTAssertEqual(discardEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(store.isDiscardingDraft)

        // Release A's read WHILE B's discard is still running!
        readRelease.signal()
        wait(for: [retryDone], timeout: 3.0)
        XCTAssertTrue(retryResult, "F-06: Archived A's recovery must settle cleanly while B is discarding")
        XCTAssertFalse(store.loadingRecoveredDraftIDs.contains(idA),
                       "F-06: A must not remain stuck in loadingRecoveredDraftIDs")

        // Finish B's discard, then restore A from previous drafts -> A must be immediately usable!
        discardRelease.signal()
        wait(for: [discardDone], timeout: 3.0)
        XCTAssertTrue(store.restorePreviousDraft(idA))
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft, "F-06: Restored A must NOT show endless loading")
        XCTAssertFalse(store.isActiveReportIncompleteFromRecovery)
    }

    // MARK: - F-07 (P1): Missing recovery spill produces missing-draft failure instead of blank "Previous draft restored."

    @MainActor
    func testF07_MissingRecoverySpillShowsMissingDraftFailurePreservingEditsWhileFreshDraftOpensCleanly() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f07-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let idA = UUID()
        let spillA = spillDir.appendingPathComponent("\(idA.uuidString).json")
        try JSONEncoder().encode(makePreservedState(sample: "# Gone soon", notes: "Saved notes")).write(to: spillA)

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        let scanDone = expectation(description: "f07 scan")
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone.fulfill() }
        wait(for: [scanDone], timeout: 3.0)
        XCTAssertTrue(store.recoveredUnsentDrafts.contains(where: { $0.incidentID == idA }))

        // Externally remove the spill file AFTER listing (e.g. discarded in another instance).
        try FileManager.default.removeItem(at: spillA)

        // Path 1: Parent restore of listed draft -> MUST report missing draft, NEVER "Previous draft restored."
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(idA, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !store.isLoadingActiveRecoveredDraft })
        let failure1 = try XCTUnwrap(store.activeRecoveredDraftLoadFailure, "F-07: Missing file must surface missing-draft failure")
        XCTAssertTrue(failure1.isMissingDraft)
        XCTAssertNotEqual(store.statusKey, "Previous draft restored.")

        // Type local edits, then retry with file still absent -> local edits MUST survive and still be missing-draft!
        store.notes = "User typed new notes after missing file"
        let retryDone = expectation(description: "f07 retry")
        var retryOK = true
        store.retryLoadingRecoveredDraft { ok in
            retryOK = ok
            retryDone.fulfill()
        }
        wait(for: [retryDone], timeout: 3.0)
        XCTAssertFalse(retryOK)
        XCTAssertEqual(store.notes, "User typed new notes after missing file")
        XCTAssertTrue(store.activeRecoveredDraftLoadFailure?.isMissingDraft == true)
        XCTAssertNotEqual(store.statusKey, "Previous draft restored.")

        // Path 2: Fresh (non-persisted) draft opening materials window with empty spill directory -> NO missing-draft error!
        store.reset()
        let freshMat = FeedbackMaterialWindow(store.makeMaterialDraft())
        if let w = freshMat.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil(timeout: 3.0) { freshMat.hasCompletedInitialSpillProbeForTesting })
        XCTAssertNil(store.activeRecoveredDraftLoadFailure, "F-07: Fresh non-persisted draft must not report missing-draft failure")
    }

    // MARK: - F-08 (P1): Parent Try Again has its own watchdog timeout and fences late stalled reads

    @MainActor
    func testF08_RetryLoadingRecoveredDraftTimesOutCleanlyAndIgnoresLateStalledCompletion() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f08-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let idA = UUID()
        let spillA = spillDir.appendingPathComponent("\(idA.uuidString).json")
        try JSONEncoder().encode(makePreservedState(sample: "# Stalled", notes: "Recovered notes A", textRev: 12)).write(to: spillA)

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        let scanDone = expectation(description: "f08 scan")
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone.fulfill() }
        wait(for: [scanDone], timeout: 3.0)

        GeneralFeedbackDraftStore.recoveredDraftReadTimeoutForTesting = 0.08
        let stallEntered = DispatchSemaphore(value: 0)
        let stallRelease = DispatchSemaphore(value: 0)
        var shouldStall = true
        var readAttempts = 0
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            readAttempts += 1
            if shouldStall {
                stallEntered.signal()
                _ = stallRelease.wait(timeout: .now() + 3.0)
                // Return stale content after timeout so we can assert it is fenced out!
                return try JSONEncoder().encode(self.makePreservedState(notes: "LATE STALE READ", textRev: 999))
            }
            return try Data(contentsOf: url)
        }

        XCTAssertTrue(store.restoreRecoveredUnsentDraft(idA, openMaterialsWindow: false))
        XCTAssertEqual(stallEntered.wait(timeout: .now() + 2.0), .success)
        // Watchdog must expire quickly and return to recoverable failure state!
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            !store.isLoadingActiveRecoveredDraft && store.activeRecoveredDraftLoadFailure != nil
        }, "F-08: Stalled initial parent read must time out to a recoverable failure")

        // Now test explicit Try Again timing out and fencing late completion against a healthy 2nd retry!
        let retry1Done = expectation(description: "f08 retry1 timeout")
        var retry1OK = true
        store.retryLoadingRecoveredDraft { ok in
            retry1OK = ok
            retry1Done.fulfill()
        }
        wait(for: [retry1Done], timeout: 2.0)
        XCTAssertFalse(retry1OK)
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft)
        XCTAssertNotNil(store.activeRecoveredDraftLoadFailure)

        // Start a healthy retry while the earlier stalled workers are still blocked, then release them!
        shouldStall = false
        let retry2Done = expectation(description: "f08 retry2 success")
        var retry2OK = false
        store.retryLoadingRecoveredDraft { ok in
            retry2OK = ok
            retry2Done.fulfill()
        }
        wait(for: [retry2Done], timeout: 2.0)
        XCTAssertTrue(retry2OK)
        XCTAssertEqual(store.notes, "Recovered notes A")

        // Release both earlier stalled workers -> late completions MUST be ignored!
        stallRelease.signal()
        stallRelease.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(store.notes, "Recovered notes A", "F-08: Late stalled read must never overwrite subsequent retry result")
    }

    // MARK: - F-09 (P1): Cached preference view getters perform zero synchronous disk I/O under stalled storage

    @MainActor
    func testF09_CachedPreferenceViewGettersNeverBlockMainThreadOnStalledPreferenceFile() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        store.set("de", forKey: "uiLanguage")
        store.set("left", forKey: "contentsSide")
        store.set(19.0, forKey: "baseFontSize")
        store.set(15.0, forKey: "finderPaneFontSize")
        store.set("github", forKey: "codeHighlightTheme")
        store.set(false, forKey: "enableMermaid")
        store.set(true, forKey: "showLineNumbers")
        store.set("markdown", forKey: "defaultCopyFormat")
        _ = store.synchronize()

        let suite = "com.xykong.Markdown.test.r42.f09.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)

        let gate = DispatchSemaphore(value: 0)
        var mainDiskReads = 0
        store.diskDataReaderForTesting = { _ in
            if Thread.isMainThread { mainDiskReads += 1 }
            _ = gate.wait(timeout: .now() + 2.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        defer { gate.signal() }

        let t0 = Date()
        XCTAssertEqual(pref.cachedUILanguage, "de")
        XCTAssertEqual(pref.cachedContentsSide, .left)
        XCTAssertEqual(pref.cachedBaseFontSize, 19.0)
        XCTAssertEqual(pref.cachedFinderPaneFontSize, 15.0)
        XCTAssertEqual(pref.cachedCodeHighlightTheme, "github")
        XCTAssertFalse(pref.cachedEnableMermaid)
        XCTAssertTrue(pref.cachedShowLineNumbers)
        XCTAssertEqual(pref.cachedDefaultCopyFormat, .markdown)
        _ = pref.cachedDiagnosticSettings
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.2, "F-09: Cached view getters must complete immediately without disk wait")
        XCTAssertEqual(mainDiskReads, 0, "F-09: Cached view getters must perform zero synchronous disk reads on main")

        // Verify updating preferences asynchronously still reflects immediately in cached getters.
        pref.uiLanguage = "fr"
        pref.baseFontSize = 20.0
        pref.contentsSide = .right
        XCTAssertEqual(pref.cachedUILanguage, "fr")
        XCTAssertEqual(pref.cachedBaseFontSize, 20.0)
        XCTAssertEqual(pref.cachedContentsSide, .right)
    }

    // MARK: - F-10 (P1): Error capture, UpdateRecoveryPanel, and FollowUp failures never block on stalled preference store

    @MainActor
    func testF10_QuitUpdateRelaunchAndFollowUpErrorCapturesUseCachedPreferencesUnderStalledStore() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f10-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        store.set("es", forKey: "uiLanguage")
        _ = store.synchronize()

        let suite = "com.xykong.Markdown.test.r42.f10.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)

        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { pref }
        defer { ErrorFeedback.preferenceProvider = prevProvider }

        let gate = DispatchSemaphore(value: 0)
        var mainDiskReads = 0
        store.diskDataReaderForTesting = { _ in
            if Thread.isMainThread { mainDiskReads += 1 }
            _ = gate.wait(timeout: .now() + 2.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        defer { gate.signal() }

        let t0 = Date()
        // 1) UpdateErrorUserDriver + UpdateRecoveryPanel
        var presentedPanel: UpdateRecoveryPanel?
        let driver = UpdateErrorUserDriver(
            hostBundle: Bundle(for: FeedbackMaterialWindow.self),
            presentRecovery: { panel in
                presentedPanel = panel
                return .alertThirdButtonReturn
            }
        )
        let ack = expectation(description: "updater ack")
        driver.showUpdaterError(NSError(domain: "SparkleTest", code: 7)) {
            ack.fulfill()
        }
        wait(for: [ack], timeout: 1.0)
        XCTAssertNotNil(presentedPanel)
        XCTAssertEqual(presentedPanel?.draftForTesting.incident.kind, .update)

        // 2) Direct UpdateRecoveryPanel default init
        let panelDirect = UpdateRecoveryPanel(draft: IncidentDraft(ErrorFeedback.capture(.update, useCachedPreferences: true)))
        XCTAssertEqual(panelDirect.draftForTesting.incident.kind, .update)

        // 3) AppRelaunchCoordinator failed preference flush capture
        var relaunchIncident: ErrorIncident?
        let coord = AppRelaunchCoordinator(
            flushPreferences: { cb in cb(false) },
            launchReplacement: { _, cb in cb(true, nil) },
            terminateApp: {},
            presentFailure: { inc, _, _ in relaunchIncident = inc },
            presentHistoryWarning: { _, _, _ in },
            deferLaunchUntilTerminationConfirmed: false,
            synchronizeStandardDefaults: { true }
        )
        coord.requestRelaunch()
        XCTAssertTrue(waitUntil(timeout: 1.0) { relaunchIncident != nil })
        XCTAssertEqual(relaunchIncident?.stage, "preference-save")

        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5, "F-10: Recovery captures and panel creation must not block on stalled store")
        XCTAssertEqual(mainDiskReads, 0, "F-10: Must perform zero synchronous preference disk reads on main")
    }

    // MARK: - F-11 (P1): Restart Now runs UserDefaults.standard.synchronize() off-main with bounded timeout at both checkpoints

    @MainActor
    func testF11_RestartNowBoundsStandardDefaultsSyncOffMainAtBothCheckpointsWithoutLateLaunch() {
        // Checkpoint 1: continueRelaunchAfterPreferencesSaved
        let stateLock = NSLock()
        let gate1 = DispatchSemaphore(value: 0)
        var entered1 = false
        var syncOnMain1 = true
        var presented1: ErrorIncident?
        var terminated1 = false
        var launched1 = false

        let coord1 = AppRelaunchCoordinator(
            flushPreferences: { cb in cb(true) },
            launchReplacement: { _, cb in launched1 = true; cb(true, nil) },
            terminateApp: { terminated1 = true },
            presentFailure: { inc, _, _ in presented1 = inc },
            presentHistoryWarning: { _, _, _ in },
            deferLaunchUntilTerminationConfirmed: true,
            synchronizeStandardDefaults: {
                stateLock.lock()
                syncOnMain1 = Thread.isMainThread
                entered1 = true
                stateLock.unlock()
                _ = gate1.wait(timeout: .now() + 2.0)
                return true
            },
            standardDefaultsSyncTimeout: 0.08
        )
        coord1.requestRelaunch()
        XCTAssertTrue(waitUntil(timeout: 1.5) {
            stateLock.lock(); defer { stateLock.unlock() }
            return entered1
        })
        XCTAssertFalse(syncOnMain1, "F-11: Checkpoint 1 standard defaults sync must run off main")
        // Verify main RunLoop stays responsive while sync is blocked and times out cleanly!
        XCTAssertTrue(waitUntil(timeout: 1.5) { presented1 != nil && !coord1.isRelaunching })
        XCTAssertEqual(presented1?.stage, "preference-save")
        XCTAssertFalse(terminated1)
        XCTAssertFalse(launched1)
        // Releasing late sync must NEVER trigger late terminate or replacement launch!
        gate1.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(terminated1)
        XCTAssertFalse(launched1)

        // Checkpoint 2: launchPendingReplacementAfterConfirmedTermination
        let gate2 = DispatchSemaphore(value: 0)
        var entered2 = false
        var syncOnMain2 = true
        var presented2: ErrorIncident?
        var launched2 = false

        let coord2 = AppRelaunchCoordinator(
            flushPreferences: { cb in cb(true) },
            launchReplacement: { _, cb in launched2 = true; cb(true, nil) },
            terminateApp: {},
            presentFailure: { inc, _, _ in presented2 = inc },
            presentHistoryWarning: { _, _, _ in },
            deferLaunchUntilTerminationConfirmed: true,
            synchronizeStandardDefaults: {
                stateLock.lock()
                syncOnMain2 = Thread.isMainThread
                entered2 = true
                stateLock.unlock()
                _ = gate2.wait(timeout: .now() + 2.0)
                return true
            },
            standardDefaultsSyncTimeout: 0.08
        )
        coord2.setPendingConfirmedBundleURLForTesting(Bundle.main.bundleURL)
        let done2 = expectation(description: "checkpoint 2 timeout")
        var completionResult2: Bool?
        coord2.launchPendingReplacementAfterConfirmedTermination { ok in
            completionResult2 = ok
            done2.fulfill()
        }
        XCTAssertTrue(waitUntil(timeout: 1.5) {
            stateLock.lock(); defer { stateLock.unlock() }
            return entered2
        })
        XCTAssertFalse(syncOnMain2, "F-11: Checkpoint 2 standard defaults sync must run off main")
        wait(for: [done2], timeout: 1.5)
        XCTAssertEqual(completionResult2, false)
        XCTAssertNotNil(presented2)
        XCTAssertFalse(launched2)
        // Releasing late sync must NEVER trigger a late replacement launch!
        gate2.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(launched2, "F-11: Late standard defaults sync must never spawn a late replacement")
    }

    // MARK: - F-12 (P1): QuickLookSelfTest runs fixture setup & cleanup off-main with bounded timeout and single callback

    @MainActor
    func testF12_QuickLookSelfTestRunsSetupAndCleanupOffMainWithBoundedTimeoutsAndSingleCallback() {
        // Case 1: Slow createDirectory runs off-main and times out cleanly -> single .setupFailed callback
        let lock = NSLock()
        let tester1 = QuickLookSelfTest()
        tester1.setupTimeoutForTesting = 0.08
        var createEntered = false
        let createRelease = DispatchSemaphore(value: 0)
        var createOnMain = true
        tester1.createDirectoryForTesting = { _ in
            lock.lock()
            createOnMain = Thread.isMainThread
            createEntered = true
            lock.unlock()
            _ = createRelease.wait(timeout: .now() + 2.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        var outcomes1: [QuickLookSelfTest.Outcome] = []
        tester1.startWithOutcome { outcome in
            outcomes1.append(outcome)
        }
        XCTAssertTrue(waitUntil(timeout: 1.5) { lock.lock(); defer { lock.unlock() }; return createEntered })
        XCTAssertFalse(createOnMain, "F-12: Fixture directory creation must run off main")
        XCTAssertTrue(waitUntil(timeout: 1.5) { !outcomes1.isEmpty && !tester1.isRunning })
        createRelease.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(outcomes1, [.setupFailed], "F-12: Setup timeout must deliver exactly one .setupFailed callback")

        // Case 2: Slow writeFixture can be cancelled via user close -> single .cancelled callback
        let tester2 = QuickLookSelfTest()
        tester2.setupTimeoutForTesting = 2.0
        var writeEntered = false
        let writeRelease = DispatchSemaphore(value: 0)
        var writeOnMain = true
        tester2.createDirectoryForTesting = { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        tester2.writeFixtureForTesting = { _, _ in
            lock.lock()
            writeOnMain = Thread.isMainThread
            writeEntered = true
            lock.unlock()
            _ = writeRelease.wait(timeout: .now() + 2.0)
        }
        var outcomes2: [QuickLookSelfTest.Outcome] = []
        tester2.startWithOutcome { outcome in
            outcomes2.append(outcome)
        }
        XCTAssertTrue(waitUntil(timeout: 1.5) { lock.lock(); defer { lock.unlock() }; return writeEntered })
        XCTAssertFalse(writeOnMain, "F-12: Fixture write must run off main")
        tester2.simulateUserWindowCloseForTesting()
        XCTAssertTrue(waitUntil(timeout: 1.5) { !outcomes2.isEmpty && !tester2.isRunning })
        writeRelease.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(outcomes2, [.cancelled], "F-12: Cancel during setup must deliver exactly one .cancelled callback")

        // Case 3: Slow removeDirectory on finish runs off-main under cleanupTimeout -> single .passed callback
        let tester3 = QuickLookSelfTest()
        tester3.cleanupTimeoutForTesting = 0.08
        var removeEntered = false
        let removeRelease = DispatchSemaphore(value: 0)
        var removeOnMain = true
        tester3.defaultsStoreForTesting = isolation.defaults
        tester3.pollRunnerForTesting = { _, _, _, done in done(true) }
        tester3.removeDirectoryForTesting = { url in
            lock.lock()
            removeOnMain = Thread.isMainThread
            removeEntered = true
            lock.unlock()
            _ = removeRelease.wait(timeout: .now() + 2.0)
            try? FileManager.default.removeItem(at: url)
        }
        var outcomes3: [QuickLookSelfTest.Outcome] = []
        tester3.startWithOutcome { outcome in
            outcomes3.append(outcome)
        }
        XCTAssertTrue(waitUntil(timeout: 2.5) { lock.lock(); defer { lock.unlock() }; return removeEntered })
        XCTAssertFalse(removeOnMain, "F-12: Fixture cleanup must run off main")
        XCTAssertTrue(waitUntil(timeout: 1.5) { !outcomes3.isEmpty && !tester3.isRunning })
        removeRelease.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(outcomes3, [.passed], "F-12: Slow cleanup must deliver exactly one .passed callback within cleanup timeout")
    }

    // MARK: - F-13 (P2): Retrying a recovery failure preserves per-incident diagnostics opt-out

    @MainActor
    func testF13_RetryRecoveredDraftFailurePreservesDiagnosticsOptOutPerIncident() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f13-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let idA = UUID()
        let idB = UUID()
        try JSONEncoder().encode(makePreservedState(notes: "A")).write(to: spillDir.appendingPathComponent("\(idA.uuidString).json"))
        try JSONEncoder().encode(makePreservedState(notes: "B")).write(to: spillDir.appendingPathComponent("\(idB.uuidString).json"))

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        let scanDone = expectation(description: "f13 scan")
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone.fulfill() }
        wait(for: [scanDone], timeout: 3.0)

        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in
            throw CocoaError(.fileReadNoPermission)
        }

        XCTAssertTrue(store.restoreRecoveredUnsentDraft(idA, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 3.0) { store.activeRecoveredDraftLoadFailure != nil })
        XCTAssertEqual(store.activeRecoveredDraftLoadFailure?.includeDiagnostics, true)

        // Opt out of diagnostics on A's failure banner.
        store.setRecoveredDraftLoadFailureIncludeDiagnostics(false)
        XCTAssertEqual(store.activeRecoveredDraftLoadFailure?.includeDiagnostics, false)
        XCTAssertEqual(store.activeRecoveredDraftLoadFailure?.failureDraft.includeDiagnostics, false)

        // Retry A while file is STILL unreadable -> opt-out MUST survive!
        let retryDone = expectation(description: "f13 retry A")
        store.retryLoadingRecoveredDraft { _ in retryDone.fulfill() }
        wait(for: [retryDone], timeout: 3.0)
        XCTAssertEqual(store.activeRecoveredDraftLoadFailure?.includeDiagnostics, false,
                       "F-13: Diagnostics opt-out must persist across retry failures")
        XCTAssertEqual(store.activeRecoveredDraftLoadFailure?.failureDraft.includeDiagnostics, false,
                       "F-13: failureDraft must reflect preserved opt-out for Review Feedback and direct reporting")

        // Separate draft B retains its own default (true).
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(idB, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 3.0) { store.activeRecoveredDraftLoadFailure?.incidentID == idB })
        XCTAssertEqual(store.activeRecoveredDraftLoadFailure?.includeDiagnostics, true,
                       "F-13: Separate draft B must retain its own default true")
    }

    // MARK: - F-14 (P2): saveReportAsyncDetailed refuses partial silent backup while saved draft is still loading

    @MainActor
    func testF14_SaveReportRefusesPartialSilentSaveWhileRecoveredDraftIsLoading() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f14-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let idA = UUID()
        try JSONEncoder().encode(makePreservedState(notes: "Original older notes")).write(
            to: spillDir.appendingPathComponent("\(idA.uuidString).json")
        )

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        let scanDone = expectation(description: "f14 scan")
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone.fulfill() }
        wait(for: [scanDone], timeout: 3.0)

        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            readEntered.signal()
            _ = readRelease.wait(timeout: .now() + 3.0)
            return try Data(contentsOf: url)
        }
        defer { readRelease.signal() }

        XCTAssertTrue(store.restoreRecoveredUnsentDraft(idA, openMaterialsWindow: false))
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(store.isLoadingActiveRecoveredDraft)

        store.notes = "Partial text typed while still loading"
        let dest = isolation.rootDirectory.appendingPathComponent("f14-partial.md")
        var writerCalled = false
        let saveDone = expectation(description: "f14 save refused")
        var savedOK = true
        var unchangedOK = true
        store.saveReportAsyncDetailed(
            to: dest,
            writer: { text, url in
                writerCalled = true
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
        ) { saved, unchanged in
            savedOK = saved
            unchangedOK = unchanged
            saveDone.fulfill()
        }
        wait(for: [saveDone], timeout: 2.0)

        XCTAssertFalse(savedOK, "F-14: Must not report ordinary successful save while loading")
        XCTAssertFalse(unchangedOK)
        XCTAssertFalse(writerCalled, "F-14: Must not write a partial backup silently while recovered draft is loading")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertEqual(store.trackingIncident.id, idA, "F-14: Active loading draft must remain preserved")
    }

    // MARK: - F-15 (P2): Changing Default Copy Format skips redundant full Source render for Markdown and TSV

    @MainActor
    func testF15_DefaultCopyFormatChangeSkipsFullSourceRenderForMarkdownAndTSVWhileThemeChangeStillRenders() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f15-source", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("doc.md")
        let tsvURL = dir.appendingPathComponent("table.tsv")
        let mdText = "# Hello Source\nLine two\n"
        let tsvText = "a\tb\n1\t2\n"
        try mdText.write(to: mdURL, atomically: true, encoding: .utf8)
        try tsvText.write(to: tsvURL, atomically: true, encoding: .utf8)

        for (fileURL, text, label) in [(mdURL, mdText, "Markdown"), (tsvURL, tsvText, "TSV")] {
            let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
            coord.bindForTesting(webView: webView, fileURL: fileURL, rendererReady: true)
            var renderScripts: [String] = []
            coord.renderJavaScriptEvaluatorForTesting = { script, done in
                renderScripts.append(script)
                done(.success(["status": "completed"]))
            }
            // Initial Source render + commit.
            coord.render(
                webView: webView,
                content: text,
                fileURL: fileURL,
                viewMode: .source,
                appearanceMode: .light,
                baseFontSize: 16,
                enableMermaid: false,
                enableKatex: false,
                enableEmoji: false,
                enableTypst: false,
                codeHighlightTheme: "github",
                collapseBlockquotesByDefault: false,
                showLineNumbers: true,
                showCopyButtons: true
            )
            XCTAssertTrue(waitUntil(timeout: 2.0) { renderScripts.count == 1 && coord.committedDOMGenerationForTesting != nil }, "\(label): initial Source render")
            let scopeBefore = coord.currentScopeForTesting

            // Simulate Settings changing ONLY Default Copy Format (independent setter runs before render()).
            coord.render(
                webView: webView,
                content: text,
                fileURL: fileURL,
                viewMode: .source,
                appearanceMode: .light,
                baseFontSize: 16,
                enableMermaid: false,
                enableKatex: false,
                enableEmoji: false,
                enableTypst: false,
                codeHighlightTheme: "github",
                collapseBlockquotesByDefault: false,
                showLineNumbers: true,
                showCopyButtons: true
            )
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(renderScripts.count, 1, "F-15 (\(label)): Healthy committed Source view must NOT re-invoke renderSource when only independent setter changed")
            XCTAssertEqual(coord.currentScopeForTesting, scopeBefore, "F-15 (\(label)): Export generation / scope must remain stable")

            // Actual Source presentation change (line numbers toggled) MUST still trigger a full Source render!
            coord.render(
                webView: webView,
                content: text,
                fileURL: fileURL,
                viewMode: .source,
                appearanceMode: .light,
                baseFontSize: 16,
                enableMermaid: false,
                enableKatex: false,
                enableEmoji: false,
                enableTypst: false,
                codeHighlightTheme: "github",
                collapseBlockquotesByDefault: false,
                showLineNumbers: false,
                showCopyButtons: true
            )
            XCTAssertTrue(waitUntil(timeout: 2.0) { renderScripts.count == 2 }, "F-15 (\(label)): Source presentation change must still re-render Source")
        }
    }

    // MARK: - F-16 (P2): Switching Preview <-> Source on same file still reports failed external editor launch

    @MainActor
    func testF16_ViewSwitchOnSameFilePreservesFailedExternalEditorNoticeWhileDocumentSwitchSuppressesIt() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f16-ext-editor", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("docA.md")
        let docB = dir.appendingPathComponent("docB.md")
        try "# Doc A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: docB, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Doc A\n", fileURL: docA, appearanceMode: .light, resolvedTheme: "light")

        // Hold external editor completion while switching Preview -> Source on the SAME document A.
        var pendingCompletion1: ((Int32, Error?) -> Void)?
        coord.externalEditorRunnerForTesting = { _, cb in
            pendingCompletion1 = cb
            return nil
        }
        coord.performOpenInExternalEditor()
        XCTAssertNotNil(pendingCompletion1)

        // Simulate same-file Preview -> Source render rotating errorRegistry.scope!
        let newGen = coord.stageDocumentScopeForTesting()
        coord.handleDOMCommittedForTesting(generation: newGen)

        // Now complete with nonzero exit -> MUST still present external-editor failure notice!
        pendingCompletion1?(17, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.draftForTesting.incident.stage == "external-editor" })
        }, "F-16: Same-file view switch must NOT hide failed external editor launch")

        // Clear notices and repeat across a REAL document switch (docA -> docB) -> MUST suppress!
        for notice in webView.subviews.compactMap({ $0 as? IncidentNotice }) {
            notice.removeFromSuperview()
        }
        var pendingCompletion2: ((Int32, Error?) -> Void)?
        coord.externalEditorRunnerForTesting = { _, cb in
            pendingCompletion2 = cb
            return nil
        }
        coord.performOpenInExternalEditor()
        XCTAssertNotNil(pendingCompletion2)

        // Switch to a different document B!
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Doc B\n", fileURL: docB, appearanceMode: .light, resolvedTheme: "light")
        pendingCompletion2?(17, nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.draftForTesting.incident.stage == "external-editor" }),
            "F-16: Real document switch must suppress stale external editor failure from previous document"
        )
    }

    // MARK: - F-17 (P3): --reconcile-editor-state unexpected option error is localized in all 6 locales & accepts -- escape

    func testF17_ReconcileEditorStateUnexpectedOptionLocalizedInAllSixLocalesAndAcceptsEscapedFilename() {
        let parsedBad = CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "--bad"])
        guard case .invalid(let msg, let mode) = parsedBad else {
            XCTFail("F-17: Expected invalid invocation for unescaped --bad, got \(parsedBad)")
            return
        }
        XCTAssertEqual(mode, "--reconcile-editor-state")

        let enFormatted = CLIErrorGuidance.localizeInvalidInvocationMessage(msg, languagePreference: "en")
        XCTAssertTrue(enFormatted.contains("`--`"))
        XCTAssertTrue(enFormatted.contains("`./--name`"))

        for locale in ["zh-Hans", "de", "es", "fr", "ar"] {
            let localized = CLIErrorGuidance.localizeInvalidInvocationMessage(msg, languagePreference: locale)
            XCTAssertNotEqual(localized, enFormatted, "F-17: Locale \(locale) must translate the message instead of falling back to English")
            XCTAssertTrue(localized.contains("`--`"), "F-17: Locale \(locale) must preserve `--` example")
            XCTAssertTrue(localized.contains("`./--name`"), "F-17: Locale \(locale) must preserve `./--name` example")
            XCTAssertFalse(localized.contains("Unexpected option after"), "F-17: Locale \(locale) must not leave English cause text untranslated")
        }

        // Verify `--reconcile-editor-state -- --bad` IS accepted as a filename!
        let parsedEscaped = CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "--", "--bad"])
        XCTAssertEqual(parsedEscaped, .reconcileEditorState(baselinePath: "--bad"),
                       "F-17: `--reconcile-editor-state -- --bad` must accept `--bad` as a filename")
    }
}
