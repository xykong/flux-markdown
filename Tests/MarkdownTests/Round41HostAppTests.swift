import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R41HostGitHubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func setHandler(_ handler: ((URLRequest) -> (Int, [String: String], Data))?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> (Int, [String: String], Data))? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let (code, headers, data) = handler?(request) ?? (404, [:], Data())
        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: code,
            httpVersion: nil,
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 41 Wave R41-3 (Host App & CLI: F-01..F-18 + verified inherited lock handoff).
final class Round41HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r41-host")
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
        R41HostGitHubURLProtocol.setHandler(nil)
        MainActor.assumeIsolated {
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
            FeedbackMaterialWindow.spillFileWriterForTesting = nil
            FeedbackMaterialWindow.spillFileRemoverForTesting = nil
            FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = nil
            FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
            FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
            FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
            FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
            FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
            FeedbackMaterialWindow.productionDiscardRenameForTesting = nil
            FeedbackMaterialWindow.productionDiscardUnlinkForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = nil
            GeneralFeedbackDraftStore.shared.reset()
        }
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.inheritedGlobalLockFDForTesting = nil
        ReadingJourneyStore.onSynchronousPathResolveForTesting = nil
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
        sample: String = "",
        document: FeedbackMaterialWindow.MaterialSlot? = nil,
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
            documentSlot: document,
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

    // MARK: - F-01 (P0): Post-timeout small edit cached on close is still persisted to fresh protected file on Quit

    @MainActor
    func testF01_SmallEditAfterInitialProbeTimeoutSurvivesCloseAndQuitWhilePreservingOlderFile() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08

        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed, scope: UUID())
        let olderFile = spillDir.appendingPathComponent("\(incident.id.uuidString).json")
        let olderState = makePreservedState(sample: "# Older surviving spill", notes: "older")
        let olderBytes = try JSONEncoder().encode(olderState)
        try olderBytes.write(to: olderFile)

        let probeEntered = DispatchSemaphore(value: 0)
        let probeRelease = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            probeEntered.signal()
            _ = probeRelease.wait(timeout: .now() + 2.0)
            return []
        }

        let matWindow = FeedbackMaterialWindow(IncidentDraft(incident))
        if let w = matWindow.window { openedWindows.append(w) }
        FeedbackMaterialWindow.registerRetainedForTesting(matWindow)
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 2.0) { matWindow.hasCompletedInitialSpillProbeForTesting })

        // Storage recovers after initial probe timeout.
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        probeRelease.signal()

        // User types a small sample after timeout, closes the window (cached in RAM), then quits.
        matWindow.setEditorTextForTesting("# Fresh small sample after timeout")
        if let w = matWindow.window {
            XCTAssertTrue(matWindow.windowShouldClose(w))
            w.close()
        }
        FeedbackMaterialWindow.clearRetainedForTesting(incidentID: incident.id)

        let batchID = FeedbackMaterialWindow.persistClosedPreservedMaterialsOnTermination()
        XCTAssertNotNil(batchID, "F-01: Quit must persist closed RAM edit even though initial timeout marked incidentsWithSpillFiles")
        let flushDone = expectation(description: "quit spill flush")
        var flushOK = false
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 3.0) { ok in
            flushOK = ok
            flushDone.fulfill()
        }
        wait(for: [flushDone], timeout: 4.0)
        XCTAssertTrue(flushOK)

        // Older file MUST survive untouched AND fresh edit MUST exist in a separate file on disk!
        XCTAssertEqual(try Data(contentsOf: olderFile), olderBytes)
        let spillFiles = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" }
        XCTAssertGreaterThanOrEqual(spillFiles.count, 2, "F-01: Must preserve older file AND write new edit to fresh destination")
        let decodedSamples = spillFiles.compactMap { url -> String? in
            guard let data = try? Data(contentsOf: url),
                  let st = try? JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: data) else { return nil }
            return st.sampleSlot.text
        }
        XCTAssertTrue(decodedSamples.contains("# Fresh small sample after timeout"))
        XCTAssertTrue(decodedSamples.contains("# Older surviving spill"))
    }

    // MARK: - F-02 (P0): Damaged failed-save index cannot delete valid g1 snapshot; handles missing newer & genuine retirement

    @MainActor
    func testF02_DamagedIndexPreservesValidPayloadAndHandlesMissingNewerAndGenuineRetirement() throws {
        // Case 1: v1 index has storageGeneration=1 but spilledFilename=...-g2.md; valid ...-g1.md on disk!
        let dir1 = isolation.rootDirectory.appendingPathComponent("f02-mismatch", isDirectory: true)
        try FileManager.default.createDirectory(at: dir1, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = dir1

        let id1 = UUID()
        let origin1 = UUID()
        let body1 = "Incident: \(origin1.uuidString)\nRecovered valid snapshot body"
        let bytes1 = Data(body1.utf8)
        let digest1 = FeedbackAttachmentClient.digest(bytes1)
        let g1URL = dir1.appendingPathComponent("failed-save-\(id1.uuidString)-g1.md")
        try bytes1.write(to: g1URL)

        let damagedIndexJSON: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": id1.uuidString,
                "originIncidentID": origin1.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 0,
                "originDiagnosticsContentRevision": 0,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": digest1,
                "snapshotByteSize": bytes1.count,
                "spilledFilename": "failed-save-\(id1.uuidString)-g2.md",
                "storageGeneration": 1,
                "metadataRevision": 1,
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
        let idx1URL = dir1.appendingPathComponent("failed-saves-index.json")
        try JSONSerialization.data(withJSONObject: damagedIndexJSON).write(to: idx1URL)

        let store1 = GeneralFeedbackDraftStore()
        let done1 = expectation(description: "f02 mismatch load")
        store1.reconcilePersistedFailedSavesOnLaunch { done1.fulfill() }
        wait(for: [done1], timeout: 3.0)

        XCTAssertTrue(FileManager.default.fileExists(atPath: g1URL.path), "F-02: Valid g1 payload MUST NOT be deleted")
        XCTAssertEqual(try Data(contentsOf: g1URL), bytes1)
        XCTAssertNotNil(store1.failedSaveInventoryFailure, "F-02: Mismatched index must flag incomplete inventory")
        XCTAssertEqual(store1.failedReportSaves.count, 1, "F-02: Byte-verified g1 candidate should be recovered")
        XCTAssertEqual(store1.failedReportSaves.first?.id, id1)

        // Case 2: Valid record for g2 is missing while older g1 survives on disk -> keep g1 & flag incomplete!
        let dir2 = isolation.rootDirectory.appendingPathComponent("f02-missing-newer", isDirectory: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = dir2

        let id2 = UUID()
        let origin2 = UUID()
        let olderBody2 = "Incident: \(origin2.uuidString)\nSurviving older generation 1"
        let olderBytes2 = Data(olderBody2.utf8)
        let g1URL2 = dir2.appendingPathComponent("failed-save-\(id2.uuidString)-g1.md")
        try olderBytes2.write(to: g1URL2)
        let missingNewerIndex: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": id2.uuidString,
                "originIncidentID": origin2.uuidString,
                "originNotesRevision": 2,
                "originDiagnosticsRevision": 0,
                "originDiagnosticsContentRevision": 0,
                "originSaveRequestID": 2,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(Data("newer-missing".utf8)),
                "snapshotByteSize": 13,
                "spilledFilename": "failed-save-\(id2.uuidString)-g2.md",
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
        try JSONSerialization.data(withJSONObject: missingNewerIndex).write(to: dir2.appendingPathComponent("failed-saves-index.json"))

        let store2 = GeneralFeedbackDraftStore()
        let done2 = expectation(description: "f02 missing newer load")
        store2.reconcilePersistedFailedSavesOnLaunch { done2.fulfill() }
        wait(for: [done2], timeout: 3.0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: g1URL2.path), "F-02: Surviving older g1 copy must NOT be deleted when g2 is missing")
        XCTAssertNotNil(store2.failedSaveInventoryFailure)
        XCTAssertEqual(store2.failedReportSaves.count, 1)

        // Case 3: Genuine retirement cleans up retired file and empty index cleanly.
        let dir3 = isolation.rootDirectory.appendingPathComponent("f02-retired", isDirectory: true)
        try FileManager.default.createDirectory(at: dir3, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = dir3

        let id3 = UUID()
        let retiredURL = dir3.appendingPathComponent("failed-save-\(id3.uuidString)-g2.md")
        try Data("retired".utf8).write(to: retiredURL)
        let retiredIndex: [String: Any] = [
            "version": 1,
            "entries": [],
            "retiredEntries": [[
                "id": id3.uuidString,
                "spilledFilename": "failed-save-\(id3.uuidString)-g2.md",
                "storageGeneration": 2
            ]]
        ]
        let idx3URL = dir3.appendingPathComponent("failed-saves-index.json")
        try JSONSerialization.data(withJSONObject: retiredIndex).write(to: idx3URL)

        let store3 = GeneralFeedbackDraftStore()
        let done3 = expectation(description: "f02 retired load")
        store3.reconcilePersistedFailedSavesOnLaunch { done3.fulfill() }
        wait(for: [done3], timeout: 3.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: retiredURL.path), "F-02: Genuine retirement must unlink retired file")
        XCTAssertNil(store3.failedSaveInventoryFailure)
        XCTAssertTrue(store3.failedReportSaves.isEmpty)
    }

    // MARK: - F-03 (P0): Two consecutive read failures followed by readable retry still offer Keep Both

    @MainActor
    func testF03_SecondFailedReadDoesNotResetLocalEditBaselineAndOffersKeepBoth() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f03-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed, scope: UUID())
        let spillURL = spillDir.appendingPathComponent("\(incident.id.uuidString).json")
        let savedState = makePreservedState(sample: "# Saved disk draft", notes: "disk notes")
        let savedBytes = try JSONEncoder().encode(savedState)
        try savedBytes.write(to: spillURL)

        var failReadsRemaining = 2
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if failReadsRemaining > 0 {
                failReadsRemaining -= 1
                throw CocoaError(.fileReadNoPermission)
            }
            return try Data(contentsOf: url)
        }

        var conflictPromptShown = false
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in
            conflictPromptShown = true
            return .keepBoth
        }

        // Open unreadable saved draft with no memory copy -> Failure #1.
        let win = FeedbackMaterialWindow(IncidentDraft(incident))
        if let w = win.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.hasCompletedInitialSpillProbeForTesting && !win.isSpillRestoreInFlightForTesting })

        // User enters new sample after Failure #1.
        win.setEditorTextForTesting("# Newly typed local sample")

        // Retry #1 while file is STILL unreadable -> Failure #2 (MUST NOT reset baseline!).
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillRestoreInFlightForTesting })

        // Retry #2 once file becomes readable -> MUST show conflict prompt and Keep Both preserves typed bytes!
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { conflictPromptShown && !win.isSpillRestoreInFlightForTesting && win.isSwitchAlternateSnapshotVisibleForTesting })
        XCTAssertTrue(conflictPromptShown, "F-03: Conflict prompt must appear after two failed reads + one readable retry")
        XCTAssertTrue(win.isSwitchAlternateSnapshotVisibleForTesting)
        XCTAssertEqual(win.editorTextForTesting, "# Newly typed local sample")
        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.editorTextForTesting, "# Saved disk draft")
    }

    // MARK: - F-04 (P0): Save Oldest Draft exports delimiter-only TSV sample alongside non-empty document

    @MainActor
    func testF04_SaveOldestDraftExportsDelimiterOnlyTSVSampleWithoutTrimmingToEmpty() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f04-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore()
        let delimiterTSV = "\t\t\n\t\t\n"

        // Draft 1 (oldest) with delimiter-only TSV sample AND separate non-empty document slot.
        store.notes = "Oldest TSV draft"
        let oldestID = store.trackingIncident.id
        let oldestDocSlot = FeedbackMaterialWindow.MaterialSlot(
            text: "# Separate non-empty doc",
            originalURL: nil,
            provenance: "user-selected-file",
            displayName: "doc.md",
            resources: []
        )
        let oldestState = makePreservedState(
            sample: delimiterTSV,
            document: oldestDocSlot,
            notes: "Oldest TSV draft",
            textRev: store.notesEditRevision
        )
        try JSONEncoder().encode(oldestState).write(to: spillDir.appendingPathComponent("\(oldestID.uuidString).json"))
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(oldestID)

        // Fill archive to the 10-draft limit.
        for i in 2...11 {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "Draft \(i)"
        }
        XCTAssertEqual(store.previousDrafts.count, 10)

        let exportDest = isolation.rootDirectory.appendingPathComponent("f04-oldest-export.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportDest }

        let done = expectation(description: "save oldest draft")
        var committed = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
            committed = ok
            done.fulfill()
        }
        wait(for: [done], timeout: 5.0)
        XCTAssertTrue(committed)

        let exportedText = try String(contentsOf: exportDest, encoding: .utf8)
        XCTAssertTrue(exportedText.contains("### Failed fragment (sample.md)\n\n\(delimiterTSV)"),
                      "F-04: Delimiter-only TSV sample bytes must be exported verbatim instead of trimmed away")
        XCTAssertTrue(exportedText.contains("# Separate non-empty doc"))
    }

    // MARK: - F-05 (P1): Quit while Discard Draft is pending never recreates discarded draft; retains on removal error

    @MainActor
    func testF05_QuitDuringPendingDiscardDoesNotRecreateDraftAndRetainsOnRemovalError() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f05-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Case A: Successful discard while Quit fires mid-enumeration -> ZERO recreated files!
        let storeA = GeneralFeedbackDraftStore()
        storeA.notes = "Notes being discarded"
        let idA = storeA.trackingIncident.id
        let fileA = spillDir.appendingPathComponent("\(idA.uuidString).json")
        try JSONEncoder().encode(makePreservedState(notes: "Notes being discarded")).write(to: fileA)
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(idA)

        let enumEntered = DispatchSemaphore(value: 0)
        let enumRelease = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = { id in
            guard id == idA else { return }
            enumEntered.signal()
            _ = enumRelease.wait(timeout: .now() + 3.0)
        }

        let discardDoneA = expectation(description: "discard A finished")
        var discardResultA = false
        storeA.discardCurrentDraft { ok in
            discardResultA = ok
            discardDoneA.fulfill()
        }
        XCTAssertEqual(enumEntered.wait(timeout: .now() + 2.0), .success)

        // Press Quit while discard enumeration is paused!
        let (generalBatch, handledIDs) = storeA.persistUnsavedDraftsOnTerminationWithHandledIDs()
        let closedBatch = FeedbackMaterialWindow.persistClosedPreservedMaterialsOnTermination(excluding: handledIDs)
        let effectiveBatch = closedBatch ?? generalBatch ?? FeedbackMaterialWindow.capturePendingSpillSaveBatchID()
        XCTAssertTrue(handledIDs.contains(idA), "F-05: Pending discard ID must be excluded from quit persistence")
        XCTAssertNotNil(effectiveBatch, "F-05: Quit must still wait on the pending discard cleanup token")

        let quitFlushDoneA = expectation(description: "quit flush A")
        var quitFlushOKA = false
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: effectiveBatch, timeout: 3.0) { ok in
            quitFlushOKA = ok
            quitFlushDoneA.fulfill()
        }

        enumRelease.signal()
        wait(for: [discardDoneA, quitFlushDoneA], timeout: 4.0)
        XCTAssertTrue(discardResultA)
        XCTAssertTrue(quitFlushOKA)
        let remainingA = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(idA.uuidString) }
        XCTAssertTrue(remainingA.isEmpty, "F-05: Quit must never recreate a discarded draft")

        // Case B: Removal error during discard -> draft retained and quit flush reports failure (warning)!
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = nil
        let storeB = GeneralFeedbackDraftStore()
        storeB.notes = "Draft whose removal fails"
        let idB = storeB.trackingIncident.id
        let fileB = spillDir.appendingPathComponent("\(idB.uuidString).json")
        try JSONEncoder().encode(makePreservedState(notes: "Draft whose removal fails")).write(to: fileB)
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(idB)
        FeedbackMaterialWindow.spillFileRemoverForTesting = { _ in throw CocoaError(.fileWriteNoPermission) }

        let discardDoneB = expectation(description: "discard B failed")
        var discardResultB = true
        storeB.discardCurrentDraft { ok in
            discardResultB = ok
            discardDoneB.fulfill()
        }
        wait(for: [discardDoneB], timeout: 3.0)
        XCTAssertFalse(discardResultB)
        XCTAssertEqual(storeB.trackingIncident.id, idB, "F-05: Failed discard must retain draft")
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures, "F-05: Failed discard must require quit warning")
    }

    // MARK: - F-06 (P1): Role-aware repair honors unambiguous FluxMarkdown --default-md-roles across upgrade gap

    func testF06_RoleAwareRepairPreservesUnambiguousSelfChoiceAcrossUpgradeFallbackAndHandlesSplits() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06-ql", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let appexURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: appexURL, withIntermediateDirectories: true)

        let selfID = "com.xykong.Markdown"
        let fallbackB = "com.example.FallbackB"
        var didRegister = false
        var writtenRoles: [(String, LSRolesMask, String)] = []

        var rolesJSON: [String: [String: String]] = [:]
        var flatEditors: [String: String] = [:]
        for uti in QuickLookRegistration.types {
            rolesJSON[uti] = ["all": selfID, "viewer": selfID, "editor": selfID]
            flatEditors[uti] = selfID
        }

        let extID = QuickLookRegistration.identifier
        let mockOrderSnapshot = QuickLookRegistration.OrderPreferencesSnapshot(
            displayOrder: .valid([extID]),
            userHasOrdered: .valid(true)
        )
        let mockPluginKitOutput = "+    \(extID)(1.0)\tUUID\t\(appexURL.path)\n"

        let resSelf = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: flatEditors,
            explicitEditorRoles: rolesJSON,
            captureEditors: { Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, fallbackB) }) },
            currentEditorProvider: { _ in didRegister ? selfID : fallbackB },
            setEditorProvider: { uti, handler in
                writtenRoles.append((uti, .all, handler))
                return noErr
            },
            orderSnapshotProvider: { mockOrderSnapshot },
            runner: { cmd, args in
                if cmd.hasSuffix("lsregister") { didRegister = true }
                if cmd.hasSuffix("pluginkit"), args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: mockPluginKitOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { _ in
                let cur = didRegister ? selfID : fallbackB
                return QuickLookRegistration.EditorRoleHandlers(all: cur, viewer: cur, editor: cur)
            },
            setRoleHandlerProvider: { uti, mask, handler in
                writtenRoles.append((uti, mask, handler))
                return noErr
            },
            ledgerURL: dir.appendingPathComponent("ledger-self.json")
        )
        XCTAssertTrue(resSelf.succeeded, "F-06 self repair errors: \(resSelf.errors)")
        XCTAssertTrue(writtenRoles.isEmpty, "F-06: Must NOT write temporary upgrade fallback B when explicit snapshot selected FluxMarkdown for all three roles")
        XCTAssertEqual(resSelf.editorVerificationStatus, QuickLookRepairResult.EditorVerificationStatus.preserved)

        // Split roles (viewer=Reader, editor=Writer) -> still preserved cleanly!
        didRegister = false
        writtenRoles.removeAll()
        let readerID = "com.example.Reader"
        let writerID = "com.example.Writer"
        var liveViewer: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, readerID) })
        var liveEditor: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, writerID) })
        var splitRoles: [String: [String: String]] = [:]
        var splitFlat: [String: String] = [:]
        for uti in QuickLookRegistration.types {
            splitRoles[uti] = ["all": writerID, "viewer": readerID, "editor": writerID]
            splitFlat[uti] = writerID
        }
        let resSplit = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: splitFlat,
            explicitEditorRoles: splitRoles,
            captureEditors: { liveEditor },
            currentEditorProvider: { liveEditor[$0] },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { mockOrderSnapshot },
            runner: { cmd, args in
                if cmd.hasSuffix("lsregister") {
                    didRegister = true
                    for uti in QuickLookRegistration.types { liveViewer[uti] = selfID }
                }
                if cmd.hasSuffix("pluginkit"), args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: mockPluginKitOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { uti in
                QuickLookRegistration.EditorRoleHandlers(all: liveEditor[uti], viewer: liveViewer[uti], editor: liveEditor[uti])
            },
            setRoleHandlerProvider: { uti, mask, handler in
                writtenRoles.append((uti, mask, handler))
                if mask == .viewer { liveViewer[uti] = handler }
                if mask == .editor { liveEditor[uti] = handler }
                return noErr
            },
            ledgerURL: dir.appendingPathComponent("ledger-split.json")
        )
        XCTAssertTrue(resSplit.succeeded, "F-06 split repair errors: \(resSplit.errors)")
        for uti in QuickLookRegistration.types {
            XCTAssertEqual(liveViewer[uti], readerID)
            XCTAssertEqual(liveEditor[uti], writerID)
        }
    }

    // MARK: - F-07 (P1): Linking replacement Issue B after failed unlink of A persists B as sole primary with A excluded

    @MainActor
    func testF07_LinkReplacementIssueAfterFailedUnlinkAppliesConditionalUnlinkBeforeJoiningReplacement() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-followup", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stateFile = dir.appendingPathComponent("followup.json")
        let suite = "com.xykong.Markdown.test.r41.f07.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "feedback.followReplies")

        let inc = ErrorIncident(kind: .renderer, source: .app, phase: .failed, scope: UUID())
        var initial = FeedbackFollowUpState()
        initial.register(incident: inc.id, date: Date())
        let issueA = FeedbackIssue(number: 101, title: "Issue A", body: "Incident: \(inc.id.uuidString)", author: "user", createdAt: Date())
        try initial.associate(incident: inc.id, candidates: [issueA], manual: true, bodyAlreadyVerified: true)
        initial.merge(number: 101, replies: [FeedbackReply(id: 5001, author: "maintainer", body: "Old reply on A", createdAt: Date())])
        try JSONEncoder().encode(initial).write(to: stateFile)

        R41HostGitHubURLProtocol.setHandler { req in
            if req.url?.path.hasSuffix("/issues/202") == true {
                let obj: [String: Any] = [
                    "number": 202,
                    "title": "Replacement B",
                    "body": "Replacement issue",
                    "created_at": "2026-10-01T00:00:00Z",
                    "html_url": "https://github.com/xykong/flux-markdown/issues/202",
                    "user": ["login": "user"]
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: obj))
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R41HostGitHubURLProtocol.self]
        let controller = FeedbackFollowUpController(
            file: stateFile,
            session: URLSession(configuration: cfg),
            openURL: { _ in true },
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )

        func awaitCondition(timeout: TimeInterval = 4.0, _ pred: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if pred() { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return pred()
        }

        let loadedInitial = await awaitCondition {
            !controller.isLoadingInitialHistory
                && controller.state.reports.contains(where: { $0.incident == inc.id && $0.issue?.number == 101 })
        }
        XCTAssertTrue(loadedInitial, "F-07: Initial follow-up history must load before unlinking")

        // 1) Make directory read-only so unlink A fails to persist once!
        controller.confirmUnlinkIssueForTesting = { _, _ in true }
        XCTAssertEqual(Darwin.chmod(dir.path, 0o500), 0)
        let unlinkDone = expectation(description: "unlink A failed once")
        var unlinkSaved = true
        controller.unlinkIssue(for: inc.id, expectedIssueNumber: 101) { ok in
            unlinkSaved = ok
            unlinkDone.fulfill()
        }
        await fulfillment(of: [unlinkDone], timeout: 3.0)
        XCTAssertFalse(unlinkSaved)

        // 2) Restore writability and link replacement Issue B without separate retry.
        XCTAssertEqual(Darwin.chmod(dir.path, 0o700), 0)
        var persistSucceeded = false
        controller.onPersistWriteCompletedForTesting = { ok in
            if ok { persistSucceeded = true }
        }
        controller.link("https://github.com/xykong/flux-markdown/issues/202", incident: inc.id)
        let persisted = await awaitCondition(timeout: 4.0) { persistSucceeded }
        XCTAssertTrue(persisted)

        // Reload from disk: B MUST be sole primary, NO conflict, A excluded, A's old unread reply gone!
        let reloaded = try FeedbackFollowUpState.load(from: stateFile)
        let report = try XCTUnwrap(reloaded.reports.first(where: { $0.incident == inc.id }))
        XCTAssertEqual(report.issue?.number, 202)
        XCTAssertNil(report.conflictingIssue, "F-07: Replacement B must not become a conflict against unsaved-unlinked A")
        XCTAssertTrue(report.effectiveExcludedIssueNumbers.contains(101))
        XCTAssertTrue(report.replies.isEmpty)
    }

    // MARK: - F-08 (P1): Restoring rotated Keep Both draft populates parent from owner A while keeping B active

    @MainActor
    func testF08_RotatedKeepBothRestorePopulatesParentFromOwnerAAndKeepsActiveBAndCopyFlag() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f08-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let ownerAID = UUID()
        let activeBID = UUID()
        let ownerSnapA = FeedbackMaterialWindow.RetainedConflictSnapshot(
            id: ownerAID,
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(text: "# Sample A", originalURL: nil, provenance: "user-edited-sample", displayName: "a.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 5,
            diagnosticsContentRevision: 5,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "Custom Diag A",
            notes: "Owner A Notes",
            textEditRevision: 5,
            notesCopiedFromParent: true
        )
        let rotatedState = makePreservedState(
            id: activeBID,
            liveParentOwnerSnapshotID: ownerAID,
            sample: "# Sample B",
            notes: "Independent B Notes",
            textRev: 3,
            includeDiagnostics: false,
            diagRev: 3,
            explicitDiag: true,
            userEditedDiag: false,
            customDiag: nil,
            diagContentRev: 3,
            notesCopiedFromParent: false,
            alternates: [ownerSnapA]
        )
        try JSONEncoder().encode(rotatedState).write(to: spillDir.appendingPathComponent("\(incidentID.uuidString).json"))

        let parent = GeneralFeedbackDraftStore.shared
        parent.reset()
        let scanDone = expectation(description: "scan f08")
        parent.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone.fulfill() }
        wait(for: [scanDone], timeout: 3.0)

        // Open materials window for the restored draft so disk adoption runs.
        var openedMatWin: FeedbackMaterialWindow?
        parent.openMaterialsWindowHandlerForTesting = { matDraft in
            let w = FeedbackMaterialWindow(matDraft)
            if let nw = w.window { self.openedWindows.append(nw) }
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            openedMatWin = w
        }
        XCTAssertTrue(parent.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let matWin = try XCTUnwrap(openedMatWin)
        XCTAssertTrue(waitUntil(timeout: 3.0) { matWin.hasCompletedInitialSpillProbeForTesting && !matWin.isSpillRestoreInFlightForTesting })

        // Parent MUST have Owner A's notes & diagnostics while materials editor keeps Active B + notesCopiedFromParent == false!
        XCTAssertEqual(parent.notes, "Owner A Notes", "F-08: Parent must be populated from recorded owner A, not active B")
        XCTAssertEqual(parent.diagnostics, "Custom Diag A")
        XCTAssertEqual(matWin.editorTextForTesting, "# Sample B")
        XCTAssertFalse(matWin.activeNotesCopiedFromParentForTesting, "F-08: Disk adoption must restore B's notesCopiedFromParent=false")

        // Editing parent routes to Owner A and rotating keeps both notes distinct!
        parent.notes = "Owner A Notes Edited"
        parent.notesEditRevision = ErrorFeedback.nextEditRevision(for: incidentID)
        matWin.sync(from: parent.makeMaterialDraft())
        XCTAssertEqual(matWin.editorTextForTesting, "# Sample B")
        matWin.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(matWin.editorTextForTesting, "# Sample A")
        XCTAssertEqual(matWin.draftNotesForTesting, "Owner A Notes Edited")
        matWin.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(matWin.draftNotesForTesting, "Independent B Notes")
    }

    // MARK: - F-09 (P1): Same-file reload retains committed canonical path and disables sync symlink resolution on main

    @MainActor
    func testF09_SameFileReloadDoesNotPerformSynchronousMainThreadPathResolution() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09-reload", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("doc.md")
        try "# v1\n".write(to: file, atomically: true, encoding: .utf8)
        let canon = ReadingJourneyStore.path(file)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let view = MarkdownWebView(
            content: "# v1\n",
            isTruncated: false,
            fileURL: file,
            appearanceMode: .light,
            viewMode: .preview,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            defaultCopyFormat: .markdown,
            contentsSide: .right,
            nativeToolbarWidth: 200,
            starReminder: StarReminderSession()
        )
        let coord = view.makeCoordinator()
        coord.setCurrentCanonicalPathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: file, rendererReady: true)
        let gen = coord.committedDOMGenerationForTesting ?? coord.currentScopeForTesting.uuidString

        var syncResolvesOnMain = 0
        ReadingJourneyStore.onSynchronousPathResolveForTesting = { _ in
            if Thread.isMainThread { syncResolvesOnMain += 1 }
        }

        // Simulate clearing lookup cache without dropping committed path, AND even when BOTH paths are nil!
        coord.setCurrentCanonicalPathForTesting(nil)
        let saveBody: [String: Any] = [
            "action": "save",
            "generation": gen,
            "documentId": ReadingJourneyStore.documentID(canonicalPath: canon),
            "state": ["scrollY": 80.0, "zoom": 1.0, "progress": 0.25]
        ]
        XCTAssertTrue(coord.routeReadingJourneyBody(saveBody, webView: webView))
        XCTAssertEqual(syncResolvesOnMain, 0, "F-09: Committed DOM canonical path must survive reload without sync main-thread resolution")

        // Even if committed path is also nil (e.g. cold slow TSV lookup), host bridge MUST NOT resolve synchronously!
        coord.clearCommittedCanonicalPathForTesting()
        XCTAssertTrue(coord.routeReadingJourneyBody(saveBody, webView: webView))
        XCTAssertEqual(syncResolvesOnMain, 0, "F-09: Host ReadingJourneyBridge must disable synchronous path resolution on main")
    }

    // MARK: - F-10 (P1): UI scene updates, PDF setup, block copy, and Feedback refresh use cached prefs without disk stall

    @MainActor
    func testF10_FeedbackRefreshAndCachedRenderSnapshotNeverWaitOnStalledPreferenceReader() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f10-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        store.set("fr", forKey: "uiLanguage")
        store.set(18.0, forKey: "baseFontSize")
        store.set(false, forKey: "showCopyButtons")
        _ = store.synchronize()

        let suite = "com.xykong.Markdown.test.r41.f10.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)

        let gate = DispatchSemaphore(value: 0)
        var mainDiskReadCount = 0
        store.diskDataReaderForTesting = { _ in
            if Thread.isMainThread { mainDiskReadCount += 1 }
            _ = gate.wait(timeout: .now() + 2.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        defer { gate.signal() }

        // 1) Cached render snapshot returns immediately without touching disk on main!
        let t0 = Date()
        let snap = pref.cachedRenderPreferencesSnapshot()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.25)
        XCTAssertEqual(snap.uiLanguage, "fr")
        XCTAssertEqual(snap.baseFontSize, 18.0)
        XCTAssertFalse(snap.showCopyButtons)

        // 2) FeedbackView non-blocking refresh populates diagnostics immediately without stalling main!
        let draftStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { pref.cachedUILanguage })
        let t1 = Date()
        FeedbackView.refreshDraftDiagnosticsNonBlocking(
            draft: draftStore,
            preference: pref,
            quickLookSummaryProvider: { _ in "\nQuickLook: ok" }
        )
        XCTAssertLessThan(Date().timeIntervalSince(t1), 0.25)
        XCTAssertEqual(mainDiskReadCount, 0, "F-10: UI paths must never invoke synchronous disk preference reads on main")
        XCTAssertTrue(draftStore.diagnostics.contains("fr"))
    }

    // MARK: - F-11 (P1): Pre-mutation obsolete unclaimed discard settles on confirming rescan; true failure still blocks quit

    @MainActor
    func testF11_ObsoleteUnclaimedDiscardRefusalSettlesAfterConfirmingRescanWhileDirtyDraftStillBlocksQuit() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f11-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let vanishedID = UUID()
        let vanishedURL = spillDir.appendingPathComponent("\(vanishedID.uuidString).json")
        try JSONEncoder().encode(makePreservedState(sample: "# Vanished draft")).write(to: vanishedURL)

        let store = GeneralFeedbackDraftStore()
        let scan1 = expectation(description: "initial scan")
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scan1.fulfill() }
        wait(for: [scan1], timeout: 3.0)
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [vanishedID])

        // Another instance deletes the file before user clicks Discard Saved Materials.
        try FileManager.default.removeItem(at: vanishedURL)
        let discardDone = expectation(description: "obsolete discard refused")
        var discardOK = true
        store.discardRecoveredUnsentDraft(vanishedID) { ok in
            discardOK = ok
            discardDone.fulfill()
        }
        wait(for: [discardDone], timeout: 3.0)
        XCTAssertFalse(discardOK)
        XCTAssertEqual(store.recoveredDraftDiscardFailures[vanishedID]?.requiresRescan, true)

        // Confirming rescan observes disappearance and settles the pre-mutation mismatch token!
        let rescanDone = expectation(description: "confirming rescan")
        store.rescanRecoveredUnsentDraftAfterDiscardFailure(vanishedID) { rescanDone.fulfill() }
        wait(for: [rescanDone], timeout: 3.0)
        XCTAssertTrue(store.recoveredUnsentDrafts.isEmpty)
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures, "F-11: Pre-mutation obsolete discard refusal must settle after confirming rescan")

        // Two consecutive quits both succeed cleanly!
        for i in 1...2 {
            let quitDone = expectation(description: "quit \(i)")
            var okResult = false
            FeedbackMaterialWindow.waitForPendingSpillSavesAsync(timeout: 1.0) { ok in
                okResult = ok
                quitDone.fulfill()
            }
            wait(for: [quitDone], timeout: 2.0)
            XCTAssertTrue(okResult, "F-11: Quit #\(i) must not warn after confirming rescan settled obsolete discard")
        }
    }

    // MARK: - F-12 (P2): --reconcile-editor-state rejects unescaped long options and accepts -- or ./--name

    func testF12_ReconcileEditorStateRejectsUnescapedLongOptionsAndAllowsEscapedPaths() {
        let modes = [
            "--default-md-state", "--default-md-roles", "--reconcile-editor-state",
            "--repair-quicklook", "--quicklook-diagnostics", "--quicklook-self-test",
            "--export-pdf", "--register-only", "--unknown-flag"
        ]
        for flag in modes {
            let parsed = CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", flag])
            if case .invalid(_, let mode) = parsed {
                XCTAssertEqual(mode, "--reconcile-editor-state", "F-12: Unescaped option \(flag) must fail usage validation")
            } else {
                XCTFail("F-12: Expected .invalid for --reconcile-editor-state \(flag), got \(parsed)")
            }
        }
        // Bare `--` terminator is also invalid.
        if case .invalid(_, let mode) = CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "--"]) {
            XCTAssertEqual(mode, "--reconcile-editor-state")
        } else {
            XCTFail("F-12: Bare `--` terminator must be rejected")
        }
        // Escaped literal paths work!
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "--", "--literal.json"]),
            .reconcileEditorState(baselinePath: "--literal.json")
        )
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "./--literal.json"]),
            .reconcileEditorState(baselinePath: "./--literal.json")
        )
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "/tmp/baseline.json"]),
            .reconcileEditorState(baselinePath: "/tmp/baseline.json")
        )
    }

    // MARK: - F-13 (P2): Role snapshot errors reference --default-md-roles and describe both formats in all 6 locales

    func testF13_RoleSnapshotErrorsReferenceDefaultMDRolesAndDescribeBothFormatsInAllLocales() {
        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            let roleErr = CLIErrorGuidance.formatUnrepresentableEditorState(
                invalidTypes: ["net.daringfireball.markdown"],
                stage: "default-md-roles-capture",
                languagePreference: lang
            )
            XCTAssertTrue(roleErr.contains("--default-md-roles"), "F-13 (\(lang)): roles capture error must advise --default-md-roles")
            XCTAssertFalse(roleErr.contains("--default-md-state"), "F-13 (\(lang)): roles capture error must NOT direct to legacy --default-md-state")

            let invalidErr = CLIErrorGuidance.formatInvalidEditorState(languagePreference: lang)
            XCTAssertTrue(invalidErr.contains("role-handlers"), "F-13 (\(lang)): invalid editor-state error must describe role-handlers format")
            XCTAssertTrue(invalidErr.contains("--default-md-roles"), "F-13 (\(lang)): invalid editor-state error must recommend --default-md-roles")
            XCTAssertTrue(invalidErr.contains("--default-md-state"), "F-13 (\(lang)): invalid editor-state error must remain backward compatible")
        }
    }

    // MARK: - F-14 (P2): Scan failure vs unreadable data have distinct accurate copy with no unavailable discard claim

    @MainActor
    func testF14_SpillScanFailureAndUnreadableDataDistinguishedAcrossAllSixLocalesWithoutDiscardClaim() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f14-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // 1) Directory scan failure with no general report.
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in throw CocoaError(.fileReadNoPermission) }
        let inc1 = ErrorIncident(kind: .mermaid, source: .app, phase: .failed, scope: UUID())
        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        if let w = win1.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil(timeout: 2.0) { win1.hasCompletedInitialSpillProbeForTesting })

        // 2) Corrupt payload on disk with no general report.
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        let inc2 = ErrorIncident(kind: .mermaid, source: .app, phase: .failed, scope: UUID())
        try Data("{corrupt".utf8).write(to: spillDir.appendingPathComponent("\(inc2.id.uuidString).json"))
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        if let w = win2.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil(timeout: 2.0) { win2.hasCompletedInitialSpillProbeForTesting })

        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            win1.applyLocalization()
            win2.applyLocalization()
            let scanText = win1.spillRecoveryLabelTextForTesting
            let unreadText = win2.spillRecoveryLabelTextForTesting
            XCTAssertFalse(scanText.isEmpty)
            XCTAssertFalse(unreadText.isEmpty)
            XCTAssertNotEqual(scanText, unreadText, "F-14 (\(lang)): Scan failure and unreadable file must have distinct messages")
            XCTAssertFalse(scanText.localizedCaseInsensitiveContains("oversized"), "F-14 (\(lang)): Scan failure must not fabricate oversized edits")
            XCTAssertFalse(scanText.localizedCaseInsensitiveContains("discard"), "F-14 (\(lang)): Must not claim unavailable discard action")
            XCTAssertFalse(unreadText.localizedCaseInsensitiveContains("discard"), "F-14 (\(lang)): Must not claim unavailable discard action")
        }
        LocalizationManager.apply(languageCode: "en")
    }

    // MARK: - F-15 (P2): Clear Settings History invalidates archived originating draft's untouched diagnostics while keeping edits

    @MainActor
    func testF15_ClearSettingsHistoryInvalidatesOriginatingArchivedUntouchedDiagnosticsAndPreservesEdited() throws {
        // Case 1: Untouched generated diagnostics on report A -> switch to B -> Clear completes -> restore A!
        let store1 = GeneralFeedbackDraftStore()
        store1.recoveredDiagnosticsGeneratorForTesting = { "Fresh diagnostics AFTER clear" }
        store1.notes = "Report A notes"
        let idA = store1.trackingIncident.id
        _ = store1.applyGeneratedDiagnostics("Old diagnostics WITH cleared history event")
        let revA = store1.userDiagnosticsEditRevision
        let reqID1 = store1.beginClearSettingsHistoryRequest()

        // Switch to new report B before Clear Settings History finishes.
        store1.startNewReport(preserveCurrent: true)
        store1.notes = "Report B notes"
        _ = store1.applyGeneratedDiagnostics("Report B diagnostics")

        store1.applyClearSettingsHistoryResult(
            cleared: true,
            expectingIncidentID: idA,
            requestID: reqID1,
            expectingUserDiagnosticsEditRevision: revA,
            regenerate: {}
        )
        // Restore A -> untouched generated diagnostics MUST regenerate cleanly without old event!
        XCTAssertTrue(store1.restorePreviousDraft(idA))
        XCTAssertEqual(store1.diagnostics, "Fresh diagnostics AFTER clear")
        XCTAssertFalse(store1.fullReport.contains("Old diagnostics WITH cleared history event"))

        // Case 2: Manually edited diagnostics on report A -> MUST remain preserved verbatim!
        let store2 = GeneralFeedbackDraftStore()
        store2.recoveredDiagnosticsGeneratorForTesting = { "Fresh diagnostics AFTER clear" }
        store2.notes = "Report A edited"
        let idA2 = store2.trackingIncident.id
        _ = store2.applyGeneratedDiagnostics("Generated initial")
        store2.diagnostics = "User manually edited diagnostics"
        let revA2 = store2.userDiagnosticsEditRevision
        let reqID2 = store2.beginClearSettingsHistoryRequest()

        store2.startNewReport(preserveCurrent: true)
        store2.applyClearSettingsHistoryResult(
            cleared: true,
            expectingIncidentID: idA2,
            requestID: reqID2,
            expectingUserDiagnosticsEditRevision: revA2,
            regenerate: {}
        )
        XCTAssertTrue(store2.restorePreviousDraft(idA2))
        XCTAssertEqual(store2.diagnostics, "User manually edited diagnostics")
    }

    // MARK: - F-16 (P2): Parent marks restored draft loading until bytes arrive and surfaces retry on failure

    @MainActor
    func testF16_RestoreRecoveredDraftTracksLoadingStateAndSurfacesRetryOnReadFailure() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f16-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let id = UUID()
        let savedState = makePreservedState(sample: "# Saved sample", notes: "Recovered notes from disk", textRev: 4)
        try JSONEncoder().encode(savedState).write(to: spillDir.appendingPathComponent("\(id.uuidString).json"))

        let store = GeneralFeedbackDraftStore()
        let scanDone = expectation(description: "scan f16")
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone.fulfill() }
        wait(for: [scanDone], timeout: 3.0)

        // 1) Fail read first while delayed -> must show loading (NOT "Previous draft restored."), then failure with Retry!
        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        var shouldFail = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            readEntered.signal()
            _ = readRelease.wait(timeout: .now() + 2.0)
            if shouldFail {
                throw CocoaError(.fileReadNoPermission)
            }
            return try Data(contentsOf: url)
        }

        XCTAssertTrue(store.restoreRecoveredUnsentDraft(id, openMaterialsWindow: false))
        XCTAssertTrue(store.isLoadingActiveRecoveredDraft, "F-16: Must mark draft loading before saved bytes arrive")
        XCTAssertNotEqual(store.statusKey, "Previous draft restored.", "F-16: Must NOT claim restored before bytes arrive")
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)

        // Release failing read -> loading clears, load failure appears with reachable retry, copy marks incomplete!
        readRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isLoadingActiveRecoveredDraft && store.activeRecoveredDraftLoadFailure != nil })
        XCTAssertNotEqual(store.statusKey, "Previous draft restored.")
        XCTAssertTrue(store.copyReport(using: { _ in true }))
        XCTAssertEqual(store.statusKey, "Copied incomplete report. Previously saved draft could not be loaded from disk.")

        // 2) Retry once readable -> bytes arrive, failure clears, status transitions to restored!
        shouldFail = false
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let retryDone = expectation(description: "retry load succeeded")
        var retryOK = false
        store.retryLoadingRecoveredDraft { ok in
            retryOK = ok
            retryDone.fulfill()
        }
        wait(for: [retryDone], timeout: 3.0)
        XCTAssertTrue(retryOK)
        XCTAssertNil(store.activeRecoveredDraftLoadFailure)
        XCTAssertEqual(store.notes, "Recovered notes from disk")
        XCTAssertEqual(store.statusKey, "Previous draft restored.")
    }

    // MARK: - F-17 (P2): Exact positive Int64 decoder rejects fractional 42.5, booleans, and overflow in boundary rechecks

    @MainActor
    func testF17_FollowUpBoundaryRecheckRejectsFractionalAndBooleanIDsAndAcceptsExactInt64() async throws {
        // Direct unit coverage of exact decoder.
        XCTAssertEqual(FeedbackFollowUpController.decodeExactPositiveInt64(NSNumber(value: Int64(42))), 42)
        XCTAssertNil(FeedbackFollowUpController.decodeExactPositiveInt64(NSNumber(value: 42.5)))
        XCTAssertNil(FeedbackFollowUpController.decodeExactPositiveInt64(NSNumber(value: true)))
        XCTAssertNil(FeedbackFollowUpController.decodeExactPositiveInt64(NSNumber(value: false)))
        XCTAssertNil(FeedbackFollowUpController.decodeExactPositiveInt64(NSNumber(value: 0)))
        XCTAssertNil(FeedbackFollowUpController.decodeExactPositiveInt64(NSNumber(value: -5)))
        XCTAssertNil(FeedbackFollowUpController.decodeExactPositiveInt64(NSNumber(value: UInt64.max)))

        // End-to-end resumed page-2 sync where page-1 post-check returns `id: 42.5` then `true` then valid `42`!
        let dir = isolation.rootDirectory.appendingPathComponent("f17-followup", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stateFile = dir.appendingPathComponent("followup.json")
        let suite = "com.xykong.Markdown.test.r41.f17.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "feedback.followReplies")

        let inc = ErrorIncident(kind: .renderer, source: .app, phase: .failed, scope: UUID())
        let issueCreated = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-01T00:00:00Z"))
        var state = FeedbackFollowUpState()
        state.register(incident: inc.id, date: issueCreated)
        let issue = FeedbackIssue(number: 77, title: "Bug 77", body: "Incident: \(inc.id.uuidString)", author: "user", createdAt: issueCreated)
        try state.associate(incident: inc.id, candidates: [issue], manual: true, bodyAlreadyVerified: true)
        state.updateCommentCursor(
            incident: inc.id,
            issueNumber: 77,
            cursor: FeedbackCommentCursor(
                sinceISO: "2026-10-01T00:00:00Z",
                nextPage: 2,
                lastPageLastCommentID: 42,
                scanGeneration: 1
            )
        )
        try JSONEncoder().encode(state).write(to: stateFile)

        enum PostCheckMode { case fractional, boolean, valid }
        var mode: PostCheckMode = .fractional
        var page1CallCount = 0

        R41HostGitHubURLProtocol.setHandler { req in
            let pageItem = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value }
            if pageItem == "1" {
                page1CallCount += 1
                if page1CallCount % 2 == 1 {
                    // Pre-check returns valid 42.
                    return (200, ["Content-Type": "application/json"], Data(#"[{"id":42,"body":"p1","created_at":"2026-10-01T00:01:00Z","user":{"login":"maintainer"}}]"#.utf8))
                } else {
                    // Post-check returns fractional 42.5 / boolean true / valid 42!
                    switch mode {
                    case .fractional:
                        return (200, ["Content-Type": "application/json"], Data(#"[{"id":42.5,"body":"p1","created_at":"2026-10-01T00:01:00Z","user":{"login":"maintainer"}}]"#.utf8))
                    case .boolean:
                        return (200, ["Content-Type": "application/json"], Data(#"[{"id":true,"body":"p1","created_at":"2026-10-01T00:01:00Z","user":{"login":"maintainer"}}]"#.utf8))
                    case .valid:
                        return (200, ["Content-Type": "application/json"], Data(#"[{"id":42,"body":"p1","created_at":"2026-10-01T00:01:00Z","user":{"login":"maintainer"}}]"#.utf8))
                    }
                }
            }
            if pageItem == "2" {
                return (200, ["Content-Type": "application/json"], Data(#"[{"id":43,"body":"p2 reply","created_at":"2026-10-01T00:02:00Z","user":{"login":"maintainer"}}]"#.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R41HostGitHubURLProtocol.self]
        let controller = FeedbackFollowUpController(
            file: stateFile,
            session: URLSession(configuration: cfg),
            openURL: { _ in true },
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )

        func awaitCondition(timeout: TimeInterval = 4.0, _ pred: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if pred() { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return pred()
        }

        let initialLoaded = await awaitCondition { !controller.isLoadingInitialHistory && !controller.state.reports.isEmpty }
        XCTAssertTrue(initialLoaded)

        // 1) Fractional `42.5` post-check MUST fail without advancing scan!
        controller.refresh(force: true)
        let sawFractionalFailure = await awaitCondition { !controller.isSyncingForTesting && page1CallCount >= 2 && controller.scopedFailures[.replySync] != nil }
        XCTAssertTrue(sawFractionalFailure)
        XCTAssertTrue(controller.state.unread.isEmpty, "F-17: Fractional 42.5 boundary recheck must NOT advance scan")

        // 2) Boolean `true` post-check MUST fail without advancing scan!
        mode = .boolean
        page1CallCount = 0
        controller.refresh(force: true)
        let sawBooleanFailure = await awaitCondition { !controller.isSyncingForTesting && page1CallCount >= 2 && controller.scopedFailures[.replySync] != nil }
        XCTAssertTrue(sawBooleanFailure)
        XCTAssertTrue(controller.state.unread.isEmpty, "F-17: Boolean boundary recheck must NOT advance scan")

        // 3) Valid `42` post-check advances cleanly and surfaces reply 43!
        mode = .valid
        page1CallCount = 0
        controller.refresh(force: true)
        let sawReply43 = await awaitCondition { !controller.isSyncingForTesting && controller.state.unread.contains(where: { $0.reply.id == 43 }) }
        XCTAssertTrue(sawReply43)
    }

    // MARK: - F-18 (P3): Batch-open failure summary names Markdown and TSV across all 6 locales with 32 MB limit

    func testF18_BatchOpenFailureSummaryIncludesTSVAnd32MBLimitAcrossAllSixLocales() {
        let tsvA = URL(fileURLWithPath: "/tmp/a.tsv")
        let tsvB = URL(fileURLWithPath: "/tmp/b.tsv")
        let err = CocoaError(.fileReadNoPermission)

        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            let summary = WelcomeView.summarizeBatchFailures([(err, tsvA), (err, tsvB)])
            XCTAssertNotNil(summary)
            let text = summary?.summaryGuidance ?? ""
            XCTAssertTrue(text.contains("TSV"), "F-18 (\(lang)): Batch failure guidance must mention TSV")
            XCTAssertTrue(text.contains("Markdown"), "F-18 (\(lang)): Batch failure guidance must mention Markdown")
            XCTAssertTrue(text.contains("32"), "F-18 (\(lang)): Batch failure guidance must preserve 32 MB limit")
        }
        LocalizationManager.apply(languageCode: "en")
    }

    // MARK: - Cross-Slice build_scripts_tests F-04: Verified single-owner global lock FD handoff

    func testCrossSliceF04_VerifiedInheritedGlobalLockFDAllowsOwnerAndBlocksUnrelatedHolder() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f04-lock", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockURL = dir.appendingPathComponent("QuickLookRepairGlobal.lock")
        let baselineURL = dir.appendingPathComponent("baseline.json")
        try Data("{}".utf8).write(to: baselineURL)

        QuickLookRegistration.globalRepairLockURLForTesting = lockURL
        QuickLookRegistration.lockAcquireTimeoutForTesting = 0.08

        let ownerFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(ownerFD, 0)
        defer {
            _ = flock(ownerFD, LOCK_UN)
            Darwin.close(ownerFD)
        }
        XCTAssertEqual(flock(ownerFD, LOCK_EX | LOCK_NB), 0)

        // 1) Without inherited FD -> fails busy against the held global lock!
        QuickLookRegistration.inheritedGlobalLockFDForTesting = nil
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineURL),
            .failed(stage: "reconcile-global-lock-busy", reason: .operationFailed)
        )

        // 2) With verified owning inherited FD -> succeeds AND keeps parent's lock held!
        QuickLookRegistration.inheritedGlobalLockFDForTesting = ownerFD
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineURL),
            .succeeded
        )
        // Confirm competing open file description STILL gets EWOULDBLOCK (parent lock was NOT unlocked!).
        let competitorFD = Darwin.open(lockURL.path, O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(competitorFD, 0)
        defer { Darwin.close(competitorFD) }
        XCTAssertEqual(flock(competitorFD, LOCK_EX | LOCK_NB), -1)
        XCTAssertEqual(errno, EWOULDBLOCK)

        // 3) Passing an UNLOCKED FD to the same file while `ownerFD` holds lock -> rejected (busy)!
        QuickLookRegistration.inheritedGlobalLockFDForTesting = competitorFD
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineURL),
            .failed(stage: "reconcile-global-lock-busy", reason: .operationFailed)
        )
    }
}
