import AppKit
import Foundation
import WebKit
import XCTest

final class Round60HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r60-host-app")
        RecentDocumentOpenSequencer.shared.resetForTesting()
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        }
        ReadingJourneyStore.sharedOverrideForTesting = nil
        RecentDocumentOpenSequencer.shared.resetForTesting()
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        super.tearDown()
    }

    private func makeIsolatedDefaults(_ tag: String) throws -> UserDefaults {
        let suite = "Round60Host.\(tag).\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            throw TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable(suite)
        }
        isolatedDefaultSuites.append(suite)
        return d
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    private func makeCoordinator() -> MarkdownWebView.Coordinator {
        MarkdownWebView.Coordinator()
    }

    // MARK: - H-F01 (P1): Cold open restores late ReadingJourney snapshot and ignores automatic top save past watchdog

    @MainActor
    func testH60_01_ColdOpenRestoresLateReadingSnapshotAndPreservesSavedPositionPastWatchdog() throws {
        let defaults = try makeIsolatedDefaults("h60-01")
        let docPath = "/tmp/h60-01-cold.md"
        let docURL = URL(fileURLWithPath: docPath)
        let savedSnap = ReadingSnapshot(id: "sec-4", hash: "h4", index: 4, top: 30, scrollY: 960, zoom: 1.35)
        struct SeedEntry: Codable { var path: String; var state: ReadingSnapshot }
        let seeded = try JSONEncoder().encode([SeedEntry(path: docPath, state: savedSnap)])

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }

        // Watchdog expires quickly (40ms) while disk loader stays blocked until explicitly released.
        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 15.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 0.04
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 5.0), .success)
        XCTAssertTrue(waitUntil(timeout: 5.0) { !store.isInitialLoadPendingForTesting })
        XCTAssertTrue(store.isAwaitingInitialDiskHydration)
        ReadingJourneyStore.sharedOverrideForTesting = store

        let coord = makeCoordinator()
        let webView = NativeMagnifyingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let gen = coord.configureColdOpenReadingStateForTesting(
            webView: webView,
            fileURL: docURL,
            canonicalPath: docPath,
            appliedSnapshot: false
        )
        var restored: [ReadingSnapshot] = []
        coord.lateReadingRestoreAppliedForTesting = { restored.append($0) }

        // Automatic post-render top save arrives AFTER watchdog expired while physical read is still blocked.
        let docID = ReadingJourneyStore.documentID(canonicalPath: docPath)
        let autoTopBody: [String: Any] = [
            "action": "save",
            "generation": gen,
            "documentId": docID,
            "automatic": true,
            "state": ["id": "top", "hash": "t0", "index": 0, "top": 0.0, "scrollY": 0.0, "zoom": 1.0]
        ]
        XCTAssertTrue(coord.routeReadingJourneyBody(autoTopBody, webView: webView))

        // Release disk loader -> saved snapshot 960 @ 1.35x must survive merge AND restore into the cold-opened view!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { !store.isAwaitingInitialDiskHydration && restored.count == 1 })
        XCTAssertEqual(restored.first?.scrollY, 960)
        XCTAssertEqual(restored.first?.zoom, 1.35)
        XCTAssertEqual(store.state(canonicalPath: docPath)?.scrollY, 960)

        // Control: if user scrolled BEFORE late hydration arrives, late restore must NOT undo user's scroll!
        let store2 = ReadingJourneyStore(
            defaults: try makeIsolatedDefaults("h60-01-ctrl"),
            deferInitialLoad: true,
            initialLoaderForTesting: { seeded },
            initialLoadTimeoutForTesting: 2.0
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store2.isAwaitingInitialDiskHydration })
        ReadingJourneyStore.sharedOverrideForTesting = store2
        let coord2 = makeCoordinator()
        let gen2 = coord2.configureColdOpenReadingStateForTesting(
            webView: webView,
            fileURL: docURL,
            canonicalPath: docPath,
            appliedSnapshot: false
        )
        var restoredAfterUser: [ReadingSnapshot] = []
        coord2.lateReadingRestoreAppliedForTesting = { restoredAfterUser.append($0) }
        let userBody: [String: Any] = [
            "action": "save",
            "generation": gen2,
            "documentId": docID,
            "state": ["id": "sec-10", "hash": "h10", "index": 10, "top": 12.0, "scrollY": 1500.0, "zoom": 1.0]
        ]
        XCTAssertTrue(coord2.routeReadingJourneyBody(userBody, webView: webView))
        coord2.triggerReadingJourneyChangedForTesting()
        XCTAssertTrue(restoredAfterUser.isEmpty, "User scroll must supersede late cold-open restore")
        XCTAssertEqual(store2.state(canonicalPath: docPath)?.scrollY, 1500)
    }

    // MARK: - H-F02 (P1): Cleared or evicted parent-only report notes never reappear via closed materials cache

    @MainActor
    func testH60_02_ClearedAndEvictedParentNotesDoNotResurrectFromClosedPreservedMaterialsOnQuit() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let spillDir = rootDir.appendingPathComponent("h60-02-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Case 1: Enter distinctive note, cache closed parent-only materials snapshot, clear note, quit.
        let store = GeneralFeedbackDraftStore()
        store.notes = "SECRET_CLEARED_NOTE_H60_02"
        let clearedID = store.trackingIncident.id
        let closedState = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(text: "", originalURL: nil, provenance: "empty", displayName: nil, resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: store.includeDiagnostics,
            diagnosticsEditRevision: store.diagnosticsEditRevision,
            diagnosticsContentRevision: store.diagnosticsContentRevision,
            explicitDiagnosticsChoice: store.explicitDiagnosticsChoice,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: store.notes,
            textEditRevision: store.notesEditRevision,
            notesCopiedFromParent: true
        )
        FeedbackMaterialWindow.seedClosedPreservedStateForTesting(closedState, for: clearedID)
        XCTAssertTrue(FeedbackMaterialWindow.hasClosedPreservedState(for: clearedID))

        // Erase the entire note in parent -> closed parent-only cache must reconcile & retire!
        store.notes = ""
        XCTAssertFalse(FeedbackMaterialWindow.hasClosedPreservedState(for: clearedID),
                       "Clearing parent notes must retire parent-only closed preserved cache")

        let (_, handled) = store.persistUnsavedDraftsOnTerminationWithHandledIDs()
        _ = FeedbackMaterialWindow.persistClosedPreservedMaterialsOnTermination(excluding: handled)
        let waitDone = expectation(description: "termination spills settled")
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(timeout: 2.0) { _ in waitDone.fulfill() }
        wait(for: [waitDone], timeout: 3.0)

        let filesAfterClear = (try? FileManager.default.contentsOfDirectory(atPath: spillDir.path)) ?? []
        let dumpedClear = filesAfterClear.compactMap {
            try? String(contentsOf: spillDir.appendingPathComponent($0), encoding: .utf8)
        }.joined(separator: "\n")
        XCTAssertFalse(dumpedClear.contains("SECRET_CLEARED_NOTE_H60_02"),
                       "Cleared note must NOT be written to disk on quit")

        // Case 2: Archive a parent-only note with closed preserved state, fill 10 archive slots, evict oldest!
        let store2 = GeneralFeedbackDraftStore()
        store2.notes = "SECRET_EVICTED_NOTE_H60_02"
        let evictedID = store2.trackingIncident.id
        let evictedClosed = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(text: "", originalURL: nil, provenance: "empty", displayName: nil, resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: store2.includeDiagnostics,
            diagnosticsEditRevision: store2.diagnosticsEditRevision,
            diagnosticsContentRevision: store2.diagnosticsContentRevision,
            explicitDiagnosticsChoice: store2.explicitDiagnosticsChoice,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: store2.notes,
            textEditRevision: store2.notesEditRevision,
            notesCopiedFromParent: true
        )
        FeedbackMaterialWindow.seedClosedPreservedStateForTesting(evictedClosed, for: evictedID)

        // Archive 10 entries total (including evictedID as oldest), then keep 11th active and start new with discardOldest
        for i in 1...10 {
            store2.startNewReport(preserveCurrent: true)
            store2.notes = "Draft-\(i)"
        }
        store2.confirmOldestDraftEvictionForTesting = { _ in .discardOldest }
        let evictDone = expectation(description: "eviction complete")
        store2.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
            XCTAssertTrue(ok)
            evictDone.fulfill()
        }
        wait(for: [evictDone], timeout: 3.0)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !FeedbackMaterialWindow.hasClosedPreservedState(for: evictedID) },
                      "Evicted oldest draft's closed preserved state must be cleaned up even when material slots are empty")
    }

    // MARK: - H-F03 (P1): Schema-1 legacy editor recovery repairs and verifies individual viewer/editor roles

    func testH60_03_Schema1LegacyRecoveryRepairsAndVerifiesIndividualRoles() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let ledgerURL = rootDir.appendingPathComponent("h60-03-ledger.json")
        let selfID = "com.xykong.Markdown"
        let priorEditor = "com.example.RealEditor"

        // Seed schema-1 repair record with flat `preEditors` only (no role map), editorsRestored=false.
        let seedLedger: [String: Any] = [
            "schemaVersion": 1,
            "inProgress": true,
            "editorsRestored": false,
            "preEditors": ["public.markdown": priorEditor]
        ]
        try JSONSerialization.data(withJSONObject: seedLedger).write(to: ledgerURL)

        // Simulate LaunchServices where setting `.all` updates ONLY `.all` while `.viewer` / `.editor` stay on selfID
        // unless set explicitly per role!
        var liveAll = selfID
        var liveViewer = selfID
        var liveEditor = selfID
        var allowRoleSpecificFix = false

        let readRoles: (String) -> QuickLookRegistration.EditorRoleHandlers = { _ in
            QuickLookRegistration.EditorRoleHandlers(all: liveAll, viewer: liveViewer, editor: liveEditor)
        }
        let setRole: (String, LSRolesMask, String) -> OSStatus = { _, role, handler in
            if role == .all {
                liveAll = handler
                return noErr
            }
            if allowRoleSpecificFix {
                if role == .viewer { liveViewer = handler }
                if role == .editor { liveEditor = handler }
                return noErr
            }
            return OSStatus(-10810)
        }

        // First attempt: `.all` updates to priorEditor, but role-specific setters fail so `.viewer`/`.editor` stay selfID.
        // Startup reconciliation MUST NOT mark editorsRestored=true or delete the ledger!
        let outcome1 = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            currentEditorProvider: { _ in liveAll },
            setEditorProvider: { uti, handler in setRole(uti, .all, handler) },
            roleHandlersProvider: readRoles,
            setRoleHandlerProvider: setRole
        )
        XCTAssertEqual(outcome1, .unresolved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path),
                      "H-F03: Ledger must be retained while individual viewer/editor roles still point to FluxMarkdown")
        let midLedger = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: ledgerURL)) as? [String: Any])
        XCTAssertEqual(midLedger["editorsRestored"] as? Bool, false)

        // Second attempt: role-specific setters succeed -> all roles restored to priorEditor and ledger retires cleanly!
        allowRoleSpecificFix = true
        let outcome2 = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            currentEditorProvider: { _ in liveAll },
            setEditorProvider: { uti, handler in setRole(uti, .all, handler) },
            roleHandlersProvider: readRoles,
            setRoleHandlerProvider: setRole
        )
        XCTAssertEqual(outcome2, .reconciled)
        XCTAssertEqual(liveAll, priorEditor)
        XCTAssertEqual(liveViewer, priorEditor)
        XCTAssertEqual(liveEditor, priorEditor)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path),
                       "H-F03: Ledger retires once all roles are verified restored")
    }

    // MARK: - H-F04 (P2): Pre-open superseded Open Recent request never suppresses a later independent open of A

    @MainActor
    func testH60_04_PreOpenSupersededRecentRequestDoesNotSuppressSubsequentIndependentOpen() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urlA = rootDir.appendingPathComponent("h60-04-A.md")
        let urlB = rootDir.appendingPathComponent("h60-04-B.md")
        try "# A\n".write(to: urlA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: urlB, atomically: true, encoding: .utf8)

        let defaults = try makeIsolatedDefaults("h60-04")
        let history = RecentDocumentHistory(defaults: defaults, deferDefaultsIO: false)
        let sequencer = RecentDocumentOpenSequencer()

        var resolveA: ((Result<URL, Error>) -> Void)?
        var openedA = false
        var supersededA = false

        RecentDocumentCommands.openURL(
            urlA,
            history: history,
            sequencer: sequencer,
            resolve: { _, cb in resolveA = cb },
            openDocument: { _, _ in openedA = true },
            onSuperseded: { supersededA = true }
        )
        XCTAssertNotNil(resolveA)

        // Select B and complete B BEFORE A even resolves!
        let bDone = expectation(description: "B completes")
        RecentDocumentCommands.openURL(
            urlB,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in cb(NSDocument(), false, nil) },
            presentDocument: { _, _ in },
            recordHistory: { u, r in
                history.record(u, replacing: r)
                bDone.fulfill()
            }
        )
        wait(for: [bDone], timeout: 2.0)

        // Now A's resolver returns -> superseded before openDocument, so openDocument is never called.
        resolveA?(.success(urlA))
        XCTAssertTrue(supersededA)
        XCTAssertFalse(openedA, "Superseded pre-open request A must never call openDocument")

        // A subsequent independent scene appearance for A MUST be allowed to record history!
        XCTAssertTrue(sequencer.shouldRecordSceneAppearance(for: urlA),
                      "H-F04: Pre-open superseded request for A must NOT suppress a later independent open of A")
    }

    // MARK: - H-F05 (P2): View Source recovery is idempotent and never toggles Source back to Preview

    @MainActor
    func testH60_05_ViewSourceRecoverySelectsSourceIdempotentlyWithoutTogglingBackToPreview() {
        let selection = DocumentViewModeSelection(observeWindows: false)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        win.isReleasedWhenClosed = false
        defer { win.close() }

        var isSource = false
        var toggleCount = 0
        var selectSourceCount = 0
        func registerCurrent() {
            selection.register(
                isSource: isSource,
                toggle: {
                    toggleCount += 1
                    isSource.toggle()
                    registerCurrent()
                },
                selectSource: {
                    selectSourceCount += 1
                    isSource = true
                    registerCurrent()
                },
                for: win
            )
        }
        registerCurrent()

        // First call from Preview -> switches to Source.
        selection.selectSourceMode(for: win)
        XCTAssertTrue(isSource)
        XCTAssertEqual(selectSourceCount, 1)

        // Second call while ALREADY in Source (e.g. clicking stale View Source notice during pending Source render)
        // MUST keep Source selected and NEVER flip back to Preview!
        selection.selectSourceMode(for: win)
        XCTAssertTrue(isSource, "H-F05: Idempotent selectSourceMode must never flip Source back to Preview")
        XCTAssertEqual(toggleCount, 0)
    }

    // MARK: - H-F06 & H-F07 (P2): Discard Draft cancels queued registration; Quit waits for queued registration flush

    @MainActor
    func testH60_06_07_UntrackDropsQueuedRegistrationAndQuitPersistsPendingRegistration() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory

        // Part A (H-F06): Delay pref read, register A & B, untrack A, resolve true -> only B is tracked!
        let fileA = rootDir.appendingPathComponent("h60-06-followup.json")
        let defaultsA = try makeIsolatedDefaults("h60-06")
        let prefEnteredA = DispatchSemaphore(value: 0)
        let prefReleaseA = DispatchSemaphore(value: 0)
        defer { prefReleaseA.signal() }

        let controllerA = FeedbackFollowUpController(
            file: fileA,
            defaults: defaultsA,
            deferInitialLoad: true,
            followRepliesReaderForTesting: {
                prefEnteredA.signal()
                _ = prefReleaseA.wait(timeout: .now() + 2.0)
                return true
            },
            notifiedLogReaderForTesting: { [] },
            followRepliesHydrationTimeoutForTesting: 2.0
        )
        XCTAssertEqual(prefEnteredA.wait(timeout: .now() + 2.0), .success)

        let incA = ErrorFeedback.capture(.renderer, stage: "test-a", useCachedPreferences: true)
        let incB = ErrorFeedback.capture(.renderer, stage: "test-b", useCachedPreferences: true)
        controllerA.register(incA)
        controllerA.register(incB)
        controllerA.untrack(incA.id)

        prefReleaseA.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            controllerA.state.reports.contains(where: { $0.incident == incB.id })
        })
        XCTAssertFalse(controllerA.state.reports.contains(where: { $0.incident == incA.id }),
                       "H-F06: Discarded/untracked report A must NOT reappear when delayed pref read resolves true")

        // Part B (H-F07): Delay pref read (enabled=true), register C, immediately quit -> flush waits & persists C!
        let fileB = rootDir.appendingPathComponent("h60-07-followup.json")
        let defaultsB = try makeIsolatedDefaults("h60-07")
        let prefEnteredB = DispatchSemaphore(value: 0)
        let prefReleaseB = DispatchSemaphore(value: 0)
        defer { prefReleaseB.signal() }

        let controllerB = FeedbackFollowUpController(
            file: fileB,
            defaults: defaultsB,
            deferInitialLoad: true,
            followRepliesReaderForTesting: {
                prefEnteredB.signal()
                _ = prefReleaseB.wait(timeout: .now() + 2.0)
                return true
            },
            notifiedLogReaderForTesting: { [] },
            followRepliesHydrationTimeoutForTesting: 2.0
        )
        XCTAssertEqual(prefEnteredB.wait(timeout: .now() + 2.0), .success)

        let incC = ErrorFeedback.capture(.renderer, stage: "test-c", useCachedPreferences: true)
        controllerB.register(incC)
        XCTAssertTrue(controllerB.hasPendingTerminationPersistence,
                      "H-F07: Queued registration waiting on pref read must report pending termination persistence")

        var flushOK: Bool?
        controllerB.flushPendingPersistenceForTermination(timeout: 2.0) { ok in
            flushOK = ok
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(flushOK, "H-F07: Quit flush must not finish before pref read resolves and persists C")

        prefReleaseB.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { flushOK == true })
        let persisted = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: fileB))
        XCTAssertTrue(persisted.reports.contains(where: { $0.incident == incC.id }),
                      "H-F07: Report C must survive relaunch after quit during delayed pref read")

        // Part C (H-F07 opt-out): When pref resolves false, quit drops queued registration and returns true!
        let fileC = rootDir.appendingPathComponent("h60-07-optout.json")
        let defaultsC = try makeIsolatedDefaults("h60-07-optout")
        let prefEnteredC = DispatchSemaphore(value: 0)
        let prefReleaseC = DispatchSemaphore(value: 0)
        defer { prefReleaseC.signal() }

        let controllerC = FeedbackFollowUpController(
            file: fileC,
            defaults: defaultsC,
            deferInitialLoad: true,
            followRepliesReaderForTesting: {
                prefEnteredC.signal()
                _ = prefReleaseC.wait(timeout: .now() + 2.0)
                return false
            },
            notifiedLogReaderForTesting: { [] },
            followRepliesHydrationTimeoutForTesting: 2.0
        )
        XCTAssertEqual(prefEnteredC.wait(timeout: .now() + 2.0), .success)
        let incD = ErrorFeedback.capture(.renderer, stage: "test-d", useCachedPreferences: true)
        controllerC.register(incD)
        var optOutFlushOK: Bool?
        controllerC.flushPendingPersistenceForTermination(timeout: 2.0) { optOutFlushOK = $0 }
        prefReleaseC.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { optOutFlushOK == true })
        let persistedOptOut = try FeedbackFollowUpState.loadIfPresent(from: fileC)
        XCTAssertFalse(persistedOptOut?.reports.contains(where: { $0.incident == incD.id }) ?? false)
    }

    // MARK: - H-F08 (P2): Clear Settings History invalidates ALL untouched archived drafts while preserving manual edits

    @MainActor
    func testH60_08_ClearSettingsHistoryInvalidatesOtherArchivedDraftsAndPreservesEditedControl() {
        let store = GeneralFeedbackDraftStore()
        // Draft A (untouched generated diagnostics containing settings event)
        _ = store.applyGeneratedDiagnostics("Generated A: OLD_SETTINGS_CHANGE_EVENT")
        store.notes = "Notes A"
        let draftAID = store.trackingIncident.id

        // Draft E (user-edited diagnostics control)
        store.startNewReport(preserveCurrent: true)
        _ = store.applyGeneratedDiagnostics("Generated E: OLD_SETTINGS_CHANGE_EVENT")
        store.diagnostics = "MANUAL_EDITED_DIAG_CONTROL"
        store.notes = "Notes E"
        let draftEID = store.trackingIncident.id

        // Active Draft B (clear settings history from B)
        store.startNewReport(preserveCurrent: true)
        _ = store.applyGeneratedDiagnostics("Generated B: OLD_SETTINGS_CHANGE_EVENT")
        store.notes = "Notes B"

        var regeneratedCount = 0
        let reqID = store.beginClearSettingsHistoryRequest()
        store.applyClearSettingsHistoryResult(
            cleared: true,
            expectingIncidentID: store.trackingIncident.id,
            requestID: reqID,
            expectingUserDiagnosticsEditRevision: store.userDiagnosticsEditRevision
        ) {
            regeneratedCount += 1
            _ = store.applyGeneratedDiagnostics("Fresh clean diagnostics (no history)")
        }
        XCTAssertEqual(regeneratedCount, 1)

        // Draft A must have its generated diagnostics invalidated & marked for regeneration!
        let archivedA = store.previousDrafts.first(where: { $0.id == draftAID })
        XCTAssertEqual(archivedA?.diagnostics, "")
        XCTAssertEqual(archivedA?.needsDiagnosticsRegeneration, true)

        // Draft E (manually edited control) must remain preserved verbatim!
        let archivedE = store.previousDrafts.first(where: { $0.id == draftEID })
        XCTAssertEqual(archivedE?.diagnostics, "MANUAL_EDITED_DIAG_CONTROL")
        XCTAssertEqual(archivedE?.userEditedDiagnostics, false == true ? false : true)
        XCTAssertEqual(archivedE?.needsDiagnosticsRegeneration, false)
    }

    // MARK: - H-F09 (P2): Incomplete recovery draft cannot report "Report saved." or auto-advance Save-and-New

    @MainActor
    func testH60_09_IncompleteRecoveryLoadFailureRefusesNormalSaveAndLabelsIncompleteCopyExplicitly() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let spillDir = rootDir.appendingPathComponent("h60-09-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore()
        let missingID = UUID()
        let seededState = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(text: "# Sample", originalURL: nil, provenance: "user-edited-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 2,
            diagnosticsContentRevision: 2,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: "Saved diagnostics",
            notes: "Original saved notes",
            textEditRevision: 2
        )
        try JSONEncoder().encode(seededState).write(to: spillDir.appendingPathComponent("\(missingID.uuidString).json"), options: .atomic)
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil(timeout: 2.0) { scanDone })

        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(missingID, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 2.0) { store.activeRecoveredDraftLoadFailure != nil },
                      "Unreadable spill file must leave an active load failure")
        XCTAssertTrue(store.isActiveReportIncompleteFromRecovery)

        store.notes = "Added follow-up note"
        let dest = rootDir.appendingPathComponent("h60-09-out.md")

        // Normal complete save MUST be refused!
        let normalDone = expectation(description: "normal save refused")
        var normalOK = true
        var normalUnchanged = true
        store.saveReportAsyncDetailed(to: dest) { ok, unchanged in
            normalOK = ok
            normalUnchanged = unchanged
            normalDone.fulfill()
        }
        wait(for: [normalDone], timeout: 2.0)
        XCTAssertFalse(normalOK, "H-F09: Complete Save Report must refuse an incomplete recovery draft")
        XCTAssertFalse(normalUnchanged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))

        // Explicit incomplete-copy save succeeds, reports incomplete status (NOT "Report saved."), and returns unchanged=false!
        let incDone = expectation(description: "incomplete copy saved")
        var incOK = false
        var incUnchanged = true
        store.saveReportAsyncDetailed(to: dest, allowIncompleteWhileLoading: true) { ok, unchanged in
            incOK = ok
            incUnchanged = unchanged
            incDone.fulfill()
        }
        wait(for: [incDone], timeout: 2.0)
        XCTAssertTrue(incOK)
        XCTAssertFalse(incUnchanged, "H-F09: Incomplete recovery save must never allow Save-and-New auto-advance")
        XCTAssertNotEqual(store.status, ErrorFeedback.text("Report saved."))
        XCTAssertTrue(store.status.lowercased().contains("incomplete") || store.status.contains("不完整"))
    }

    // MARK: - H-F10 (P3): Re-enabling StarReminder during startup hydration resets prior shownCount and lastShown

    @MainActor
    func testH60_10_ReenableDuringStartupHydrationResetsOldDisplayCountAndLastShown() throws {
        let defaults = try makeIsolatedDefaults("h60-10")
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: baseNow)!

        // Seed persisted state with 2 displays (lastShown = yesterday) + 3 reading days.
        var oldState = StarReminderState(firstSeen: Calendar.current.date(byAdding: .day, value: -60, to: baseNow)!)
        for dayOffset in [-50, -40, -35] {
            oldState.recordReading(at: Calendar.current.date(byAdding: .day, value: dayOffset, to: baseNow)!)
        }
        oldState.recordDisplay(at: Calendar.current.date(byAdding: .day, value: -31, to: baseNow)!)
        oldState.recordDisplay(at: yesterday)
        XCTAssertEqual(oldState.displayCount, 2)
        let encodedOld = try JSONEncoder().encode(oldState)

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }

        let store = StarReminderStore(
            defaults: defaults,
            now: baseNow,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return encodedOld
            },
            initialLoadTimeoutForTesting: 2.0
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(store.isInitialLoadPendingForTesting)

        // Toggle off then on during delayed startup load!
        store.setEnabled(false, at: baseNow)
        store.setEnabled(true, at: baseNow)

        // Release hydration -> reenable(at: baseNow) must replay on loaded record, resetting displayCount=0 & lastDisplay=nil!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { store.isBaselineLoadedForTesting })
        XCTAssertEqual(store.state.displayCount, 0, "H-F10: Re-enabling during startup must reset persisted displayCount to 0")
        XCTAssertNil(store.state.lastDisplay, "H-F10: Re-enabling during startup must clear persisted lastDisplay")

        // Day 15 after re-enable (only 16 days after old yesterday display — would fail 30-day rule if old count leaked!)
        let day15 = Calendar.current.date(byAdding: .day, value: 15, to: baseNow)!
        XCTAssertTrue(store.claim(UUID(), now: day15),
                      "H-F10: Claim on day 15 after re-enable must succeed under the 14-day cooldown")
    }
}
