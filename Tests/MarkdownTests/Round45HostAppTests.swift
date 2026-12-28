import AppKit
import Foundation
import UserNotifications
import WebKit
import XCTest

private final class Host45MockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> Result<(Int, Data), Error>)?

    static func setHandler(_ handler: ((URLRequest) -> Result<(Int, Data), Error>)?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> Result<(Int, Data), Error>)? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let result = handler?(request) ?? .success((404, Data("[]".utf8)))
        switch result {
        case .success(let (code, data)):
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: code,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}
}

final class Round45HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r45-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        resetAllHostHooks()
    }

    override func tearDown() {
        for win in openedMaterialWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedMaterialWindows.removeAll()
        resetAllHostHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllHostHooks() {
        Host45MockURLProtocol.setHandler(nil)
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.shared.reset()
            GeneralFeedbackDraftStore.shared.resetRecoveryPersistenceForTesting()
            GeneralFeedbackDraftStore.shared.openMaterialsWindowHandlerForTesting = nil
            GeneralFeedbackDraftStore.shared.confirmOldestDraftEvictionForTesting = nil
            GeneralFeedbackDraftStore.shared.saveArchivedDraftDestinationProviderForTesting = nil
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
            FeedbackMaterialWindow.spillFileWriterForTesting = nil
            FeedbackMaterialWindow.spillFileRemoverForTesting = nil
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
            FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = nil
            FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
            FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
            FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
            FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
            FeedbackMaterialWindow.preservedConflictDestinationProviderForTesting = nil
            FeedbackMaterialWindow.preservedConflictRevealHandlerForTesting = nil
            FeedbackMaterialWindow.preservedConflictObserverForTesting = nil
            FeedbackMaterialWindow.detachedPreservedConflictPresenterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            GeneralFeedbackDraftStore.recoveredDraftReadTimeoutForTesting = nil
            GeneralFeedbackDraftStore.preservedConflictDestinationProviderForTesting = nil
            GeneralFeedbackDraftStore.preservedConflictRevealHandlerForTesting = nil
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
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.secondaryRecoveryObserverForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.015))
        }
        return predicate()
    }

    private func makeSlot(_ text: String, displayName: String = "sample.md") -> FeedbackMaterialWindow.MaterialSlot {
        FeedbackMaterialWindow.MaterialSlot(
            text: text,
            originalURL: nil,
            provenance: "captured",
            displayName: displayName,
            resources: [],
            sourceFormat: .markdown,
            windowScope: .full,
            startLineOffset: nil,
            startLineUnknown: false
        )
    }

    private func writeSpill(_ state: FeedbackMaterialWindow.PreservedMaterialState, to url: URL) throws {
        let data = try JSONEncoder().encode(state)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - F-01 (P0): Keep Both syncs parent report from parentOwnerSnapshot(), preserving retained alternate B's notes across quit

    @MainActor
    func testF01_KeepBothPreservesAlternateOwnerNotesThroughQuitAndRestore() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f01-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let snapAID = UUID()
        let snapBID = UUID()
        let snapCID = UUID()

        // Primary file: C with notes rev 2.
        let stateC = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: snapCID,
            liveParentOwnerSnapshotID: snapCID,
            sampleSlot: makeSlot("# Sample C"),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "charlie",
            textEditRevision: 2,
            notesCopiedFromParent: false
        )
        // Secondary file: active A ("alpha", rev 8) + alternate B ("bravo", rev 3), where B owns parent!
        let altB = FeedbackMaterialWindow.RetainedConflictSnapshot(
            id: snapBID,
            sampleSlot: makeSlot("# Sample B"),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "bravo",
            textEditRevision: 3,
            notesCopiedFromParent: true
        )
        let stateAB = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: snapAID,
            liveParentOwnerSnapshotID: snapBID,
            sampleSlot: makeSlot("# Sample A"),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "alpha",
            textEditRevision: 8,
            notesCopiedFromParent: false,
            alternateSnapshot: altB
        )

        let url1 = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        let url2 = spillDir.appendingPathComponent("\(incidentID.uuidString).draft-2.json")
        try writeSpill(stateC, to: url1)
        try writeSpill(stateAB, to: url2)

        // Restore via GeneralFeedbackDraftStore (reconcile -> restore -> open materials window).
        let store = GeneralFeedbackDraftStore.shared
        var reconcileDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { reconcileDone = true }
        XCTAssertTrue(waitUntil { reconcileDone && store.recoveredUnsentDrafts.contains { $0.id == incidentID } })

        var openedWin: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { draft in
            let w = FeedbackMaterialWindow(draft)
            self.openedMaterialWindows.append(w)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            _ = w.window
            openedWin = w
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let win = try XCTUnwrap(openedWin)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasSpillConflictForTesting })

        // Resolve Drafts -> Keep Both!
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && !win.isSpillSaveInFlightForTesting && !win.hasSpillConflictForTesting })

        // Parent report MUST carry B's "bravo" (owner), NOT A's "alpha"!
        XCTAssertEqual(store.notes, "bravo", "F-01: Keep Both must sync parent report from parentOwnerSnapshot() B, not displayed slot A")

        // Quit with materials window open -> flush termination spill -> verify on-disk survival of ALL THREE notes!
        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        if let batchID {
            var flushed = false
            FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 5.0) { _ in flushed = true }
            XCTAssertTrue(waitUntil { flushed })
        }

        let files = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(incidentID.uuidString) }
        XCTAssertFalse(files.isEmpty)
        var allSurvivingNotes = Set<String>()
        for f in files {
            if let st = try? JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: Data(contentsOf: f)) {
                for s in st.allDistinctSnapshots() {
                    allSurvivingNotes.insert(s.notes)
                }
            }
        }
        XCTAssertTrue(allSurvivingNotes.contains("bravo"), "F-01: Alternate owner B's unique notes 'bravo' MUST survive Keep Both + quit! Found: \(allSurvivingNotes)")
        XCTAssertTrue(allSurvivingNotes.contains("alpha"), "F-01: Active A's notes 'alpha' must survive")
        XCTAssertTrue(allSurvivingNotes.contains("charlie"), "F-01: C's notes 'charlie' must survive")
    }

    // MARK: - F-02 (P1): Unverified material spill publication protects destination, preserves predecessor, and blocks clean quit

    @MainActor
    func testF02_UnverifiedSpillPublicationPreservesPredecessorAndReportsUnresolvedQuit() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f02-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "f02")
        let origState = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: UUID(),
            liveParentOwnerSnapshotID: nil,
            sampleSlot: makeSlot("# Valid Predecessor Sample"),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "orig",
            textEditRevision: 1
        )
        let predURL = spillDir.appendingPathComponent("\(incident.id.uuidString).json")
        try writeSpill(origState, to: predURL)
        let origBytes = try Data(contentsOf: predURL)

        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = false
        let win = FeedbackMaterialWindow(draft)
        openedMaterialWindows.append(win)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        _ = win.window
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.editorTextForTesting == "# Valid Predecessor Sample" })

        // Edit sample text, then inject an external replacement right before post-publication verification
        // so `writeAtomicWithExpectation` returns `nil` revision with mismatched bytes on disk!
        win.setEditorTextForTesting("# Newly Edited Unsaved Sample")
        var tamperedTarget: URL?
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { target in
            guard target.deletingLastPathComponent().standardizedFileURL == spillDir.standardizedFileURL else { return }
            tamperedTarget = target
            try? Data("EXTERNAL-REPLACEMENT-BYTES".utf8).write(to: target, options: .atomic)
        }

        let batchID = try XCTUnwrap(FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination())
        var flushOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 5.0) { ok in flushOK = ok }
        XCTAssertTrue(waitUntil { flushOK != nil })

        XCTAssertEqual(flushOK, false, "F-02: Quit gate MUST reject unverified spill publication")
        XCTAssertTrue(FileManager.default.fileExists(atPath: predURL.path), "F-02: Last valid predecessor MUST NOT be retired on unverified publication")
        XCTAssertEqual(try Data(contentsOf: predURL), origBytes, "F-02: Predecessor bytes must remain untouched")
        if let tampered = tamperedTarget {
            XCTAssertTrue(FileManager.default.fileExists(atPath: tampered.path), "F-02: Externally replaced destination must be protected, not deleted")
            XCTAssertEqual(try Data(contentsOf: tampered), Data("EXTERNAL-REPLACEMENT-BYTES".utf8))
        }
    }

    // MARK: - F-03 (P1): Failed report whose snapshot disappears before index publish is not indexed as durable or evicted from RAM

    @MainActor
    func testF03_VanishedFailedReportSnapshotIsNotIndexedAsRecoverableOrEvictedFromRAM() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f03-failed", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 16 // force RAM eviction if marked durable!

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.includeDiagnostics = false
        store.notes = "Critical bug report text that must never be lost if spill disappears"

        var deletedPayloadURL: URL?
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = { _ in
            let files = (try? FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)) ?? []
            for f in files where f.lastPathComponent.hasPrefix("failed-save-") && f.pathExtension == "md" {
                deletedPayloadURL = f
                try? FileManager.default.removeItem(at: f)
            }
        }

        let badDest = isolation.rootDirectory.appendingPathComponent("missing-dir/report.md")
        var saveResult: Bool?
        store.saveReportAsync(
            to: badDest,
            writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) },
            completion: { ok in saveResult = ok }
        )
        XCTAssertTrue(waitUntil { saveResult == false && !store.failedReportSaves.isEmpty })
        XCTAssertTrue(waitUntil { store.failedReportSaves.first?.isSpillWriteInFlight == false })

        XCTAssertNotNil(deletedPayloadURL, "Test setup must have removed payload before index publish")
        let row = try XCTUnwrap(store.failedReportSaves.first)
        XCTAssertFalse(row.snapshot.isEmpty, "F-03: In-memory snapshot must NOT be evicted when disk payload vanished before commit")
        XCTAssertTrue(row.hasUnrepairedBrokenSpill, "F-03: Row must stay flagged as unrepaired")
        XCTAssertTrue(store.hasPendingRecoveryPersistence, "F-03: Quit gate must observe unresolved recovery failure")

        // Verify the failed-saves index does NOT claim this vanished row is durably indexed!
        let indexURL = spillDir.appendingPathComponent("failed-saves-index.json")
        if let rawIndex = try? Data(contentsOf: indexURL),
           let idxText = String(data: rawIndex, encoding: .utf8) {
            XCTAssertFalse(idxText.contains(row.id.uuidString), "F-03: Vanished snapshot must not be written into index as recoverable")
        }
    }

    // MARK: - F-04 (P1): One malformed sibling does not block selecting among two readable drafts or strand parent loading

    @MainActor
    func testF04_OneDamagedSiblingDoesNotBlockSelectingAmongTwoReadableDraftsOrStrandParent() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f04-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let state1 = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: UUID(),
            liveParentOwnerSnapshotID: nil,
            sampleSlot: makeSlot("# Readable Version One"),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "notes-one",
            textEditRevision: 2
        )
        let state2 = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: UUID(),
            liveParentOwnerSnapshotID: nil,
            sampleSlot: makeSlot("# Readable Version Two"),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "notes-two",
            textEditRevision: 3
        )
        let url1 = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        let url2 = spillDir.appendingPathComponent("\(incidentID.uuidString).draft-2.json")
        let corruptURL = spillDir.appendingPathComponent("\(incidentID.uuidString).draft-3.json")
        try writeSpill(state1, to: url1)
        try writeSpill(state2, to: url2)
        try Data("{corrupted-json".utf8).write(to: corruptURL)

        let store = GeneralFeedbackDraftStore.shared
        var reconcileDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { reconcileDone = true }
        XCTAssertTrue(waitUntil { reconcileDone && store.recoveredUnsentDrafts.contains { $0.id == incidentID } })

        var openedWin: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { draft in
            let w = FeedbackMaterialWindow(draft)
            self.openedMaterialWindows.append(w)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            _ = w.window
            openedWin = w
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let win = try XCTUnwrap(openedWin)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        // Parent loading MUST settle (enabling Copy Report / Save Report / Continue on GitHub)!
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft, "F-04: Parent loading must settle when 2+ readable drafts exist beside 1 malformed file")
        XCTAssertTrue(win.hasSpillConflictForTesting, "F-04: Conflict state must remain actionable")
        XCTAssertTrue(win.hasProtectedUnreadableSpillForTesting, "F-04: Damaged sibling must stay protected")

        // Clicking Resolve Drafts -> Use Restored Copy MUST present BOTH readable versions while keeping damaged file untouched!
        var presentedChoices: [FeedbackMaterialWindow.SpillRestoreVersionChoice] = []
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            presentedChoices = choices
            return choices.firstIndex(where: { $0.sampleText == "# Readable Version One" }) ?? 0
        }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && !presentedChoices.isEmpty })

        XCTAssertEqual(presentedChoices.count, 2, "F-04: Picker must offer both readable drafts")
        XCTAssertEqual(win.editorTextForTesting, "# Readable Version One", "F-04: User's chosen readable draft must be restored")
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptURL.path), "F-04: Malformed file must remain protected on disk")
        XCTAssertTrue(win.hasProtectedUnreadableSpillForTesting, "F-04: Unreadable-file protection must stay active")
        XCTAssertEqual(store.notes, "notes-one", "F-04: Chosen readable draft's notes must sync back to parent")

        // Also verify 0 valid + 1 malformed settles parent with failure (never stuck loading),
        // and 1 valid + 1 malformed settles parent with adopted readable draft while keeping malformed protected.
        let id0 = UUID()
        try Data("{broken-only".utf8).write(to: spillDir.appendingPathComponent("\(id0.uuidString).json"))
        let id1 = UUID()
        try writeSpill(state1, to: spillDir.appendingPathComponent("\(id1.uuidString).json"))
        try Data("{broken-sibling".utf8).write(to: spillDir.appendingPathComponent("\(id1.uuidString).draft-2.json"))

        var rec01 = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { rec01 = true }
        XCTAssertTrue(waitUntil { rec01 && store.recoveredUnsentDrafts.contains { $0.id == id0 } && store.recoveredUnsentDrafts.contains { $0.id == id1 } })

        var win0: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { d in
            let w = FeedbackMaterialWindow(d)
            self.openedMaterialWindows.append(w)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            _ = w.window
            win0 = w
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(id0, openMaterialsWindow: true))
        XCTAssertTrue(waitUntil { win0?.hasCompletedInitialSpillProbeForTesting == true })
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft, "F-04 (0 valid + 1 malformed): Parent loading must settle with failure")
        XCTAssertNotNil(store.activeRecoveredDraftLoadFailure, "F-04 (0 valid + 1 malformed): Failure banner must be recorded")

        var win1: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { d in
            let w = FeedbackMaterialWindow(d)
            self.openedMaterialWindows.append(w)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            _ = w.window
            win1 = w
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(id1, openMaterialsWindow: true))
        XCTAssertTrue(waitUntil { win1?.hasCompletedInitialSpillProbeForTesting == true })
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft, "F-04 (1 valid + 1 malformed): Parent loading must settle")
        XCTAssertEqual(win1?.editorTextForTesting, "# Readable Version One")
        XCTAssertTrue(win1?.hasProtectedUnreadableSpillForTesting == true)
    }

    // MARK: - F-05 (P1): Different parent owners remain distinct in picker, cleanup, and termination reread

    @MainActor
    func testF05_DifferentParentOwnersRemainDistinctInPickerAndTerminationReread() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f05-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let aID1 = UUID(), bID1 = UUID()
        let aID2 = UUID(), bID2 = UUID()

        func makePair(activeID: UUID, altID: UUID, ownerID: UUID) -> FeedbackMaterialWindow.PreservedMaterialState {
            let alt = FeedbackMaterialWindow.RetainedConflictSnapshot(
                id: altID,
                sampleSlot: makeSlot("# Sample B"),
                documentSlot: nil,
                previousDocumentSlot: nil,
                activeModeIndex: 0,
                includeDiagnostics: false,
                diagnosticsEditRevision: 1,
                diagnosticsContentRevision: 0,
                explicitDiagnosticsChoice: true,
                userEditedDiagnostics: false,
                customDiagnostics: nil,
                notes: "owner-B-notes",
                textEditRevision: 2
            )
            return FeedbackMaterialWindow.PreservedMaterialState(
                stateVersion: UUID(),
                activeSnapshotID: activeID,
                liveParentOwnerSnapshotID: ownerID,
                sampleSlot: makeSlot("# Sample A"),
                documentSlot: nil,
                previousDocumentSlot: nil,
                activeModeIndex: 0,
                includeDiagnostics: false,
                diagnosticsEditRevision: 1,
                diagnosticsContentRevision: 0,
                explicitDiagnosticsChoice: true,
                userEditedDiagnostics: false,
                customDiagnostics: nil,
                notes: "owner-A-notes",
                textEditRevision: 2,
                alternateSnapshot: alt
            )
        }

        let ownerAState = makePair(activeID: aID1, altID: bID1, ownerID: aID1)
        let ownerBState = makePair(activeID: aID2, altID: bID2, ownerID: bID2)
        XCTAssertFalse(ownerAState.matchesContentAndParentOwner(of: ownerBState), "F-05: Differing parent owners must not match")

        let url1 = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        let url2 = spillDir.appendingPathComponent("\(incidentID.uuidString).draft-2.json")
        try writeSpill(ownerAState, to: url1)
        try writeSpill(ownerBState, to: url2)

        let draft = IncidentDraft(ErrorIncident.restoredGeneralDraft(id: incidentID, environment: [:]))
        draft.includeDiagnostics = false
        let win = FeedbackMaterialWindow(draft)
        openedMaterialWindows.append(win)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        _ = win.window
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasSpillConflictForTesting })

        var choicesSeen: [FeedbackMaterialWindow.SpillRestoreVersionChoice] = []
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            choicesSeen = choices
            return 0
        }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && !choicesSeen.isEmpty })

        XCTAssertEqual(choicesSeen.count, 2, "F-05: Identical content with different parent owners must appear as 2 distinct picker choices")
        XCTAssertNotEqual(choicesSeen[0].preview, choicesSeen[1].preview, "F-05: Picker labels must distinguish which version supplies report notes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url1.path) && FileManager.default.fileExists(atPath: url2.path),
                      "F-05: Unchosen owner-mapping file must NOT be deleted as a duplicate")
    }

    // MARK: - F-06 (P1): Manual material saves and HTML exports fail when post-publication verification finds replaced bytes

    @MainActor
    func testF06_ManualMaterialSavesAndHTMLExportRejectReplacedBytesWhenRevisionIsNil() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06-verify", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Save Plain Text… in FeedbackMaterialWindow
        let incPlain = ErrorIncident(kind: .renderer, source: .app, stage: "f06-plain")
        let draftPlain = IncidentDraft(incPlain)
        draftPlain.includeDiagnostics = false
        draftPlain.materialContext = FeedbackMaterialContext(document: nil, sample: "EXPECTED-PLAIN-TEXT", originalURL: nil, provenance: "captured", mode: "sample")
        let winPlain = FeedbackMaterialWindow(draftPlain)
        openedMaterialWindows.append(winPlain)
        FeedbackMaterialWindow.registerRetainedForTesting(winPlain)
        _ = winPlain.window
        XCTAssertTrue(waitUntil { winPlain.hasCompletedInitialSpillProbeForTesting })

        let plainDest = dir.appendingPathComponent("plain-out.md")
        winPlain.savePlainTextDestinationProviderForTesting = { plainDest }
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { target in
            guard target.standardizedFileURL == plainDest.standardizedFileURL else { return }
            try? Data("DIFFERENT-SAME-LENG".utf8).write(to: target, options: .atomic)
        }
        var plainOK: Bool?
        winPlain.savePlainTextDraftForTesting { plainOK = $0 }
        XCTAssertTrue(waitUntil { plainOK != nil })
        XCTAssertEqual(plainOK, false, "F-06: Save Plain Text… must fail when destination bytes were replaced")

        // 2. Save Report… in FeedbackMaterialWindow (report-only draft)
        let incRep = ErrorIncident(kind: .general, source: .app, stage: "f06-report")
        let draftRep = IncidentDraft(incRep)
        draftRep.includeDiagnostics = false
        draftRep.restoreNotes("REPORT-BODY-123456")
        let winRep = FeedbackMaterialWindow(draftRep)
        openedMaterialWindows.append(winRep)
        FeedbackMaterialWindow.registerRetainedForTesting(winRep)
        _ = winRep.window
        XCTAssertTrue(waitUntil { winRep.hasCompletedInitialSpillProbeForTesting })

        let repDest = dir.appendingPathComponent("report-out.md")
        winRep.savePlainTextDestinationProviderForTesting = { repDest }
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { target in
            guard target.standardizedFileURL == repDest.standardizedFileURL else { return }
            try? Data("TAMPERED-BODY-9999".utf8).write(to: target, options: .atomic)
        }
        var repOK: Bool?
        winRep.saveReportDraftForTesting { repOK = $0 }
        XCTAssertTrue(waitUntil { repOK != nil })
        XCTAssertEqual(repOK, false, "F-06: Save Report… must fail when destination bytes were replaced")

        // 3. HTML export in MarkdownWebView.Coordinator
        let docURL = dir.appendingPathComponent("doc.md")
        try "# Doc".write(to: docURL, atomically: true, encoding: .utf8)
        let htmlDest = dir.appendingPathComponent("export.html")
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { target in
            guard target.standardizedFileURL == htmlDest.standardizedFileURL else { return }
            try? Data("<html>TAMPERED!</html>".utf8).write(to: target, options: .atomic)
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>EXPECTED!</html>",
            to: htmlDest,
            defaultFilename: "export.html",
            frozenScope: coord.errorRegistry.scope,
            frozenFileURL: docURL,
            frozenSettings: [:],
            frozenUILanguage: "en",
            attemptSequence: 1,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            webView.subviews.contains { $0 is IncidentNotice }
        }, "F-06: HTML export must keep failure notice visible when destination bytes were replaced")
    }

    // MARK: - F-07 (P1): Closing a document promotes attached preserved HTML/PDF conflict via production presentation path

    @MainActor
    func testF07_ClosingDocumentPromotesAttachedPreservedConflictViaProductionPresenter() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-teardown", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docURL = dir.appendingPathComponent("doc.md")
        let hiddenHTML = dir.appendingPathComponent(".flux-hidden.html")
        let savedVisible = dir.appendingPathComponent("saved-visible.html")
        try "# Doc".write(to: docURL, atomically: true, encoding: .utf8)
        try Data("<html>HIDDEN-SAVED</html>".utf8).write(to: hiddenHTML)

        var presentedTitle: String?
        var presentedAction: (() -> Void)?
        // Leave `detachedPreservedConflictPresenterForTesting == nil` so the PRODUCTION presenter path runs!
        ErrorFeedback.alertPresenterForTesting = { _, _, title, action in
            presentedTitle = title
            presentedAction = action
        }
        MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = { savedVisible }

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        coord.htmlFileWriterForTesting = { _, _, done in
            done(.failure(DestinationPublicationError.destinationChangedPreservingFile(hiddenHTML, isHiddenStaging: true)))
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>new</html>",
            to: dir.appendingPathComponent("target.html"),
            defaultFilename: "target.html",
            frozenScope: coord.errorRegistry.scope,
            frozenFileURL: docURL,
            frozenSettings: [:],
            frozenUILanguage: "en",
            attemptSequence: 1,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil { coord.pendingPreservedConflictsForTesting.count == 1 })
        XCTAssertNil(presentedTitle, "Must stay attached while document is open")

        // Close document (teardown) -> MUST promote ONCE via production ErrorFeedback.present!
        coord.teardown(webView: webView)
        XCTAssertTrue(waitUntil { presentedTitle != nil })
        XCTAssertEqual(presentedTitle, "Save Preserved Copy…")
        XCTAssertEqual(MarkdownWebView.Coordinator.detachedPreservedConflicts.count, 1)

        // Running the presented recovery action saves the hidden copy and retires the detached record!
        presentedAction?()
        XCTAssertTrue(waitUntil {
            FileManager.default.fileExists(atPath: savedVisible.path)
                && MarkdownWebView.Coordinator.detachedPreservedConflicts.isEmpty
        }, "F-07: Production recovery action must save hidden copy and retire detached entry")
    }

    // MARK: - F-08 (P1): Quit waits for an in-flight Save Preserved Copy operation

    @MainActor
    func testF08_QuitGateWaitsForConfirmedSavePreservedCopyOperation() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f08-quit", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hiddenSrc = dir.appendingPathComponent(".flux-hidden.md")
        let dest = dir.appendingPathComponent("visible.md")
        try Data("PRESERVED-DATA".utf8).write(to: hiddenSrc)

        let copyEntered = DispatchSemaphore(value: 0)
        let releaseCopy = DispatchSemaphore(value: 0)
        defer { releaseCopy.signal() }

        PrivateFileWriter.savePreservedConflictHookForTesting = { src, dst in
            copyEntered.signal()
            _ = releaseCopy.wait(timeout: .now() + 5.0)
            try FileManager.default.moveItem(at: src, to: dst)
        }

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.recordPreservedConflictIfNeeded(
            from: DestinationPublicationError.destinationChangedPreservingFile(hiddenSrc, isHiddenStaging: true),
            defaultFilename: "Report.md"
        )
        let rowID = try XCTUnwrap(store.preservedConflictRecoveries.first?.id)
        var copyFinished = false
        store.performPreservedConflictRecovery(
            rowID,
            destinationProvider: { dest },
            completion: { _ in copyFinished = true }
        )

        XCTAssertEqual(copyEntered.wait(timeout: .now() + 3.0), .success)
        XCTAssertTrue(DestinationPublicationQueue.shared.hasPendingConfirmedWrites, "F-08: Quit gate must observe active Save Preserved Copy write")

        var flushSummary: DestinationPublicationQueue.FlushSummary?
        DestinationPublicationQueue.shared.flushPendingWritesWithSummaryAsync(timeout: 5.0) { summary in
            flushSummary = summary
        }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        XCTAssertNil(flushSummary, "F-08: Quit flush must wait until Save Preserved Copy finishes")

        releaseCopy.signal()
        XCTAssertTrue(waitUntil { flushSummary != nil && copyFinished })
        XCTAssertEqual(flushSummary?.drained, true)
        XCTAssertEqual(flushSummary?.failedCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
    }

    // MARK: - F-09 (P2): Dismissing a preserved-conflict recovery row during an in-flight copy is blocked and failure reveals source

    @MainActor
    func testF09_DismissDuringInFlightPreservedCopyIsBlockedAndFailureStillRevealsSource() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09-dismiss", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hiddenSrc = dir.appendingPathComponent(".flux-hidden.md")
        let dest = dir.appendingPathComponent("occupied.md")
        try Data("HIDDEN".utf8).write(to: hiddenSrc)

        let copyEntered = DispatchSemaphore(value: 0)
        let releaseCopy = DispatchSemaphore(value: 0)
        defer { releaseCopy.signal() }

        PrivateFileWriter.savePreservedConflictHookForTesting = { _, _ in
            copyEntered.signal()
            _ = releaseCopy.wait(timeout: .now() + 5.0)
            throw DestinationPublicationError.destinationAlreadyExists
        }

        var revealedURLs: [URL] = []
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.recordPreservedConflictIfNeeded(
            from: DestinationPublicationError.destinationChangedPreservingFile(hiddenSrc, isHiddenStaging: true),
            defaultFilename: "Report.md"
        )
        let rowID = try XCTUnwrap(store.preservedConflictRecoveries.first?.id)
        store.performPreservedConflictRecovery(
            rowID,
            destinationProvider: { dest },
            revealHandler: { revealedURLs.append($0) }
        )
        XCTAssertEqual(copyEntered.wait(timeout: .now() + 3.0), .success)

        // Attempt to dismiss while copying -> MUST be ignored!
        store.dismissPreservedConflictRecovery(rowID)
        XCTAssertEqual(store.preservedConflictRecoveries.count, 1, "F-09: Row must not be dismissed while isSaving == true")

        // Fail copy with EEXIST -> row stays retryable AND original preserved URL is revealed!
        releaseCopy.signal()
        XCTAssertTrue(waitUntil { !revealedURLs.isEmpty })
        XCTAssertEqual(revealedURLs.map(\.standardizedFileURL), [hiddenSrc.standardizedFileURL], "F-09: Failed copy must reveal preserved source")
        XCTAssertEqual(store.preservedConflictRecoveries.first?.isSaving, false)
    }

    // MARK: - F-10 (P2): Dismissing a repeated archive cleanup failure clears the current attempt token and leaves no stale quit warning

    @MainActor
    func testF10_DismissingRepeatedArchiveCleanupFailureClearsCurrentQuitToken() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f10-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        // Populate 10 archived drafts; attach saved materials to the oldest one (#1).
        store.notes = "oldest-notes-1"
        let oldestID = store.trackingIncident.id
        let oldestState = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: UUID(),
            liveParentOwnerSnapshotID: nil,
            sampleSlot: makeSlot("# Oldest Archived Sample"),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "oldest-notes-1",
            textEditRevision: 1
        )
        try writeSpill(oldestState, to: spillDir.appendingPathComponent("\(oldestID.uuidString).json"))
        // Register spill presence via materials window probe so `hasUserEditedMaterials(for: oldestID)` is true.
        let oldestMatDraft = IncidentDraft(store.trackingIncident)
        oldestMatDraft.includeDiagnostics = false
        let oldestWin = FeedbackMaterialWindow(oldestMatDraft)
        openedMaterialWindows.append(oldestWin)
        FeedbackMaterialWindow.registerRetainedForTesting(oldestWin)
        _ = oldestWin.window
        XCTAssertTrue(waitUntil { oldestWin.hasCompletedInitialSpillProbeForTesting })
        oldestWin.window?.isReleasedWhenClosed = false
        oldestWin.close()
        XCTAssertTrue(waitUntil { FeedbackMaterialWindow.hasUserEditedMaterials(for: oldestID) })

        store.startNewReport(preserveCurrent: true)
        for i in 2...10 {
            store.notes = "archived-notes-\(i)"
            store.startNewReport(preserveCurrent: true)
        }
        store.notes = "current live notes 11"

        // Inject repeated disk removal failures for both the initial eviction and the Try Again retry!
        FeedbackMaterialWindow.spillFileRemoverForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }
        store.confirmOldestDraftEvictionForTesting = { _ in .discardOldest }

        var evictedOK: Bool?
        store.startNewReportWithEvictionCheck { ok in evictedOK = ok }
        XCTAssertTrue(waitUntil { evictedOK == true && store.archivedMaterialCleanupFailures.contains { $0.id == oldestID } })
        let token1 = try XCTUnwrap(FeedbackMaterialWindow.currentCleanupFailureToken(for: oldestID))
        XCTAssertEqual(store.archivedMaterialCleanupFailures.first(where: { $0.id == oldestID })?.cleanupToken, token1,
                       "F-10: First failure row must capture attempt token T1 immediately")

        // Retry cleanup -> fails a second time with a NEW token T2!
        var retryDone = false
        store.retryArchivedMaterialCleanup(oldestID) { _ in retryDone = true }
        XCTAssertTrue(waitUntil { retryDone })
        let token2 = try XCTUnwrap(FeedbackMaterialWindow.currentCleanupFailureToken(for: oldestID))
        XCTAssertNotEqual(token1, token2)
        XCTAssertEqual(store.archivedMaterialCleanupFailures.first(where: { $0.id == oldestID })?.cleanupToken, token2,
                       "F-10: Retry failure row must capture new attempt token T2, not stale T1")

        // Dismiss the repeated failure -> MUST clear T2 so Quit sees NO stale cleanup warning!
        store.dismissArchivedMaterialCleanupFailure(oldestID)
        XCTAssertNil(FeedbackMaterialWindow.currentCleanupFailureToken(for: oldestID),
                     "F-10: Dismissing repeated cleanup failure must clear current quit marker T2")
    }

    // MARK: - F-11 (P2): Repairing a quarantined failed-report snapshot clears snapshotCorrupted and aggregate warning immediately

    @MainActor
    func testF11_RepairingQuarantinedFailedReportClearsCorruptionFlagAndWarningImmediately() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f11-failed", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store1.includeDiagnostics = false
        let incidentID = store1.trackingIncident.id
        store1.notes = "Exact report text for F-11 repair"

        // 1. Fail Save Report… to spill valid generation 1 on disk.
        let badDest = isolation.rootDirectory.appendingPathComponent("f11-bad/report.md")
        var firstDone = false
        store1.saveReportAsync(to: badDest, writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }) { _ in
            firstDone = true
        }
        XCTAssertTrue(waitUntil { firstDone && !store1.hasPendingRecoveryPersistence && store1.failedReportSaves.count == 1 })
        let spilledURL = try XCTUnwrap(store1.failedReportSaves.first?.spilledSnapshotURL)

        // 2. Truncate spilled payload on disk and reload on fresh store -> row is quarantined!
        try Data("TRUNC".utf8).write(to: spilledURL, options: .atomic)
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reloaded = false
        store2.reconcilePersistedFailedSavesOnLaunch { reloaded = true }
        XCTAssertTrue(waitUntil { reloaded && store2.failedReportSaves.count == 1 })
        XCTAssertTrue(store2.failedReportSaves[0].snapshotCorrupted)
        XCTAssertTrue(store2.hasCorruptedFailedSaveWarning)

        // 3. Restore same incident identity + reproduce original notes with diagnostics off, fail Save Report… again -> verified repair!
        let matSpillDir = isolation.rootDirectory.appendingPathComponent("f11-mat", isDirectory: true)
        try FileManager.default.createDirectory(at: matSpillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = matSpillDir
        try writeSpill(
            FeedbackMaterialWindow.PreservedMaterialState(
                stateVersion: UUID(),
                activeSnapshotID: UUID(),
                liveParentOwnerSnapshotID: nil,
                sampleSlot: makeSlot(""),
                documentSlot: nil,
                previousDocumentSlot: nil,
                activeModeIndex: 0,
                includeDiagnostics: false,
                diagnosticsEditRevision: 1,
                diagnosticsContentRevision: 0,
                explicitDiagnosticsChoice: true,
                userEditedDiagnostics: false,
                customDiagnostics: nil,
                notes: "Exact report text for F-11 repair",
                textEditRevision: 1
            ),
            to: matSpillDir.appendingPathComponent("\(incidentID.uuidString).json")
        )
        var recDone = false
        store2.reconcileRecoveredUnsentMaterialDraftsOnLaunch { recDone = true }
        XCTAssertTrue(waitUntil { recDone && store2.recoveredUnsentDrafts.contains { $0.id == incidentID } })
        XCTAssertTrue(store2.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil { !store2.isLoadingActiveRecoveredDraft && store2.trackingIncident.id == incidentID })
        store2.includeDiagnostics = false
        store2.notes = "Exact report text for F-11 repair"

        var secondDone = false
        store2.saveReportAsync(to: badDest, writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }) { _ in
            secondDone = true
        }
        XCTAssertTrue(waitUntil { secondDone && !store2.hasPendingRecoveryPersistence })

        XCTAssertEqual(store2.failedReportSaves.count, 1)
        XCTAssertFalse(store2.failedReportSaves[0].snapshotCorrupted, "F-11: Repaired failed report must clear snapshotCorrupted immediately")
        XCTAssertFalse(store2.hasCorruptedFailedSaveWarning, "F-11: Aggregate corruption warning must clear immediately")
    }

    // MARK: - F-12 (P2): Corrected self-reply retires stale delivered Notification Center alert

    @MainActor
    func testF12_CorrectedSelfReplyRetiresAlreadyDeliveredNotificationCenterAlert() throws {
        let storageDir = isolation.rootDirectory.appendingPathComponent("f12-followup", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        let storageFile = storageDir.appendingPathComponent("followup.json")
        isolation.defaults.set(true, forKey: "feedback.followReplies")

        let incID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_780_000_000)
        let issue = FeedbackIssue(number: 4512, title: "Self reply test", body: "", author: "reporter-alice", createdAt: baseDate)
        var st = FeedbackFollowUpState()
        st.register(incident: incID, date: baseDate)
        try st.associate(incident: incID, candidates: [issue], manual: true, compact: false)
        try JSONEncoder().encode(st).write(to: storageFile)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Host45MockURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)

        var addedIDs: [String] = []
        var removedIDs: [String] = []
        let authorLock = NSLock()
        var returnKnownSelfAuthor = false

        let iso = ISO8601DateFormatter()
        let commentTimeStr = iso.string(from: baseDate.addingTimeInterval(30))
        Host45MockURLProtocol.setHandler { req in
            let urlStr = req.url?.absoluteString ?? ""
            if urlStr.contains("/issues/4512/comments") {
                let isSelf = authorLock.withLock { returnKnownSelfAuthor }
                let userField = isSelf ? "{\"login\":\"reporter-alice\"}" : "null"
                let json = "[{\"id\":77701,\"body\":\"My own follow-up comment\",\"created_at\":\"\(commentTimeStr)\",\"updated_at\":\"\(commentTimeStr)\",\"user\":\(userField)}]"
                return .success((200, Data(json.utf8)))
            }
            return .success((200, Data("[]".utf8)))
        }

        let ctrl = FeedbackFollowUpController(
            file: storageFile,
            session: mockSession,
            now: { baseDate.addingTimeInterval(authorLock.withLock { returnKnownSelfAuthor } ? 120 : 60) },
            defaults: isolation.defaults,
            attachmentJobsProvider: { [] },
            sharedPreference: isolation.preference
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrl.state.reports.count == 1 })
        ctrl.notificationAdder = { req, done in
            addedIDs.append(req.identifier)
            done(nil)
        }
        ctrl.notificationRemover = { ids in
            removedIDs.append(contentsOf: ids)
        }

        // Poll 1: comment has null user (unknown author) -> delivered to Notification Center!
        ctrl.refresh(force: true)
        XCTAssertTrue(waitUntil(timeout: 5.0) { !ctrl.isRefreshingForTesting && addedIDs == ["issue-4512"] })
        XCTAssertEqual(ctrl.state.unread.count, 1)

        // Poll 2: same comment now carries issue author "reporter-alice" -> purged as self-reply AND notification retired!
        authorLock.withLock { returnKnownSelfAuthor = true }
        ctrl.refresh(force: true)
        XCTAssertTrue(waitUntil(timeout: 5.0) { !ctrl.isRefreshingForTesting && ctrl.state.unread.isEmpty })
        XCTAssertTrue(removedIDs.contains("issue-4512"), "F-12: Stale delivered notification for #4512 must be retired from Notification Center")
    }

    // MARK: - F-13 (P2): Delayed Quick Look self-test pass from run A does not present after newer run B fails

    @MainActor
    func testF13_DelayedSelfTestPassFromRunASuppressedAfterNewerRunBFails() throws {
        let selfTest = QuickLookSelfTest()
        selfTest.defaultsStoreForTesting = isolation.defaults
        selfTest.pollDelayForTesting = 0.01
        selfTest.cleanupTimeoutForTesting = 5.0
        selfTest.extensionInfoProviderForTesting = {
            (URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"), "1.0", "1")
        }

        let lock = NSLock()
        var runACleanupEntered = false
        let releaseRunACleanup = DispatchSemaphore(value: 0)
        defer { releaseRunACleanup.signal() }

        selfTest.logQueryRunnerForTesting = { _ in
            RegistrationCommandResult(status: 0, output: "Rendered quicklook probe token")
        }
        selfTest.removeDirectoryForTesting = { url in
            lock.withLock { runACleanupEntered = true }
            _ = releaseRunACleanup.wait(timeout: .now() + 5.0)
            try? FileManager.default.removeItem(at: url)
        }

        var presentedEvents: [String] = []
        // Run A succeeds but its fixture cleanup is delayed.
        selfTest.show(
            presentFailure: { _ in presentedEvents.append("A-fail") },
            presentSuccess: { presentedEvents.append("A-pass") }
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runACleanupEntered } && !selfTest.isRunning })

        // Start Run B immediately and make fixture directory creation fail synchronously -> B presents immediately!
        selfTest.createDirectoryForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        selfTest.show(
            presentFailure: { _ in presentedEvents.append("B-fail") },
            presentSuccess: { presentedEvents.append("B-pass") }
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { presentedEvents == ["B-fail"] })

        // Release Run A's delayed cleanup -> A's obsolete pass MUST NOT present after B's failure!
        releaseRunACleanup.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertEqual(presentedEvents, ["B-fail"], "F-13: Obsolete Run A pass must be suppressed after newer Run B already presented failure")
    }

    // MARK: - F-14 (P2): CLI Quick Look self-test preserves captured query error chain and incident ID

    @MainActor
    func testF14_CLIQuickLookSelfTestPreservesDistinctCapturedQueryErrorsAndIncidentID() throws {
        func runCLIProbe(status: Int32) throws -> (QuickLookSelfTest.RunResult, (stdout: String, stderr: String, exitCode: Int32)) {
            let st = QuickLookSelfTest()
            st.defaultsStoreForTesting = isolation.defaults
            st.pollDelayForTesting = 0.005
            st.extensionInfoProviderForTesting = {
                (URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"), "1.0", "1")
            }
            st.logQueryRunnerForTesting = { _ in RegistrationCommandResult(status: status, output: "") }
            var captured: QuickLookSelfTest.RunResult?
            st.startWithResult { captured = $0 }
            XCTAssertTrue(waitUntil(timeout: 5.0) { captured != nil })
            let res = try XCTUnwrap(captured)
            let formatted = CLIErrorGuidance.formatQuickLookSelfTestResult(result: res, languagePreference: "en")
            return (res, formatted)
        }

        let (timeoutRes, timeoutOut) = try runCLIProbe(status: -15)
        let (missingRes, missingOut) = try runCLIProbe(status: -1)

        XCTAssertEqual(timeoutOut.stdout, "quicklook_preview=evidence_unavailable\n")
        XCTAssertEqual(missingOut.stdout, "quicklook_preview=evidence_unavailable\n")
        XCTAssertEqual(timeoutOut.exitCode, 1)
        XCTAssertEqual(missingOut.exitCode, 1)

        // Distinct sanitized POSIX codes (`ETIMEDOUT` = 60 vs `ENOENT` = 2) AND original incident identity preserved!
        XCTAssertTrue(timeoutOut.stderr.contains("NSPOSIXErrorDomain/\(ETIMEDOUT)") || timeoutOut.stderr.contains("code\":\(ETIMEDOUT)") || timeoutOut.stderr.contains("\(ETIMEDOUT)"),
                      "F-14: Timeout CLI stderr must carry sanitized ETIMEDOUT code: \(timeoutOut.stderr)")
        XCTAssertTrue(missingOut.stderr.contains("NSPOSIXErrorDomain/\(ENOENT)") || missingOut.stderr.contains("code\":\(ENOENT)") || missingOut.stderr.contains("\(ENOENT)"),
                      "F-14: Missing-executable CLI stderr must carry sanitized ENOENT code: \(missingOut.stderr)")
        XCTAssertNotEqual(timeoutOut.stderr, missingOut.stderr, "F-14: Timeout and missing-executable CLI errors must be distinguishable")

        // Verify original incident identity is preserved in the CLI-tagged incident via `withCLIContext`.
        let origTimeoutInc = try XCTUnwrap(timeoutRes.capturedIncident)
        let cliTimeoutInc = origTimeoutInc.withCLIContext(environment: [:], stage: "self-test-log-unavailable", reason: .operationFailed)
        XCTAssertEqual(cliTimeoutInc.id, origTimeoutInc.id, "F-14: CLI incident must preserve original incident ID")
        XCTAssertEqual(cliTimeoutInc.source, .cli, "F-14: CLI incident must retain CLI source")
        XCTAssertTrue(cliTimeoutInc.codes.contains { $0.code == Int(ETIMEDOUT) })
        let origMissingInc = try XCTUnwrap(missingRes.capturedIncident)
        let cliMissingInc = origMissingInc.withCLIContext(environment: [:], stage: "self-test-log-unavailable", reason: .operationFailed)
        XCTAssertEqual(cliMissingInc.id, origMissingInc.id)
        XCTAssertTrue(cliMissingInc.codes.contains { $0.code == Int(ENOENT) })
    }
}
