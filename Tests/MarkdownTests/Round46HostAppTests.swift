import AppKit
import Foundation
import UserNotifications
import WebKit
import XCTest

final class Round46HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r46-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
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
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.shared.reset()
            GeneralFeedbackDraftStore.shared.resetRecoveryPersistenceForTesting()
            GeneralFeedbackDraftStore.shared.openMaterialsWindowHandlerForTesting = nil
            GeneralFeedbackDraftStore.shared.confirmOldestDraftEvictionForTesting = nil
            GeneralFeedbackDraftStore.shared.saveArchivedDraftDestinationProviderForTesting = nil
            GeneralFeedbackDraftStore.shared.recoveredDiagnosticsGeneratorForTesting = nil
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
            FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = nil
            FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = nil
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
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func writeSpill(_ state: FeedbackMaterialWindow.PreservedMaterialState, to url: URL) throws {
        let data = try JSONEncoder().encode(state)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - F-01 (P1): Quit check and detached retry reject a ZIP whose destination failed verification

    @MainActor
    func testF01_QuitCheckAndDetachedRetryRejectReplacedZIPDestination() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f01-zip", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let inc = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(inc)
        let win = FeedbackMaterialWindow(draft)
        openedMaterialWindows.append(win)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        _ = win.window
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        let sampleText = "# Reproduction sample for F-01"
        win.setSourceTextForTesting(sampleText)
        let pkg = try FeedbackReproduction.prepare(source: sampleText, mode: "sample", diagnostics: "", incident: inc.id)

        // (a) Primary save paused inside `afterPublishBeforeRevisionVerifyHookForTesting`:
        // Quit begins waiting, another writer replaces the destination before verification,
        // and the publication ticket MUST settle as `.failed` so Quit sees failure!
        let destA = dir.appendingPathComponent("f01-quit.zip")
        let hookEntered = DispatchSemaphore(value: 0)
        let releaseHook = DispatchSemaphore(value: 0)
        defer { releaseHook.signal() }

        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { target in
            guard target.standardizedFileURL == destA.standardizedFileURL else { return }
            hookEntered.signal()
            _ = releaseHook.wait(timeout: .now() + 5.0)
            try? Data("TAMPERED-BEFORE-VERIFY".utf8).write(to: target, options: .atomic)
        }

        var writeResultA: Result<URL, Error>?
        win.writePackageAsync(to: destA, package: pkg) { writeResultA = $0 }
        XCTAssertEqual(hookEntered.wait(timeout: .now() + 5.0), .success)

        // Request quit drain while ticket A is in flight.
        var quitSummary: DestinationPublicationQueue.FlushSummary?
        DestinationPublicationQueue.shared.flushPendingWritesWithSummaryAsync(timeout: 5.0) { quitSummary = $0 }

        releaseHook.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { quitSummary != nil && writeResultA != nil })

        let summary = try XCTUnwrap(quitSummary)
        XCTAssertTrue(summary.drained)
        XCTAssertGreaterThan(summary.failedCount, 0, "F-01: Quit check MUST report a failed publication when ZIP verification fails")
        XCTAssertFalse(summary.allSucceeded, "F-01: Quit check must NOT accept drained queue when ZIP verification fails")
        if case .failure = writeResultA {
            // Expected!
        } else {
            XCTFail("F-01: writePackageAsync must fail on pre-release verification mismatch, got \(String(describing: writeResultA))")
        }
        XCTAssertNil(win.packageURL, "F-01: Failed verification must leave packageURL nil")
        XCTAssertFalse(win.isShowZIPEnabledForTesting, "F-01: Show ZIP must stay disabled")

        // (b) Closed window + detached Choose Another Folder retry ALSO verifies revision & digest
        // before settling DestinationPublicationQueue!
        let destClosed = dir.appendingPathComponent("f01-closed.zip")
        let destRetryBad = dir.appendingPathComponent("f01-retry-bad.zip")
        let destRetryGood = dir.appendingPathComponent("f01-retry-good.zip")

        let closedHookEntered = DispatchSemaphore(value: 0)
        let releaseClosedHook = DispatchSemaphore(value: 0)
        defer { releaseClosedHook.signal() }

        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { target in
            if target.standardizedFileURL == destClosed.standardizedFileURL {
                closedHookEntered.signal()
                _ = releaseClosedHook.wait(timeout: .now() + 5.0)
                try? Data("TAMPERED-CLOSED".utf8).write(to: target, options: .atomic)
            } else if target.standardizedFileURL == destRetryBad.standardizedFileURL {
                try? Data("TAMPERED-DETACHED-RETRY".utf8).write(to: target, options: .atomic)
            }
        }

        let win2 = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app)))
        openedMaterialWindows.append(win2)
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        _ = win2.window
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting })

        var detachedPresentations: [(URL, () -> Void)] = []
        win2.detachedZIPSaveFailurePresenterForTesting = { _, dest, _, retry in
            detachedPresentations.append((dest, retry))
        }

        var closedResult: Result<URL, Error>?
        win2.writePackageAsync(to: destClosed, package: pkg) { closedResult = $0 }
        XCTAssertEqual(closedHookEntered.wait(timeout: .now() + 5.0), .success)
        win2.window?.isReleasedWhenClosed = false
        win2.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win2.window!))
        releaseClosedHook.signal()

        XCTAssertTrue(waitUntil(timeout: 5.0) { closedResult != nil && detachedPresentations.count == 1 })
        if case .failure = closedResult {
            // Expected!
        } else {
            XCTFail("F-01: Closed-window verification failure must fail completion")
        }
        guard detachedPresentations.count >= 1 else { return }

        // Trigger detached retry to `destRetryBad` (tampered before verify) -> MUST fail and re-present recovery!
        FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = { destRetryBad }
        var retryBadResult: Result<URL, Error>?
        FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = { retryBadResult = $0 }
        detachedPresentations[0].1()
        XCTAssertTrue(waitUntil(timeout: 5.0) { retryBadResult != nil && detachedPresentations.count == 2 })
        if case .failure = retryBadResult {
            // Expected!
        } else {
            XCTFail("F-01: Detached retry must reject destination tampered before revision verify")
        }
        guard detachedPresentations.count >= 2 else { return }

        // Positive control: retry to `destRetryGood` without tampering succeeds cleanly!
        FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = { destRetryGood }
        var retryGoodResult: Result<URL, Error>?
        FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = { retryGoodResult = $0 }
        detachedPresentations[1].1()
        XCTAssertTrue(waitUntil(timeout: 5.0) { retryGoodResult != nil })
        if case .success(let u) = retryGoodResult {
            XCTAssertEqual(u.standardizedFileURL, destRetryGood.standardizedFileURL)
        } else {
            XCTFail("F-01 control: Clean detached retry must succeed; got \(String(describing: retryGoodResult))")
        }
    }

    // MARK: - F-02 (P1): Two readable versions and a damaged sibling keep report locked until version chosen

    @MainActor
    func testF02_TwoReadableVersionsAndDamagedSiblingKeepReportLockedUntilVersionChosen() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f02-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let state1 = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "# Sample One", originalURL: nil, provenance: "user-edited-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 2,
            diagnosticsContentRevision: 2,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "DIAG-VERSION-ONE",
            notes: "DETAILED-NOTES-VERSION-ONE",
            textEditRevision: 2
        )
        let state2 = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "# Sample Two", originalURL: nil, provenance: "user-edited-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 3,
            diagnosticsContentRevision: 3,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "DIAG-VERSION-TWO",
            notes: "DETAILED-NOTES-VERSION-TWO",
            textEditRevision: 3
        )
        try writeSpill(state1, to: spillDir.appendingPathComponent("\(incidentID.uuidString).json"))
        try writeSpill(state2, to: spillDir.appendingPathComponent("\(incidentID.uuidString).new-draft.json"))
        let corruptURL = spillDir.appendingPathComponent("\(incidentID.uuidString).draft-3.json")
        try Data("{not-valid-json".utf8).write(to: corruptURL)

        let store = GeneralFeedbackDraftStore.shared
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone && store.recoveredUnsentDrafts.contains { $0.id == incidentID } })

        var openedWin: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { d in
            let w = FeedbackMaterialWindow(d)
            self.openedMaterialWindows.append(w)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            _ = w.window
            openedWin = w
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let win = try XCTUnwrap(openedWin)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        // Report MUST NOT claim "Previous draft restored." or export blank notes before user picks!
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft)
        XCTAssertTrue(store.isAwaitingRecoveredDraftChoice, "F-02: Mixed 3-file case must require version choice")
        XCTAssertTrue(store.isActiveReportIncompleteFromRecovery)
        XCTAssertNotEqual(store.statusKey, "Previous draft restored.")

        var copiedText: String?
        XCTAssertFalse(store.copyReport { copiedText = $0; return true }, "F-02: Copy Report must be blocked before choosing a version")
        XCTAssertNil(copiedText)

        let saveDest = isolation.rootDirectory.appendingPathComponent("f02-report.md")
        var saveOutcome: (Bool, Bool)?
        store.saveReportAsyncDetailed(to: saveDest, completion: { ok, unchanged in saveOutcome = (ok, unchanged) })
        XCTAssertTrue(waitUntil { saveOutcome != nil })
        XCTAssertEqual(saveOutcome?.0, false, "F-02: Save Report must refuse saving blank report before choosing a version")
        XCTAssertFalse(FileManager.default.fileExists(atPath: saveDest.path))

        var openedURL: URL?
        XCTAssertFalse(store.openGitHubReport(followUp: .shared) { openedURL = $0; return true }, "F-02: GitHub handoff must stay blocked before choosing a version")
        XCTAssertNil(openedURL)

        // Choose version 1 directly from the report's Resolve Drafts… action!
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            choices.firstIndex { $0.sampleText == "# Sample One" } ?? 0
        }
        store.resolveRecoveredDraftConflict()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && store.notes == "DETAILED-NOTES-VERSION-ONE" })

        XCTAssertEqual(store.notes, "DETAILED-NOTES-VERSION-ONE")
        XCTAssertEqual(store.diagnostics, "DIAG-VERSION-ONE")
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptURL.path), "F-02: Damaged sibling stays protected on disk")
        // R49 Host F-01: While the damaged sibling remains unreadable on disk, the parent recovery
        // gate stays active even after picking a readable version!
        XCTAssertTrue(store.isAwaitingRecoveredDraftChoice)
        XCTAssertEqual(store.activeRecoveredDraftConflict?.hasDamagedSibling, true)
        XCTAssertFalse(store.copyReport { copiedText = $0; return true })

        // Once the damaged sibling is removed and the user resolves Version 1 cleanly, exports unlock!
        try FileManager.default.removeItem(at: corruptURL)
        store.resolveRecoveredDraftConflict()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && !store.isAwaitingRecoveredDraftChoice })

        XCTAssertTrue(store.copyReport { copiedText = $0; return true })
        XCTAssertTrue(copiedText?.contains("DETAILED-NOTES-VERSION-ONE") == true)
        XCTAssertTrue(copiedText?.contains("DIAG-VERSION-ONE") == true)

        var savedOK = false
        store.saveReportAsync(to: saveDest, completion: { savedOK = $0 })
        XCTAssertTrue(waitUntil { savedOK })
        let savedText = try String(contentsOf: saveDest, encoding: .utf8)
        XCTAssertEqual(savedText, copiedText)
    }

    // MARK: - F-03 (P1): Try Again routes through open editor and enumerates all candidates when closed

    @MainActor
    func testF03_RetryAfterTransientTimeoutRoutesThroughEditorAndEnumeratesAllCandidates() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f03-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let olderState = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "# Older Sample", originalURL: nil, provenance: "user-edited-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 2,
            diagnosticsContentRevision: 2,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "OLDER-DIAG",
            notes: "OLDER-NOTES-FROM-PRIMARY",
            textEditRevision: 2
        )
        let newerState = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "# Newer Sample", originalURL: nil, provenance: "user-edited-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 5,
            diagnosticsContentRevision: 5,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "NEWER-DIAG",
            notes: "NEWER-NOTES-FROM-NEW-DRAFT",
            textEditRevision: 5
        )
        try writeSpill(olderState, to: spillDir.appendingPathComponent("\(incidentID.uuidString).json"))
        try writeSpill(newerState, to: spillDir.appendingPathComponent("\(incidentID.uuidString).new-draft.json"))

        let store = GeneralFeedbackDraftStore.shared
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone && store.recoveredUnsentDrafts.contains { $0.id == incidentID } })

        // Stall initial probe past watchdog so both report and materials window enter retryable failure.
        let stallGate = DispatchSemaphore(value: 0)
        defer { stallGate.signal() }
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.12
        var shouldStall = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if shouldStall {
                _ = stallGate.wait(timeout: .now() + 2.0)
            }
            return try Data(contentsOf: url)
        }

        var openedWin: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { d in
            let w = FeedbackMaterialWindow(d)
            self.openedMaterialWindows.append(w)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            _ = w.window
            openedWin = w
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let win = try XCTUnwrap(openedWin)
        XCTAssertTrue(waitUntil(timeout: 3.0) { store.activeRecoveredDraftLoadFailure != nil && !win.isSpillRestoreInFlightForTesting })

        // Access recovers; leave materials window open and click Try Again in the report!
        shouldStall = false
        stallGate.signal()
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 5.0

        var offeredChoicesCount = 0
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            offeredChoicesCount = choices.count
            return choices.firstIndex { $0.sampleText == "# Newer Sample" }
        }

        store.retryLoadingRecoveredDraft()
        XCTAssertTrue(waitUntil(timeout: 4.0) { !store.isLoadingActiveRecoveredDraft && offeredChoicesCount == 2 && store.notes == "NEWER-NOTES-FROM-NEW-DRAFT" })
        XCTAssertEqual(offeredChoicesCount, 2, "F-03: Report Try Again with open materials window must enumerate both candidates")
        XCTAssertEqual(store.notes, "NEWER-NOTES-FROM-NEW-DRAFT", "F-03: Must NOT silently pick older primary file")

        // (b) Standalone path (NO materials window open): must enumerate all candidates and
        // require explicit version choice instead of silently returning the primary file!
        let id2 = UUID()
        try writeSpill(olderState, to: spillDir.appendingPathComponent("\(id2.uuidString).json"))
        try writeSpill(newerState, to: spillDir.appendingPathComponent("\(id2.uuidString).new-draft.json"))
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        store.openMaterialsWindowHandlerForTesting = nil

        var scan2Done = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scan2Done = true }
        XCTAssertTrue(waitUntil { scan2Done && store.recoveredUnsentDrafts.contains { $0.id == id2 } })
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(id2, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !store.isLoadingActiveRecoveredDraft && store.isAwaitingRecoveredDraftChoice })
        XCTAssertEqual(store.notes, "", "F-03: Closed-editor recovery must NOT silently import older primary notes")
        XCTAssertEqual(store.activeRecoveredDraftConflict?.versionCount, 2)
    }

    // MARK: - F-04 (P1): Delayed verification of an earlier ZIP cannot erase a later save failure

    @MainActor
    func testF04_DelayedVerificationOfEarlierZIPCannotEraseLaterSaveFailure() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f04-zip", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let inc = ErrorIncident(kind: .renderer, source: .app)
        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        openedMaterialWindows.append(win)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        _ = win.window
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting("# Sample F-04")

        let pkg = try FeedbackReproduction.prepare(source: "# Sample F-04", mode: "sample", diagnostics: "", incident: inc.id)
        let destA = dir.appendingPathComponent("a.zip")
        let destB = dir.appendingPathComponent("b.zip")
        let bytesA = Data("PK\u{03}\u{04}GENUINE-ARCHIVE-A".utf8)

        let verifyLock = NSLock()
        var verifyAEnteredFlag = false
        let releaseVerifyA = DispatchSemaphore(value: 0)
        defer { releaseVerifyA.signal() }

        win.zipWriterWithDigestForTesting = { _, dest, _, beforeCommit in
            if dest.standardizedFileURL == destB.standardizedFileURL {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            XCTAssertTrue(beforeCommit())
            try bytesA.write(to: dest, options: .atomic)
            return FeedbackAttachmentClient.digest(bytesA)
        }
        win.beforeZIPPostReleaseVerifyHookForTesting = { dest in
            if dest.standardizedFileURL == destA.standardizedFileURL {
                verifyLock.lock()
                verifyAEnteredFlag = true
                verifyLock.unlock()
                _ = releaseVerifyA.wait(timeout: .now() + 5.0)
            }
        }

        // Start A and wait until A is paused inside post-release verification (commit arbiter already cleared).
        var resA: Result<URL, Error>?
        win.writePackageAsync(to: destA, package: pkg) { resA = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            verifyLock.lock()
            defer { verifyLock.unlock() }
            return verifyAEnteredFlag
        })
        XCTAssertTrue(waitUntil { win.isSaveEnabledForTesting })

        // Without changing selection, start B at another destination and let B fail with EIO!
        var resB: Result<URL, Error>?
        win.writePackageAsync(to: destB, package: pkg) { resB = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { resB != nil && win.isReportFailureVisibleForTesting })
        XCTAssertEqual(win.lastFailureIncidentForTesting?.stage, "material-package")

        // Now let A's delayed post-release verification finish successfully!
        releaseVerifyA.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { resA != nil })

        // B's failure state MUST remain intact; A MUST NOT clear B's incident or enable Show ZIP!
        XCTAssertTrue(win.isReportFailureVisibleForTesting, "F-04: Delayed verification of A must not hide B's failure controls")
        XCTAssertEqual(win.lastFailureIncidentForTesting?.stage, "material-package")
        XCTAssertNil(win.packageURL, "F-04: Delayed A must not set packageURL over failed B")
        XCTAssertFalse(win.isShowZIPEnabledForTesting, "F-04: Delayed A must not enable Show ZIP over failed B")
    }

    // MARK: - F-05 (P2): Closing materials window during version conflict stops spinner and reopens cleanly

    @MainActor
    func testF05_ClosingMaterialsWindowDuringVersionConflictStopsSpinnerAndReopensCleanly() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f05-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let v1 = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "# Simple sample", originalURL: nil, provenance: "user-edited-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 2,
            diagnosticsContentRevision: 2,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "CUSTOM-DIAG-1",
            notes: "CONFLICT-NOTES-1",
            textEditRevision: 2
        )
        let v2 = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "# Simple sample", originalURL: nil, provenance: "user-edited-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 3,
            diagnosticsContentRevision: 3,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "CUSTOM-DIAG-2",
            notes: "CONFLICT-NOTES-2",
            textEditRevision: 3
        )
        try writeSpill(v1, to: spillDir.appendingPathComponent("\(incidentID.uuidString).json"))
        try writeSpill(v2, to: spillDir.appendingPathComponent("\(incidentID.uuidString).new-draft.json"))

        let store = GeneralFeedbackDraftStore.shared
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone && store.recoveredUnsentDrafts.contains { $0.id == incidentID } })

        var openedWindows: [FeedbackMaterialWindow] = []
        store.openMaterialsWindowHandlerForTesting = { d in
            let w = FeedbackMaterialWindow(d)
            self.openedMaterialWindows.append(w)
            openedWindows.append(w)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            _ = w.window
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        let firstWin = try XCTUnwrap(openedWindows.first)
        XCTAssertTrue(waitUntil { firstWin.hasCompletedInitialSpillProbeForTesting })

        XCTAssertFalse(store.isLoadingActiveRecoveredDraft, "F-05: Spinner must stop when probe discovers multiple candidates")
        XCTAssertTrue(store.isAwaitingRecoveredDraftChoice)

        // Close the materials window without editing or choosing a version (async close verification)!
        firstWin.window?.isReleasedWhenClosed = false
        if firstWin.windowShouldClose(firstWin.window!) {
            firstWin.window?.close()
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { firstWin.isClosedForTesting }, "F-05: Unchanged conflict window must close cleanly")

        XCTAssertFalse(store.isLoadingActiveRecoveredDraft, "F-05: Closing materials window must NEVER leave report spinning")
        XCTAssertTrue(store.isAwaitingRecoveredDraftChoice, "F-05: Direct Resolve Drafts… choice state must stay active")
        XCTAssertFalse(store.copyReport { _ in true })

        // Reopen directly from the report's Resolve Drafts… action and resolve!
        store.resolveRecoveredDraftConflict()
        XCTAssertEqual(openedWindows.count, 2, "F-05: Resolve Drafts… must reopen the closed materials window")
        let reopenedWin = openedWindows[1]
        XCTAssertTrue(waitUntil { reopenedWin.hasCompletedInitialSpillProbeForTesting })

        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            choices.firstIndex { $0.preview.contains("CONFLICT-NOTES-2") } ?? 1
        }
        store.resolveRecoveredDraftConflict()
        XCTAssertTrue(waitUntil { !reopenedWin.isSpillRestoreInFlightForTesting && !store.isAwaitingRecoveredDraftChoice })
        XCTAssertEqual(store.notes, "CONFLICT-NOTES-2")
        XCTAssertEqual(store.diagnostics, "CUSTOM-DIAG-2")
        XCTAssertTrue(store.copyReport { _ in true })
    }

    // MARK: - F-06 (P2): Background-restored notes-only draft regenerates diagnostics on restore while honoring opt-out & empty edits

    @MainActor
    func testF06_BackgroundRestoredNotesOnlyDraftRegeneratesDiagnosticsWhenRestoredFromArchive() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f06-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore.shared
        store.recoveredDiagnosticsGeneratorForTesting = { "REGENERATED-DIAGNOSTICS-F06" }

        // Case 1: Notes-only draft with diagnostics enabled and unedited (`customDiagnostics: nil`)
        // finishes restoring WHILE archived, then user switches back via Restore Previous Draft.
        let idIncluded = UUID()
        let stateIncluded = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "", originalURL: nil, provenance: "empty-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 2,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: false,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "BACKGROUND-NOTES-F06",
            textEditRevision: 2
        )
        try writeSpill(stateIncluded, to: spillDir.appendingPathComponent("\(idIncluded.uuidString).json"))

        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone && store.recoveredUnsentDrafts.contains { $0.id == idIncluded } })

        let readStarted = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            readStarted.signal()
            _ = releaseRead.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }

        XCTAssertTrue(store.restoreRecoveredUnsentDraft(idIncluded, openMaterialsWindow: false))
        XCTAssertEqual(readStarted.wait(timeout: .now() + 5.0), .success)

        // Archive the loading draft via Start New Report BEFORE the background read finishes!
        store.startNewReport(preserveCurrent: true)
        XCTAssertTrue(store.previousDrafts.contains { $0.id == idIncluded })

        // Let background read finish while `idIncluded` is archived.
        releaseRead.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            store.previousDrafts.first(where: { $0.id == idIncluded })?.notes == "BACKGROUND-NOTES-F06"
        })

        // Switch back via Restore Previous Draft -> diagnostics MUST be regenerated!
        XCTAssertTrue(store.restorePreviousDraft(idIncluded))
        XCTAssertEqual(store.notes, "BACKGROUND-NOTES-F06")
        XCTAssertTrue(store.includeDiagnostics)
        XCTAssertEqual(store.diagnostics, "REGENERATED-DIAGNOSTICS-F06", "F-06: Archived notes-only recovery must regenerate selected diagnostics")

        // Case 2: Opt-out (`includeDiagnostics: false`) must NOT regenerate.
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let idOptOut = UUID()
        let stateOptOut = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "", originalURL: nil, provenance: "empty-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 2,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "OPTOUT-NOTES",
            textEditRevision: 2
        )
        try writeSpill(stateOptOut, to: spillDir.appendingPathComponent("\(idOptOut.uuidString).json"))

        // Case 3: Deliberately edited empty diagnostics (`userEditedDiagnostics: true, customDiagnostics: ""`) must stay empty.
        let idEditedEmpty = UUID()
        let stateEditedEmpty = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "", originalURL: nil, provenance: "empty-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 2,
            diagnosticsContentRevision: 2,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "",
            notes: "EDITED-EMPTY-DIAG-NOTES",
            textEditRevision: 2
        )
        try writeSpill(stateEditedEmpty, to: spillDir.appendingPathComponent("\(idEditedEmpty.uuidString).json"))

        var scan2 = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scan2 = true }
        XCTAssertTrue(waitUntil {
            scan2
                && store.recoveredUnsentDrafts.contains { $0.id == idOptOut }
                && store.recoveredUnsentDrafts.contains { $0.id == idEditedEmpty }
        })

        for (targetID, expectedInclude) in [(idOptOut, false), (idEditedEmpty, true)] {
            let gateStart = DispatchSemaphore(value: 0)
            let gateRelease = DispatchSemaphore(value: 0)
            FeedbackMaterialWindow.spillFileReaderForTesting = { url in
                gateStart.signal()
                _ = gateRelease.wait(timeout: .now() + 5.0)
                return try Data(contentsOf: url)
            }
            XCTAssertTrue(store.restoreRecoveredUnsentDraft(targetID, openMaterialsWindow: false))
            XCTAssertEqual(gateStart.wait(timeout: .now() + 5.0), .success)
            store.startNewReport(preserveCurrent: true)
            gateRelease.signal()
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                let archived = store.previousDrafts.first(where: { $0.id == targetID })
                return archived != nil && !(archived?.notes.isEmpty ?? true)
            })
            XCTAssertTrue(store.restorePreviousDraft(targetID))
            XCTAssertEqual(store.includeDiagnostics, expectedInclude)
            XCTAssertEqual(store.diagnostics, "", "F-06: Must preserve opt-out and deliberately edited empty diagnostics")
        }
    }

    // MARK: - F-07 (P2): Out-of-order report failures preserve newer filename, error, and incident in both lists

    @MainActor
    func testF07_OutOfOrderReportSaveFailuresKeepNewerFilenameErrorAndIncidentInBothLists() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f07-failed", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Out-of-order save test notes"
        store.includeDiagnostics = false

        let destA = isolation.rootDirectory.appendingPathComponent("A.md")
        let destB = isolation.rootDirectory.appendingPathComponent("B.md")
        let errA = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        let errB = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))

        // (a) Visible `failedReportSaves` list: delay A so B fails first, then let A fail second.
        let aEntered = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }

        var aDone = false
        var bDone = false
        store.saveReportAsync(to: destA, writer: { _, _ in
            aEntered.signal()
            _ = releaseA.wait(timeout: .now() + 5.0)
            throw errA
        }) { _ in aDone = true }
        XCTAssertEqual(aEntered.wait(timeout: .now() + 5.0), .success)

        store.saveReportAsync(to: destB, writer: { _, _ in
            throw errB
        }) { _ in bDone = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { bDone && store.failedReportSaves.count == 1 })
        let bIncidentID = store.failedReportSaves[0].failureDraft.incident.id

        releaseA.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { aDone })

        XCTAssertEqual(store.failedReportSaves.count, 1)
        XCTAssertEqual(store.failedReportSaves[0].defaultFilename, "B.md", "F-07: Older failure A must not replace B's filename")
        XCTAssertEqual((store.failedReportSaves[0].error as NSError?)?.code, Int(ENOSPC), "F-07: Older failure A must not replace B's error")
        XCTAssertEqual(store.failedReportSaves[0].failureDraft.incident.id, bIncidentID, "F-07: Older failure A must not replace B's frozen incident")

        // (b) Overflow list: start older C (`C.md`, paused), start newer D (`D.md`, fails first),
        // push D into overflow with distinct snapshots, then let older C fail!
        store.notes = "Overflow target payload"
        let destC = isolation.rootDirectory.appendingPathComponent("C.md")
        let destD = isolation.rootDirectory.appendingPathComponent("D.md")
        let cEntered = DispatchSemaphore(value: 0)
        let releaseC = DispatchSemaphore(value: 0)
        defer { releaseC.signal() }

        var cDone = false
        var dDone = false
        store.saveReportAsync(to: destC, writer: { _, _ in
            cEntered.signal()
            _ = releaseC.wait(timeout: .now() + 5.0)
            throw errA
        }) { _ in cDone = true }
        XCTAssertEqual(cEntered.wait(timeout: .now() + 5.0), .success)

        store.saveReportAsync(to: destD, writer: { _, _ in
            throw errB
        }) { _ in dDone = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { dDone })
        let dRow = try XCTUnwrap(store.failedReportSaves.first(where: { $0.defaultFilename == "D.md" }))
        let dIncidentID = dRow.failureDraft.incident.id

        // Push D into `overflowFailedReportSaves` by generating distinct failing snapshots.
        for i in 0..<12 {
            store.notes = "Filler snapshot \(i)"
            let fillerDest = isolation.rootDirectory.appendingPathComponent("filler-\(i).md")
            var fDone = false
            store.saveReportAsync(to: fillerDest, writer: { _, _ in throw errA }) { _ in fDone = true }
            XCTAssertTrue(waitUntil(timeout: 5.0) { fDone })
        }
        XCTAssertTrue(
            store.overflowFailedReportSaves.contains(where: { $0.id == dRow.id }),
            "F-07 setup: D should now reside in overflowFailedReportSaves"
        )

        // Release older C: promoting D from overflow MUST keep D.md, ENOSPC, and D's incident!
        releaseC.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { cDone })
        let promoted = try XCTUnwrap(store.failedReportSaves.first(where: { $0.id == dRow.id }))
        XCTAssertEqual(promoted.defaultFilename, "D.md", "F-07 overflow: Older failure C must not replace D's filename")
        XCTAssertEqual((promoted.error as NSError?)?.code, Int(ENOSPC), "F-07 overflow: Older failure C must not replace D's error")
        XCTAssertEqual(promoted.failureDraft.incident.id, dIncidentID, "F-07 overflow: Older failure C must not replace D's incident")
    }

    // MARK: - F-08 (P2): Back and Forward commands before first render survive beginDocument() and replay

    @MainActor
    func testF08_BackAndForwardCommandsBeforeFirstRenderSurviveBeginDocumentAndReplay() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f08-nav", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        try "# A".write(to: docA, atomically: true, encoding: .utf8)
        try "# B".write(to: docB, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        // Bind BEFORE rendererReady (DOM not mounted yet, errorRegistry holds pre-render scope UUID).
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: false)

        var replayedDirections: [Int] = []
        coord.readingHistoryNavigatorForTesting = { replayedDirections.append($0) }

        let preRenderScope = coord.errorRegistry.scope.uuidString
        coord.triggerReadingNavigationForTesting(direction: -1)
        XCTAssertTrue(replayedDirections.isEmpty, "F-08: Back command before first render must queue")

        // First render runs beginDocument(), replacing the pre-render scope with a brand-new UUID!
        let firstMountedGen = coord.errorRegistry.beginDocument()
        XCTAssertNotEqual(firstMountedGen, preRenderScope)

        coord.triggerPendingReadingNavigationReplayForTesting(
            in: webView,
            for: docA,
            canonicalPath: docA.path,
            generation: firstMountedGen
        )
        XCTAssertEqual(replayedDirections, [-1], "F-08: Pre-render Back command must replay on first mounted generation")

        // Repeat for Forward (+1) on docB across a delayed renderer handshake with a fresh UUID!
        coord.transitionDocumentURLForTesting(to: docB, in: webView)
        coord.triggerReadingNavigationForTesting(direction: 1)
        XCTAssertEqual(replayedDirections, [-1])
        let secondMountedGen = coord.errorRegistry.beginDocument()
        coord.triggerPendingReadingNavigationReplayForTesting(
            in: webView,
            for: docB,
            canonicalPath: docB.path,
            generation: secondMountedGen
        )
        XCTAssertEqual(replayedDirections, [-1, 1], "F-08: Pre-render Forward command must replay on first mounted generation")

        // Switching files before first commit MUST still invalidate the queued command!
        coord.transitionDocumentURLForTesting(to: docA, in: webView)
        coord.triggerReadingNavigationForTesting(direction: -1)
        coord.transitionDocumentURLForTesting(to: docB, in: webView)
        let thirdGen = coord.errorRegistry.beginDocument()
        coord.triggerPendingReadingNavigationReplayForTesting(
            in: webView,
            for: docB,
            canonicalPath: docB.path,
            generation: thirdGen
        )
        XCTAssertEqual(replayedDirections, [-1, 1], "F-08: File switch before commit must drop queued command")
    }

    // MARK: - F-09 (P2): CLI PDF guidance matches remote, embedded, local, mixed, and legacy image failures

    func testF09_CLIExportGuidanceMatchesImageFailureCategories() {
        let remoteSummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .remote,
            languagePreference: "en"
        )
        XCTAssertTrue(remoteSummary.contains("remote images"), "F-09: Remote guidance missing: \(remoteSummary)")
        XCTAssertTrue(remoteSummary.contains("URLs or network connection"))

        let embeddedSummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .embedded,
            languagePreference: "en"
        )
        XCTAssertTrue(embeddedSummary.contains("embedded images"), "F-09: Embedded guidance missing: \(embeddedSummary)")
        XCTAssertTrue(embeddedSummary.contains("decoded for export"))

        let mixedSummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .mixed,
            languagePreference: "en"
        )
        XCTAssertTrue(mixedSummary.contains("Review the image sources"), "F-09: Mixed guidance missing: \(mixedSummary)")

        let localSummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .local,
            languagePreference: "en"
        )
        XCTAssertTrue(localSummary.contains("local images"), "F-09: Local guidance missing: \(localSummary)")
        XCTAssertTrue(localSummary.contains("referenced files exist"))

        // Legacy status-only response (`imageFailureCategory: nil`) falls back to general `.prepareExport`.
        let legacySummary = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: nil,
            languagePreference: "en"
        )
        XCTAssertTrue(legacySummary.contains("local images, diagrams, and formulas"))

        // Localized zh-Hans check for remote failure.
        let remoteZH = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .prepareExport,
            renderingBlocker: .images,
            imageFailureCategory: .remote,
            languagePreference: "zh-Hans"
        )
        XCTAssertTrue(remoteZH.contains("远程图片"), "F-09: zh-Hans remote guidance missing: \(remoteZH)")
    }

    // MARK: - F-10 (P2): Legacy schema-1 Quick Look ledger retires cleanly when a third party consistently owns all roles

    func testF10_LegacySchema1LedgerRetiresWhenThirdPartyOwnsAllRoles() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f10-ql", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func writeSchema1Ledger(named name: String) throws -> URL {
            let ledger: [String: Any] = [
                "schemaVersion": 1,
                "transactionID": UUID().uuidString,
                "transactionState": "active",
                "editorsRestored": false,
                "preEditors": ["net.daringfireball.markdown": "com.example.EditorA"],
                "wroteDisplayOrder": false,
                "displayOrderIntent": false,
                "wroteUserHasOrdered": false,
                "userHasOrderedIntent": false,
                "wrotePluginElection": false,
            ]
            let url = dir.appendingPathComponent(name)
            try JSONSerialization.data(withJSONObject: ledger).write(to: url)
            return url
        }

        // 1. All 3 roles + flat handler agree on third-party EditorB -> retire WITHOUT overwriting EditorB!
        let urlConsistent = try writeSchema1Ledger(named: "consistent-b.json")
        var writeCount = 0
        let consistentOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: urlConsistent,
            currentEditorProvider: { _ in "com.example.EditorB" },
            setEditorProvider: { _, _ in
                writeCount += 1
                return noErr
            },
            roleHandlersProvider: { _ in
                .init(all: "com.example.EditorB", viewer: "com.example.EditorB", editor: "com.example.EditorB")
            }
        )
        XCTAssertEqual(consistentOutcome, .reconciled, "F-10: Consistent third-party EditorB must retire schema-1 editor obligation")
        XCTAssertEqual(writeCount, 0, "F-10: Must NOT overwrite user's consistent EditorB assignment")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlConsistent.path), "F-10: Reconciled ledger must be retired so Repair Quick Look unblocks")

        // 2. Missing role (`viewer == nil`) stays conservative and does NOT retire!
        let urlMissingRole = try writeSchema1Ledger(named: "missing-role.json")
        let missingRoleOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: urlMissingRole,
            currentEditorProvider: { _ in "com.example.EditorB" },
            setEditorProvider: { _, _ in noErr },
            roleHandlersProvider: { _ in
                .init(all: "com.example.EditorB", viewer: nil, editor: "com.example.EditorB")
            }
        )
        XCTAssertEqual(missingRoleOutcome, .unresolved, "F-10: Missing role must remain conservative")
        XCTAssertTrue(FileManager.default.fileExists(atPath: urlMissingRole.path))

        // 3. Genuine live split (`viewer != editor`) stays conservative!
        let urlSplit = try writeSchema1Ledger(named: "split-roles.json")
        let splitOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: urlSplit,
            currentEditorProvider: { _ in "com.example.EditorB" },
            setEditorProvider: { _, _ in noErr },
            roleHandlersProvider: { _ in
                .init(all: "com.example.EditorB", viewer: "com.example.EditorB", editor: "com.example.EditorC")
            }
        )
        XCTAssertEqual(splitOutcome, .unresolved, "F-10: Split viewer/editor roles must remain conservative")

        // 4. FluxMarkdown still owns all roles -> restores prior EditorA!
        let urlSelf = try writeSchema1Ledger(named: "self-owned.json")
        var currentFlat = "com.xykong.Markdown"
        var restoredTo: String?
        let selfOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: urlSelf,
            currentEditorProvider: { _ in currentFlat },
            setEditorProvider: { _, target in
                restoredTo = target
                currentFlat = target
                return noErr
            },
            roleHandlersProvider: { _ in
                .init(all: currentFlat, viewer: currentFlat, editor: currentFlat)
            }
        )
        XCTAssertEqual(selfOutcome, .reconciled)
        XCTAssertEqual(restoredTo, "com.example.EditorA")
    }

    // MARK: - F-11 (P3): Version picker displays single-line owner notes excerpt for equal-size text-only drafts

    @MainActor
    func testF11_VersionPickerDisplaysOwnerNotesExcerptForEqualSizeTextOnlyDrafts() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f11-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let note1 = "Alpha crash on launch\nline two"
        let note2 = "Bravo crash on export\nline two"
        XCTAssertEqual(note1.utf8.count, note2.utf8.count)

        let state1 = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "", originalURL: nil, provenance: "empty-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: note1,
            textEditRevision: 2
        )
        let state2 = FeedbackMaterialWindow.PreservedMaterialState(
            sampleSlot: .init(text: "", originalURL: nil, provenance: "empty-sample", displayName: "sample.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: false,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 0,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: note2,
            textEditRevision: 3
        )
        try writeSpill(state1, to: spillDir.appendingPathComponent("\(incidentID.uuidString).json"))
        try writeSpill(state2, to: spillDir.appendingPathComponent("\(incidentID.uuidString).new-draft.json"))

        let draft = IncidentDraft(
            ErrorIncident.restoredGeneralDraft(
                id: incidentID,
                environment: DiagnosticEnvironment.current(languagePreference: "en")
            )
        )
        let win = FeedbackMaterialWindow(draft)
        openedMaterialWindows.append(win)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        _ = win.window
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        var capturedChoices: [FeedbackMaterialWindow.SpillRestoreVersionChoice] = []
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            capturedChoices = choices
            return 0
        }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && capturedChoices.count == 2 })

        let previews = capturedChoices.map(\.preview)
        XCTAssertTrue(previews.contains { $0.contains("Alpha crash on launch line two") }, "F-11: Missing owner notes excerpt 1 in \(previews)")
        XCTAssertTrue(previews.contains { $0.contains("Bravo crash on export line two") }, "F-11: Missing owner notes excerpt 2 in \(previews)")
        XCTAssertTrue(previews.allSatisfy { !$0.contains(".json") && !$0.contains("\n") }, "F-11: Text-only picker titles should be single-line notes excerpts, not internal filenames: \(previews)")
    }

    // MARK: - F-12 (P3): Confirmed notification authorization clears prior notification-settings launch failure

    @MainActor
    func testF12_ConfirmedNotificationAuthorizationClearsPriorNotificationSettingsFailure() throws {
        let file = isolation.rootDirectory.appendingPathComponent("f12-followup.json")
        let controller = FeedbackFollowUpController(
            file: file,
            openURL: { _ in false },
            defaults: isolation.defaults
        )

        // 1. Deny permission -> marks `notificationsDenied = true`.
        controller.notificationAuthorizer = { (cb: @escaping (Bool, Error?) -> Void) in cb(false, nil) }
        controller.askNotifications()
        XCTAssertTrue(waitUntil { controller.notificationsDenied })

        // 2. Fail opening Notification Settings -> records `.notificationSettings` failure & status.
        controller.openNotificationSettings()
        XCTAssertNotNil(controller.scopedFailures[.notificationSettings], "F-12 setup: Failed settings launch must record .notificationSettings failure")

        // 3. Seed an independent failure (`.notificationDelivery` or `.manualLink`) that must survive!
        let unrelatedID = UUID()
        controller.link("not-a-valid-github-url", incident: unrelatedID)
        XCTAssertNotNil(controller.scopedFailures[.manualLink(unrelatedID)])

        // 4. User grants permission in System Settings and retries Enable System Notifications…
        controller.notificationAuthorizer = { (cb: @escaping (Bool, Error?) -> Void) in cb(true, nil) }
        controller.askNotifications()
        XCTAssertTrue(waitUntil { !controller.notificationsDenied })

        XCTAssertNil(controller.scopedFailures[.notificationSettings], "F-12: Confirmed authorization must clear stale .notificationSettings warning")
        XCTAssertNil(controller.scopedFailures[.notificationAuthorization])
        XCTAssertNotNil(controller.scopedFailures[.manualLink(unrelatedID)], "F-12: Independent failures must remain intact")
    }
}
