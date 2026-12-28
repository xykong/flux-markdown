import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

/// Regression tests for ALL 20 remaining Round 18 Host App & CLI findings
/// (`H18-01..H18-08`, `H18-11..H18-22`; `H18-09` & `H18-10` are covered in `Round18SharedAndQuickLookTests`).
final class Round18HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round18-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        resetAllStaticHooks()
    }

    override func tearDown() {
        resetAllStaticHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        if let priorLedgerEnv {
            setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
        } else {
            unsetenv("FLUX_QL_CHANGE_LEDGER")
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllStaticHooks() {
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.zipInputLimitForTesting = nil
        FeedbackMaterialWindow.resourceBudgetProbeTimeoutForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.resourceBudgetProbeForTesting = nil
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
        FeedbackMaterialWindow.oversizedCloseAlertPresenterForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = nil
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
        FeedbackMaterialWindow.choosePlainTextSlotForTesting = nil
        FeedbackMaterialWindow.presentPlainTextChooserAlertForTesting = nil
        FeedbackMaterialWindow.accessibilityNotificationObserverForTesting = nil
        PDFPrintOperationRunner.removeStagingItemForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsMaterialSpillFlushOverrideForTesting = nil
        AppDelegate.terminationMaterialSpillFlusherForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 4.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func waitUntilAsync(timeout: TimeInterval = 4.0, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func makeFakeApp(in dir: URL, name: String = "FluxMarkdown.app") throws -> (app: URL, ext: URL) {
        let app = dir.appendingPathComponent(name, isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return (app, ext)
    }

    private func writeSpillJSON(
        filename: String,
        sampleText: String,
        activeSnapshotID: UUID = UUID(),
        includeDiagnostics: Bool = true,
        diagnosticsEditRevision: UInt64 = 0,
        explicitDiagnosticsChoice: Bool = false
    ) throws -> URL {
        let dir = try XCTUnwrap(FeedbackMaterialWindow.spillDirectoryForTesting)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "stateVersion": UUID().uuidString,
            "activeSnapshotID": activeSnapshotID.uuidString,
            "sampleSlot": [
                "text": sampleText,
                "provenance": "user-edited-sample",
                "displayName": "sample.md",
                "resources": [],
            ],
            "activeModeIndex": 0,
            "includeDiagnostics": includeDiagnostics,
            "diagnosticsEditRevision": diagnosticsEditRevision,
            "diagnosticsContentRevision": 0,
            "explicitDiagnosticsChoice": explicitDiagnosticsChoice,
            "notes": "",
            "textEditRevision": 0,
            "additionalAlternates": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let file = dir.appendingPathComponent(filename)
        try data.write(to: file, options: .atomic)
        return file
    }

    // MARK: - H18-01: Discard failure & retry are strictly bound to owner incident ID

    @MainActor
    func testH18_01_DiscardRetryTargetsOwnerOnlyAndNeverDeletesRestoredDraft() async throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h18-01-followup.json")
        let followUp = FeedbackFollowUpController(file: followUpFile, openURL: { _ in false }, defaults: isolation.defaults)
        followUp.enable(true)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        // Create and archive draft B with materials and tracking entry.
        store.notes = "Draft B precious notes"
        let idB = store.trackingIncident.id
        followUp.register(store.trackingIncident)
        let winB = FeedbackMaterialWindow(store.makeMaterialDraft())
        let winBReady = await waitUntilAsync { winB.hasCompletedInitialSpillProbeForTesting }
        XCTAssertTrue(winBReady)
        winB.setSourceTextForTesting("Draft B local material")
        winB.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: winB.window))
        XCTAssertTrue(FeedbackMaterialWindow.hasUserEditedMaterials(for: idB))

        // Start draft A with spill file whose removal fails.
        store.startNewReport(preserveCurrent: true)
        store.notes = "Draft A notes"
        let idA = store.trackingIncident.id
        _ = try writeSpillJSON(filename: "\(idA.uuidString).json", sampleText: "Draft A spill")

        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            if url.lastPathComponent.hasPrefix(idA.uuidString) {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            try FileManager.default.removeItem(at: url)
        }

        let discardADone = expectation(description: "discard A failed")
        var discardAResult: Bool?
        store.discardCurrentDraft(followUp: followUp) { ok in
            discardAResult = ok
            discardADone.fulfill()
        }
        await fulfillment(of: [discardADone], timeout: 4.0)
        XCTAssertEqual(discardAResult, false)
        XCTAssertNotNil(store.discardMaterialsFailure)
        XCTAssertEqual(store.activeDiscardMaterialsFailureOwnerID, idA)

        // Restore B: A's failure MUST be hidden while B is active.
        XCTAssertTrue(store.restorePreviousDraft(idB))
        XCTAssertEqual(store.trackingIncident.id, idB)
        XCTAssertNil(store.discardMaterialsFailure, "Switching to B must hide A's discard failure")

        // Allow removal now and invoke stale retry bound to A.
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        let staleRetryDone = expectation(description: "stale retry refused")
        var staleRetryResult: Bool?
        store.retryDiscardMaterialsFailure(expectedOwnerID: idA, followUp: followUp) { ok in
            staleRetryResult = ok
            staleRetryDone.fulfill()
        }
        await fulfillment(of: [staleRetryDone], timeout: 3.0)
        XCTAssertEqual(staleRetryResult, false, "Stale retry for A must be refused when B is active")
        XCTAssertEqual(store.trackingIncident.id, idB)
        XCTAssertEqual(store.notes, "Draft B precious notes")
        XCTAssertTrue(FeedbackMaterialWindow.hasUserEditedMaterials(for: idB), "B's local materials must survive")
        XCTAssertTrue(followUp.state.reports.contains(where: { $0.incident == idB }), "B's tracking entry must survive")
    }

    // MARK: - H18-02: Archive rotation tracks true age & never evicts newer draft on slow save

    @MainActor
    func testH18_02_ArchiveRotationUsesTrueAgeAndDoesNotEvictNewerDraftDuringSlowSave() async throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var archivedIDs: [UUID] = []
        for idx in 1...10 {
            store.notes = "Archived Draft #\(idx)"
            archivedIDs.append(store.trackingIncident.id)
            store.startNewReport(preserveCurrent: true)
        }
        // Current active draft is C (#11).
        store.notes = "Active Draft C"
        let idC = store.trackingIncident.id
        let oldestA = archivedIDs[0]
        let draftB = archivedIDs[9]

        XCTAssertEqual(store.oldestEvictableDraftIfStartingNewReport?.id, oldestA)

        let writeStarted = expectation(description: "slow oldest write entered")
        let releaseWrite = DispatchSemaphore(value: 0)
        defer { releaseWrite.signal() }
        let saveDest = isolation.rootDirectory.appendingPathComponent("oldest-a.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in saveDest }
        store.archivedDraftWriterForTesting = { content, dest in
            writeStarted.fulfill()
            _ = releaseWrite.wait(timeout: .now() + 5)
            try content.write(to: dest, atomically: true, encoding: .utf8)
        }

        let evictionDone = expectation(description: "eviction write finished")
        var startedNewReport: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { started in
            startedNewReport = started
            evictionDone.fulfill()
        }
        await fulfillment(of: [writeStarted], timeout: 3.0)

        // While A is writing slowly, user restores B (which appends C to tail of previousDrafts).
        XCTAssertTrue(store.restorePreviousDraft(draftB))
        XCTAssertEqual(store.trackingIncident.id, draftB)
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == idC }))

        // Finish writing A: A may be retired, but B stays active and C MUST NOT be evicted!
        releaseWrite.signal()
        await fulfillment(of: [evictionDone], timeout: 4.0)
        XCTAssertEqual(startedNewReport, false, "Superseded eviction must not reset user's restored draft B")
        XCTAssertEqual(store.trackingIncident.id, draftB)
        XCTAssertEqual(store.notes, "Archived Draft #10")
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == idC }), "Newer draft C must survive")
        XCTAssertFalse(store.previousDrafts.contains(where: { $0.id == oldestA }), "Saved oldest draft A should be removed")

        let written = try String(contentsOf: saveDest, encoding: .utf8)
        XCTAssertTrue(written.contains("Archived Draft #1"))
    }

    // MARK: - H18-03: Saving oldest draft preserves unique reproduction fragment and respects excluded diagnostics

    @MainActor
    func testH18_03_SavingOldestDraftIncludesReproductionSampleAndRespectsExcludedDiagnostics() async throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        _ = store.applyGeneratedDiagnostics("SECRET_DIAGNOSTICS_SHOULD_BE_EXCLUDED")
        store.includeDiagnostics = false
        // Empty notes; unique reproduction fragment is the sole edit!
        let oldestID = store.trackingIncident.id
        let win = FeedbackMaterialWindow(store.makeMaterialDraft())
        let winReady = await waitUntilAsync { win.hasCompletedInitialSpillProbeForTesting }
        XCTAssertTrue(winReady)
        win.setSourceTextForTesting("UNIQUE_REPRO_FRAGMENT_H18_03")
        win.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win.window))
        XCTAssertTrue(store.hasUnsavedEditableContent)

        // Archive oldest (with fragment) plus 9 more drafts to reach the 10-draft cap.
        store.startNewReport(preserveCurrent: true)
        for idx in 2...10 {
            store.notes = "Filler draft \(idx)"
            store.startNewReport(preserveCurrent: true)
        }
        store.notes = "Active 11th draft"
        XCTAssertEqual(store.oldestEvictableDraftIfStartingNewReport?.id, oldestID)

        let saveDest = isolation.rootDirectory.appendingPathComponent("oldest-with-materials.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in saveDest }

        let done = expectation(description: "saved oldest with reproduction sample")
        var ok = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { started in
            ok = started
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 4.0)
        XCTAssertTrue(ok)

        let exported = try String(contentsOf: saveDest, encoding: .utf8)
        XCTAssertTrue(exported.contains("UNIQUE_REPRO_FRAGMENT_H18_03"), "Exported oldest draft must include its reproduction sample")
        XCTAssertFalse(exported.contains("SECRET_DIAGNOSTICS_SHOULD_BE_EXCLUDED"), "Excluded diagnostics must remain omitted")
    }

    // MARK: - H18-04: Closing immediately during Keep Both preserves both merged versions

    @MainActor
    func testH18_04_ClosingDuringSmallKeepBothPreservesBothMergedVersions() throws {
        let incident = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let id = incident.id
        let oldSample = "OLD_EVICTED_SAMPLE_H18_04"
        let newSample = "NEW_EDITED_SAMPLE_H18_04"
        _ = try writeSpillJSON(filename: "\(id.uuidString).json", sampleText: oldSample)

        let readEntered = expectation(description: "initial read entered")
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        let removeEntered = expectation(description: "disk removal entered")
        let releaseRemove = DispatchSemaphore(value: 0)
        defer { releaseRemove.signal() }

        var blockedReadOnce = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if !blockedReadOnce {
                blockedReadOnce = true
                readEntered.fulfill()
                _ = releaseRead.wait(timeout: .now() + 5)
            }
            return try Data(contentsOf: url)
        }
        let removeLock = NSLock()
        var removeFulfilled = false
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            removeLock.lock()
            let first = !removeFulfilled
            removeFulfilled = true
            removeLock.unlock()
            if first {
                removeEntered.fulfill()
                _ = releaseRemove.wait(timeout: .now() + 5)
            }
            try? FileManager.default.removeItem(at: url)
        }

        let draft = IncidentDraft(incident)
        let win1 = FeedbackMaterialWindow(draft)
        wait(for: [readEntered], timeout: 3.0)
        win1.setSourceTextForTesting(newSample)
        releaseRead.signal()
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting && win1.hasSpillConflictForTesting })

        // Trigger Keep Both (fits 24 MiB RAM budget) and CLOSE IMMEDIATELY while disk remover is still blocked!
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win1.clickRetrySpillRestoreForTesting()
        wait(for: [removeEntered], timeout: 3.0)
        win1.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win1.window))
        releaseRemove.signal()

        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        let win2 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting })
        var seen: Set<String> = [win2.editorTextForTesting]
        win2.switchToAlternateSnapshotForTesting()
        seen.insert(win2.editorTextForTesting)
        XCTAssertTrue(seen.contains(oldSample), "Old evicted version must survive immediate close during Keep Both")
        XCTAssertTrue(seen.contains(newSample), "New edited version must survive immediate close during Keep Both")
        win2.window?.close()
    }

    // MARK: - H18-05: Use Restored Copy with 3 distinct versions offers choice & retains unchosen versions

    @MainActor
    func testH18_05_UseRestoredCopyWithThreeDistinctVersionsRetainsUnchosenProtectedFiles() throws {
        let incident = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let id = incident.id
        let v1 = "VERSION_ONE_PRIMARY_H18_05"
        let v2 = "VERSION_TWO_SECONDARY_H18_05"
        let v3 = "VERSION_THREE_VERSIONED_H18_05"
        let url1 = try writeSpillJSON(filename: "\(id.uuidString).json", sampleText: v1)
        let url2 = try writeSpillJSON(filename: "\(id.uuidString).new-draft.json", sampleText: v2)
        let url3 = try writeSpillJSON(filename: "\(id.uuidString).draft-\(UUID().uuidString).json", sampleText: v3)

        let draft = IncidentDraft(incident)
        let win = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasSpillConflictForTesting })

        var offeredCount = 0
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            offeredCount = choices.count
            return choices.firstIndex(where: { $0.sampleText == v2 })
        }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && win.editorTextForTesting == v2 })

        XCTAssertEqual(offeredCount, 3, "All 3 distinct versions must be offered for selection")
        XCTAssertEqual(win.editorTextForTesting, v2)
        // H24-04: Chosen restored draft retains its durable disk backing until superseded or explicitly discarded.
        XCTAssertEqual(win.adoptedBackingFilenameForTesting, url2.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url2.path), "Chosen version 2 must retain its durable disk backing")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url1.path), "Unchosen version 1 must remain on disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url3.path), "Unchosen version 3 must remain on disk")
        XCTAssertTrue(win.hasSpillConflictForTesting, "Remaining unchosen versions must stay surfaced for resolution")
        win.window?.close()
    }

    // MARK: - H18-06: Mid-write diagnostic opt-out during slow Keep Both is never reversed

    @MainActor
    func testH18_06_KeepBothDoesNotReverseNewerDiagnosticOptOut() throws {
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let incident = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let id = incident.id
        let textA = String(repeating: "A", count: 200)
        let textB = String(repeating: "B", count: 200)
        _ = try writeSpillJSON(filename: "\(id.uuidString).json", sampleText: textA, includeDiagnostics: true, diagnosticsEditRevision: 1)
        _ = try writeSpillJSON(filename: "\(id.uuidString).new-draft.json", sampleText: textB, includeDiagnostics: true, diagnosticsEditRevision: 2)

        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = true
        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasSpillConflictForTesting })

        let writeEntered = expectation(description: "slow combined write entered")
        let releaseWrite = DispatchSemaphore(value: 0)
        defer { releaseWrite.signal() }
        let writeLock = NSLock()
        var writeFulfilled = false
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            writeLock.lock()
            let first = !writeFulfilled
            writeFulfilled = true
            writeLock.unlock()
            if first {
                writeEntered.fulfill()
                _ = releaseWrite.wait(timeout: .now() + 5)
            }
            try data.write(to: url, options: .atomic)
        }

        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        wait(for: [writeEntered], timeout: 3.0)

        // While Keep Both write is in flight, user explicitly opts OUT of diagnostics!
        draft.includeDiagnostics = false
        draft.explicitDiagnosticsChoice = true
        draft.diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: id) + 100
        FeedbackMaterialWindow.syncLiveParentDraftIfOpen(draft)
        XCTAssertFalse(draft.includeDiagnostics)

        releaseWrite.signal()
        XCTAssertTrue(waitUntil { !win.isSpillSaveInFlightForTesting && !win.hasSpillConflictForTesting })
        XCTAssertFalse(draft.includeDiagnostics, "Keep Both completion must NEVER reverse newer diagnostics opt-out")
        XCTAssertFalse(win.draft.includeDiagnostics, "Keep Both completion must NEVER reverse newer diagnostics opt-out on the live materials window")
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures, "Stale disk write after mid-write toggle must remain marked dirty")
        win.window?.close()
    }

    // MARK: - H18-07: Successful later spill for B never hides earlier unsaved dirty revision for A on quit

    @MainActor
    func testH18_07_LaterSuccessfulSpillBDoesNotHideEarlierDirtyRevisionAOnQuit() throws {
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        let incidentA = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let idA = incidentA.id
        let draftA = IncidentDraft(incidentA)
        let winA = FeedbackMaterialWindow(draftA)
        XCTAssertTrue(waitUntil { winA.hasCompletedInitialSpillProbeForTesting })
        winA.setSourceTextForTesting(String(repeating: "A", count: 240))

        let writeAEntered = expectation(description: "spill A entered")
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }
        var blockedA = false
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            if url.lastPathComponent.hasPrefix(idA.uuidString) && !blockedA {
                blockedA = true
                writeAEntered.fulfill()
                _ = releaseA.wait(timeout: .now() + 5)
            }
            try data.write(to: url, options: .atomic)
        }

        // Start close spill for A, then edit A mid-write so A stays dirty/unsaved!
        XCTAssertFalse(winA.windowShouldClose(winA.window!))
        wait(for: [writeAEntered], timeout: 3.0)
        winA.setSourceTextForTesting(String(repeating: "A", count: 245) + "-NEWER-EDIT")
        releaseA.signal()
        XCTAssertTrue(waitUntil { !winA.isSpillSaveInFlightForTesting })
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures)

        // Now spill a separate incident B cleanly to completion.
        let incidentB = ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:])
        let idB = incidentB.id
        let draftB = IncidentDraft(incidentB)
        let winB = FeedbackMaterialWindow(draftB)
        XCTAssertTrue(waitUntil { winB.hasCompletedInitialSpillProbeForTesting })
        winB.setSourceTextForTesting(String(repeating: "B", count: 240))

        let writeBEntered = expectation(description: "spill B entered")
        let releaseB = DispatchSemaphore(value: 0)
        defer { releaseB.signal() }
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            if url.lastPathComponent.hasPrefix(idB.uuidString) {
                writeBEntered.fulfill()
                _ = releaseB.wait(timeout: .now() + 5)
            }
            try data.write(to: url, options: .atomic)
        }
        XCTAssertFalse(winB.windowShouldClose(winB.window!))
        wait(for: [writeBEntered], timeout: 3.0)

        // Capture termination batch while B is active, let B succeed, and verify quit STILL sees failure for A!
        let batchID = FeedbackMaterialWindow.capturePendingSpillSaveBatchID()
        XCTAssertNotNil(batchID)
        let quitWaitDone = expectation(description: "quit spill wait settled")
        var quitAllowed: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 2.0) { ok in
            quitAllowed = ok
            quitWaitDone.fulfill()
        }
        releaseB.signal()
        wait(for: [quitWaitDone], timeout: 3.0)
        XCTAssertEqual(quitAllowed, false, "B succeeding must NOT hide A's earlier unresolved dirty revision on quit")
        winA.window?.close()
    }

    // MARK: - H18-08: Interrupted Quick Look repair with explicit self snapshot converges identically to uninterrupted repair

    func testH18_08_InterruptedQuickLookRepairDoesNotRestoreTemporaryFallbackOverExplicitSelf() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h18-08-ledger.json")
        let selfApp = "com.xykong.Markdown"
        let tempFallback = "com.apple.TextEdit"
        let uti = "net.daringfireball.markdown"

        // 1. Uninterrupted repair with explicit self snapshot during upgrade gap (live roles temporarily F).
        var uninterruptedRoles: [String: QuickLookRegistration.EditorRoleHandlers] = [
            uti: QuickLookRegistration.EditorRoleHandlers(all: tempFallback, viewer: tempFallback, editor: tempFallback),
        ]
        _ = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: [uti: selfApp],
            captureEditors: { uninterruptedRoles.compactMapValues(\.all) },
            currentEditorProvider: { uninterruptedRoles[$0]?.all },
            setEditorProvider: { type, bundle in
                uninterruptedRoles[type] = QuickLookRegistration.EditorRoleHandlers(all: bundle, viewer: bundle, editor: bundle)
                return noErr
            },
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { path, _ in
                if path.hasSuffix("lsregister") {
                    uninterruptedRoles[uti] = QuickLookRegistration.EditorRoleHandlers(all: selfApp, viewer: selfApp, editor: selfApp)
                    return RegistrationCommandResult(status: 0, output: "")
                }
                if path.hasSuffix("pluginkit") {
                    return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0) \(ext.path)")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { uninterruptedRoles[$0] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { type, role, bundle in
                var cur = uninterruptedRoles[type] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
                switch role {
                case .all: cur = QuickLookRegistration.EditorRoleHandlers(all: bundle, viewer: bundle, editor: bundle)
                case .viewer: cur = QuickLookRegistration.EditorRoleHandlers(all: cur.all, viewer: bundle, editor: cur.editor)
                case .editor: cur = QuickLookRegistration.EditorRoleHandlers(all: cur.all, viewer: cur.viewer, editor: bundle)
                default: break
                }
                uninterruptedRoles[type] = cur
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertEqual(uninterruptedRoles[uti]?.all, selfApp)
        XCTAssertEqual(uninterruptedRoles[uti]?.viewer, selfApp)
        XCTAssertEqual(uninterruptedRoles[uti]?.editor, selfApp)

        // 2. Capture the default app-owned ledger written BEFORE lsregister, simulate crash after
        //    lsregister sets roles to selfApp, and run startup ledger recovery!
        var crashedRoles: [String: QuickLookRegistration.EditorRoleHandlers] = [
            uti: QuickLookRegistration.EditorRoleHandlers(all: tempFallback, viewer: tempFallback, editor: tempFallback),
        ]
        var capturedPreLedgerData: Data?
        _ = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: [uti: selfApp],
            captureEditors: { crashedRoles.compactMapValues(\.all) },
            currentEditorProvider: { crashedRoles[$0]?.all },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { path, _ in
                if path.hasSuffix("codesign") {
                    return RegistrationCommandResult(status: 0, output: "")
                }
                if path.hasSuffix("lsregister") {
                    capturedPreLedgerData = try? Data(contentsOf: ledgerURL)
                    crashedRoles[uti] = QuickLookRegistration.EditorRoleHandlers(all: selfApp, viewer: selfApp, editor: selfApp)
                    return RegistrationCommandResult(status: 0, output: "")
                }
                return RegistrationCommandResult(status: 1, output: "simulated-crash")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { crashedRoles[$0] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { _, _, _ in noErr },
            ledgerURL: ledgerURL
        )
        let preLedger = try XCTUnwrap(capturedPreLedgerData, "Default repair ledger must be written before lsregister")
        try preLedger.write(to: ledgerURL, options: .atomic)

        crashedRoles[uti] = QuickLookRegistration.EditorRoleHandlers(all: selfApp, viewer: selfApp, editor: selfApp)
        let recovered = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            currentEditorProvider: { crashedRoles[$0]?.all },
            setEditorProvider: { type, bundle in
                crashedRoles[type] = QuickLookRegistration.EditorRoleHandlers(all: bundle, viewer: bundle, editor: bundle)
                return noErr
            },
            roleHandlersProvider: { crashedRoles[$0] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { type, role, bundle in
                var cur = crashedRoles[type] ?? QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
                switch role {
                case .all: cur = QuickLookRegistration.EditorRoleHandlers(all: bundle, viewer: bundle, editor: bundle)
                case .viewer: cur = QuickLookRegistration.EditorRoleHandlers(all: cur.all, viewer: bundle, editor: cur.editor)
                case .editor: cur = QuickLookRegistration.EditorRoleHandlers(all: cur.all, viewer: cur.viewer, editor: bundle)
                default: break
                }
                crashedRoles[type] = cur
                return noErr
            }
        )
        XCTAssertTrue(recovered)
        XCTAssertEqual(crashedRoles[uti]?.all, selfApp, "Crash recovery must keep self handler, not reinstate temporary fallback F")
        XCTAssertEqual(crashedRoles[uti]?.viewer, selfApp)
        XCTAssertEqual(crashedRoles[uti]?.editor, selfApp)
    }

    // MARK: - H18-11: Missing attachment metadata warns that remote deletion is unconfirmed across rescans

    @MainActor
    func testH18_11_MissingAttachmentMetadataRetainsUnconfirmedRemoteDeletionWarningAcrossRescans() throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h18-11-followup.json")
        let controller = FeedbackFollowUpController(file: followUpFile, openURL: { _ in false }, defaults: isolation.defaults)
        let incident = ErrorIncident(kind: .general, source: .app, phase: .failed, environment: [:])
        var job = FeedbackAttachmentJob(
            incident: incident,
            notes: "test",
            includeDiagnostics: false,
            document: "# sample",
            displayName: "sample.md",
            fingerprint: "fp-h18-11",
            key: "job-key-h18-11",
            receipt: FeedbackAttachmentReceipt(
                id: "att-1",
                url: nil,
                size: 128,
                sha256: "sha-h18-11",
                delete_token: "tok-1",
                expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
                visibility: "private"
            ),
            sharePublic: false
        )
        job.uploadState = .uploaded
        // No local folder exists -> `revoke` returns `.notFound` with zero server calls!
        controller.deleteAttachmentJob(job)

        let expectedWarning = ErrorFeedback.text("Local attachment record was already missing. Remote upload status could not be confirmed.")
        XCTAssertTrue(waitUntil {
            controller.orderedBannerFailures.contains(where: { $0.message == expectedWarning })
        }, "Missing local metadata during delete must surface unconfirmed remote status warning")
        XCTAssertNotEqual(controller.status, ErrorFeedback.text("Local attachment draft discarded."))

        let scanDone = expectation(description: "rescan complete")
        controller.reloadAttachmentJobs { scanDone.fulfill() }
        wait(for: [scanDone], timeout: 3.0)
        XCTAssertTrue(
            controller.orderedBannerFailures.contains(where: { $0.message == expectedWarning }),
            "Unconfirmed remote deletion warning must survive attachment rescans"
        )
    }

    // MARK: - H18-12: Rate-limit GitHub Issues fallback renders visible link, Copy Link, pasteboard failure, and browser incident

    @MainActor
    func testH18_12_RateLimitGitHubIssuesListFallbackExposesLinkCopyFailureAndBrowserIncident() throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h18-12-followup.json")
        var openAttempts = 0
        var shouldOpenSucceed = false
        let controller = FeedbackFollowUpController(file: followUpFile, openURL: { _ in
            openAttempts += 1
            return shouldOpenSucceed
        }, defaults: isolation.defaults)
        let rateLimitFailure = FollowUpFailure(
            key: .replySync,
            incident: ErrorFeedback.capture(.general, reason: .operationFailed, stage: "follow-up-sync"),
            messageKey: "GitHub rate limit reached. Checking will resume after %@.",
            messageArgs: ["15:00"],
            recoveryTitle: "Open GitHub Issues",
            primaryAction: .openGitHubIssuesPage
        )
        controller.performBannerPrimaryAction(for: rateLimitFailure)
        XCTAssertEqual(openAttempts, 1)
        XCTAssertEqual(controller.failedCopyLinks[FeedbackFollowUpController.githubIssuesListLinkKey], FeedbackFollowUpController.githubIssuesListURL)
        let browserBanner = controller.orderedBannerFailures.first(where: { $0.key == FollowUpOperationKey.githubIssuesListOpen })
        XCTAssertNotNil(browserBanner, "Failed GitHub Issues list launch must surface a dedicated frozen browser banner")
        XCTAssertEqual(browserBanner?.incident.kind, FailureKind.browser)

        XCTAssertFalse(controller.copyReplyLink(
            FeedbackFollowUpController.githubIssuesListURL,
            forItemID: FeedbackFollowUpController.githubIssuesListLinkKey,
            writer: { _ in false }
        ))
        XCTAssertNotNil(controller.scopedFailures[FollowUpOperationKey.copyLink(FeedbackFollowUpController.githubIssuesListLinkKey)])

        // Successful retry clears both the failed link and the browser banner.
        shouldOpenSucceed = true
        controller.performBannerPrimaryAction(for: browserBanner!)
        XCTAssertNil(controller.failedCopyLinks[FeedbackFollowUpController.githubIssuesListLinkKey])
        XCTAssertNil(controller.scopedFailures[FollowUpOperationKey.githubIssuesListOpen])
        XCTAssertNil(controller.scopedFailures[FollowUpOperationKey.copyLink(FeedbackFollowUpController.githubIssuesListLinkKey)])
    }

    // MARK: - H18-13: Native read and image/SVG analysis deadlines prevent wedging reloads and exports

    @MainActor
    func testH18_13_SlowNativeAnalysisAndDiskReadRespectDeadlinesAndIgnoreLateResults() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h18-13.md")
        try "# Initial Committed Content\n".write(to: docURL, atomically: true, encoding: .utf8)

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Initial Committed Content\n",
            fileURL: docURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )

        // Part 1: Stall native image/SVG analysis past the render deadline.
        coordinator.renderTimeoutForTesting = 0.08
        let analysisEntered = expectation(description: "analysis entered")
        let releaseAnalysis = DispatchSemaphore(value: 0)
        defer { releaseAnalysis.signal() }
        var renderJSCalls = 0
        coordinator.renderJavaScriptEvaluatorForTesting = { _, cb in
            renderJSCalls += 1
            cb(.success(["status": "completed"]))
        }
        coordinator.renderAnalysisProviderForTesting = { _, _, _, _ in
            analysisEntered.fulfill()
            _ = releaseAnalysis.wait(timeout: .now() + 5)
            return nil
        }

        coordinator.render(
            webView: webView,
            content: "# Stalled Analysis Content\n![](slow.svg)",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        wait(for: [analysisEntered], timeout: 2.0)

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .renderer })
        }, "Slow native analysis must time out with a contextual renderer notice")
        XCTAssertEqual(coordinator.lastCommittedContentForTesting?.content, "# Initial Committed Content\n")

        releaseAnalysis.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(renderJSCalls, 0, "Late timed-out analysis must never invoke JS render")
        XCTAssertEqual(coordinator.lastCommittedContentForTesting?.content, "# Initial Committed Content\n")

        // Part 2: Stall native disk read past diskReadTimeoutForTesting.
        coordinator.renderAnalysisProviderForTesting = nil
        coordinator.diskReadTimeoutForTesting = 0.08
        let readEntered = expectation(description: "disk read entered")
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        coordinator.fileReadProviderForTesting = { _ in
            readEntered.fulfill()
            _ = releaseRead.wait(timeout: .now() + 5)
            return ("# Late Stale Disk Content\n", nil, false, false, nil)
        }
        let reloadSettled = expectation(description: "stalled reload settled false")
        var reloadOutcome: Bool?
        coordinator.triggerReloadFromDiskForTesting(url: docURL, force: true) { ok in
            reloadOutcome = ok
            reloadSettled.fulfill()
        }
        wait(for: [readEntered, reloadSettled], timeout: 2.0)
        XCTAssertEqual(reloadOutcome, false, "Stalled native disk read must time out and settle reload completion")
        XCTAssertTrue(webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload }))

        releaseRead.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(renderJSCalls, 0, "Late timed-out disk read must never trigger a render")
        XCTAssertEqual(coordinator.lastCommittedContentForTesting?.content, "# Initial Committed Content\n")
    }

    // MARK: - H18-14: Report save failures retain frozen snapshot across draft switches and copy exact bytes

    @MainActor
    func testH18_14_FailedReportSaveRetainsFrozenSnapshotAcrossDraftSwitchAndCopiesExactBytes() async throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Draft A exact content H18-14"
        let idA = store.trackingIncident.id
        let expectedSnapshotA = store.fullReport

        let writeEntered = expectation(description: "save A entered")
        let releaseWrite = DispatchSemaphore(value: 0)
        defer { releaseWrite.signal() }
        let failDest = isolation.rootDirectory.appendingPathComponent("fail-a.md")
        let saveDone = expectation(description: "save A failed")
        store.saveReportAsyncDetailed(
            to: failDest,
            writer: { _, _ in
                writeEntered.fulfill()
                _ = releaseWrite.wait(timeout: .now() + 5)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
            },
            completion: { ok, _ in
                XCTAssertFalse(ok)
                saveDone.fulfill()
            }
        )
        await fulfillment(of: [writeEntered], timeout: 3.0)

        store.startNewReport(preserveCurrent: true)
        store.notes = "Draft B active content"
        let okDestB = isolation.rootDirectory.appendingPathComponent("ok-b.md")
        let saveBDone = expectation(description: "save B succeeded")
        store.saveReportAsync(to: okDestB) { ok in
            XCTAssertTrue(ok)
            saveBDone.fulfill()
        }
        await fulfillment(of: [saveBDone], timeout: 3.0)
        XCTAssertEqual(store.statusKey, "Report saved.")

        releaseWrite.signal()
        await fulfillment(of: [saveDone], timeout: 3.0)
        XCTAssertEqual(store.statusKey, "Report saved.", "Earlier failed save for A must not overwrite B's newer success status")
        let failedEntry = try XCTUnwrap(store.failedReportSaves.first(where: { $0.originIncidentID == idA }))
        XCTAssertEqual(failedEntry.snapshot, expectedSnapshotA)

        var copiedText: String?
        XCTAssertTrue(store.copyFailedReportSnapshot(failedEntry.id, using: { text in
            copiedText = text
            return true
        }))
        XCTAssertEqual(copiedText, expectedSnapshotA)

        let retryDest = isolation.rootDirectory.appendingPathComponent("retry-a.md")
        let retryDone = expectation(description: "retry save A succeeded")
        store.retrySaveFailedReportSnapshot(failedEntry.id, to: retryDest, completion: { ok in
            XCTAssertTrue(ok)
            retryDone.fulfill()
        })
        await fulfillment(of: [retryDone], timeout: 3.0)
        XCTAssertEqual(try String(contentsOf: retryDest, encoding: .utf8), expectedSnapshotA)
        XCTAssertTrue(store.failedReportSaves.isEmpty)
    }

    // MARK: - H18-15: CLI cancellation waits for actual staging PDF removal completion within grace period

    func testH18_15_CLICancellationWaitsForStagingPDFRemovalBeforeExit() throws {
        let inputURL = isolation.rootDirectory.appendingPathComponent("h18-15.md")
        let outputURL = isolation.rootDirectory.appendingPathComponent("h18-15.pdf")
        let stagingURL = isolation.rootDirectory.appendingPathComponent(".flux-pdf-h18-15.pdf")
        try "# CLI Staging Cleanup\n".write(to: inputURL, atomically: true, encoding: .utf8)
        try Data("partial pdf".utf8).write(to: stagingURL)

        let lock = NSLock()
        var stagingRemovedBeforeExit = false
        var stagingRemoved = false
        var exitCodeObserved: Int32?

        let exitExp = expectation(description: "CLI exited after staging cleanup")
        let exporter = CLIExporter(
            rawInputPath: inputURL.path,
            rawOutputPath: outputURL.path,
            timeoutSeconds: 2.0,
            exitHandler: { code in
                lock.lock()
                stagingRemovedBeforeExit = stagingRemoved
                exitCodeObserved = code
                lock.unlock()
                exitExp.fulfill()
            }
        )
        exporter.timeoutCleanupGraceSecondsForTesting = 1.0
        let arbiter = PDFPublicationArbiter()
        let runner = PDFPrintOperationRunner(
            stagingURL: stagingURL,
            destinationURL: outputURL,
            protectedInputURLs: [inputURL],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue.global(qos: .utility),
            arbiter: arbiter,
            beginCommit: nil,
            completion: { _ in }
        )
        let runnerCleanupDone = expectation(description: "runner completion invoked")
        runner.cancelAndCleanup(ticketOutcome: .cancelled) {
            runnerCleanupDone.fulfill()
        }
        wait(for: [runnerCleanupDone], timeout: 2.0)

        exporter.installActivePrintWithAsyncCleanupForTesting(arbiter: PDFPublicationArbiter()) { done in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.12) {
                try? FileManager.default.removeItem(at: stagingURL)
                lock.lock()
                stagingRemoved = true
                lock.unlock()
                done()
            }
        }
        exporter.completePrintForTesting(succeeded: false)
        wait(for: [exitExp], timeout: 3.0)
        XCTAssertEqual(exitCodeObserved, 1)
        XCTAssertTrue(stagingRemovedBeforeExit, "CLI must wait for async staging PDF removal completion before calling exit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingURL.path))
    }

    // MARK: - H18-16: Export after failed theme update offers Reload Preview instead of dead Export Again loop

    @MainActor
    func testH18_16_ExportAfterThemeTimeoutOffersReloadPreviewAndSkipsSavePanelLoop() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h18-16.md")
        try "# Theme Sync Failure\n".write(to: docURL, atomically: true, encoding: .utf8)

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = webView
        coordinator.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Theme Sync Failure\n",
            fileURL: docURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )

        coordinator.themeTimeoutForTesting = 0.05
        coordinator.themeJavaScriptEvaluatorForTesting = { _, _ in } // never replies
        coordinator.render(
            webView: webView,
            content: "# Theme Sync Failure\n",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .dark,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { coordinator.isThemeSyncFailedForTesting })
        for n in webView.subviews.compactMap({ $0 as? IncidentNotice }) { n.removeFromSuperview() }

        let htmlExp = expectation(description: "exportHTML returns themeSyncFailed")
        coordinator.exportHTML(webView: webView) { res in
            if case .failure(.themeSyncFailed) = res {
                htmlExp.fulfill()
            } else {
                XCTFail("Expected .themeSyncFailed, got \(res)")
            }
        }
        wait(for: [htmlExp], timeout: 2.0)

        coordinator.triggerExportHTMLForTesting()
        let htmlNotice = try XCTUnwrap(webView.subviews.compactMap({ $0 as? IncidentNotice }).first(where: { $0.failureKind == .exportHTML }))
        XCTAssertEqual(htmlNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Reload Preview"))
        htmlNotice.removeFromSuperview()

        var savePanelOpened = false
        coordinator.pdfSavePanelProviderForTesting = { _, _, cb in
            savePanelOpened = true
            cb(nil, 16)
        }
        coordinator.triggerExportPDFForTesting()
        XCTAssertFalse(savePanelOpened, "PDF export must reject terminal theme failure before opening Save Panel")
        let pdfNotice = try XCTUnwrap(webView.subviews.compactMap({ $0 as? IncidentNotice }).first(where: { $0.failureKind == .exportPDF }))
        XCTAssertEqual(pdfNotice.primaryRecoveryTitleForTesting, ErrorFeedback.text("Reload Preview"))
    }

    // MARK: - H18-17: Late automatic Quick Look diagnostics cannot defeat a confirmed Discard Draft

    @MainActor
    func testH18_17_LateAutomaticDiagnosticsCannotUndoConfirmedDiscard() async throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h18-17-followup.json")
        let followUp = FeedbackFollowUpController(file: followUpFile, openURL: { _ in false }, defaults: isolation.defaults)
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })

        let baseDiag = "Base Diagnostics"
        let token = store.applyGeneratedDiagnostics(baseDiag)
        store.notes = "Notes to discard"
        let oldID = store.trackingIncident.id
        _ = try writeSpillJSON(filename: "\(oldID.uuidString).json", sampleText: "Sample to remove")

        let removeEntered = expectation(description: "spill remove entered")
        let releaseRemove = DispatchSemaphore(value: 0)
        defer { releaseRemove.signal() }
        let removeLock = NSLock()
        var removeFulfilled = false
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            removeLock.lock()
            let first = !removeFulfilled
            removeFulfilled = true
            removeLock.unlock()
            if first {
                removeEntered.fulfill()
                _ = releaseRemove.wait(timeout: .now() + 5)
            }
            try? FileManager.default.removeItem(at: url)
        }

        let discardDone = expectation(description: "discard completed")
        var discardedOK: Bool?
        store.discardCurrentDraft(followUp: followUp) { ok in
            discardedOK = ok
            discardDone.fulfill()
        }
        await fulfillment(of: [removeEntered], timeout: 3.0)

        store.appendAsyncDiagnosticsIfUnedited(
            "\n## Quick Look diagnostics\n- signature: valid",
            expectingBase: baseDiag,
            incidentID: token.incidentID,
            generation: token.generation
        )

        releaseRemove.signal()
        await fulfillment(of: [discardDone], timeout: 3.0)
        XCTAssertEqual(discardedOK, true, "Late auto diagnostics must not defeat a confirmed Discard Draft")
        XCTAssertEqual(store.notes, "", "Confirmed discard must clear the draft notes")
        XCTAssertNotEqual(store.trackingIncident.id, oldID)
    }

    // MARK: - H18-18: Check Now and sync failure retry are disabled/retired when reply tracking is off

    @MainActor
    func testH18_18_CheckNowDisabledAndSyncFailureRetiredWhenReplyTrackingOff() throws {
        let followUpFile = isolation.rootDirectory.appendingPathComponent("h18-18-followup.json")
        let controller = FeedbackFollowUpController(file: followUpFile, openURL: { _ in false }, defaults: isolation.defaults)
        controller.enable(true)
        XCTAssertTrue(controller.isCheckNowActionEnabled)

        let syncFail = FollowUpFailure(
            key: .replySync,
            incident: ErrorFeedback.capture(.general, reason: .operationFailed, stage: "follow-up-sync"),
            messageKey: "Could not check GitHub for replies.",
            recoveryTitle: "Check Now"
        )
        controller.setScopedFailureForTesting(syncFail)
        XCTAssertTrue(controller.orderedBannerFailures.contains(where: { $0.key == FollowUpOperationKey.replySync }))

        controller.enable(false)
        XCTAssertFalse(controller.isCheckNowActionEnabled, "Check Now must be disabled while tracking is off")
        XCTAssertFalse(
            controller.orderedBannerFailures.contains(where: { $0.key == FollowUpOperationKey.replySync }),
            "Stale sync failure banner must be retired when tracking is turned off"
        )

        controller.performBannerPrimaryAction(for: syncFail)
        XCTAssertTrue(controller.status.contains(ErrorFeedback.text("Check my submitted Issues for replies")))

        controller.enable(true)
        XCTAssertTrue(controller.isCheckNowActionEnabled)
    }

    // MARK: - H18-19: Unreadable Quick Look displayOrder reports unreadable/absent instead of false

    func testH18_19_UnreadableAndAbsentDisplayOrderNotReportedAsFalse() throws {
        let (app, _) = try makeFakeApp(in: isolation.rootDirectory)
        let okRunner: QuickLookRegistration.Runner = { _, _ in RegistrationCommandResult(status: 0, output: "") }

        let unreadableSummary = QuickLookRegistration.diagnosticSummary(
            appURL: app,
            runner: okRunner,
            orderStateProvider: { .unreadable },
            editorProvider: { _ in nil },
            defaultsStore: isolation.defaults
        )
        XCTAssertTrue(unreadableSummary.contains("- firstInSavedOrder: unreadable"))
        XCTAssertFalse(unreadableSummary.contains("- firstInSavedOrder: false"))

        let absentSummary = QuickLookRegistration.diagnosticSummary(
            appURL: app,
            runner: okRunner,
            orderStateProvider: { .absent },
            editorProvider: { _ in nil },
            defaultsStore: isolation.defaults
        )
        XCTAssertTrue(absentSummary.contains("- firstInSavedOrder: absent"))

        let validFirstSummary = QuickLookRegistration.diagnosticSummary(
            appURL: app,
            runner: okRunner,
            orderStateProvider: { .valid([QuickLookRegistration.identifier]) },
            editorProvider: { _ in nil },
            defaultsStore: isolation.defaults
        )
        XCTAssertTrue(validFirstSummary.contains("- firstInSavedOrder: true"))

        let sanitized = IncidentQuickLookCheck.sanitize(["firstInSavedOrder": "unreadable"])
        XCTAssertEqual(sanitized["firstInSavedOrder"], "unreadable")
        let sanitizedAbsent = IncidentQuickLookCheck.sanitize(["firstInSavedOrder": "absent"])
        XCTAssertEqual(sanitizedAbsent["firstInSavedOrder"], "absent")
    }

    // MARK: - H18-20: Failed self-test log query records evidence-unavailable instead of stale rendered

    @MainActor
    func testH18_20_FailedSelfTestLogQueryRecordsEvidenceUnavailableOverPriorPass() throws {
        let defaults = isolation.defaults
        defaults.set("rendered", forKey: "quickLookLastProbeResult")
        defaults.set(Date(timeIntervalSince1970: 1_700_000_000), forKey: "quickLookLastProbeDate")
        defaults.set("1.24.0", forKey: "quickLookLastProbeVersion")
        defaults.set("rendered", forKey: "quickLookLastVerifiedProbeResult")

        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let selfTest = QuickLookSelfTest()
        selfTest.defaultsStoreForTesting = defaults
        selfTest.pollDelayForTesting = 0.01
        selfTest.extensionInfoProviderForTesting = { (ext.appendingPathComponent("Contents/MacOS/MarkdownPreview"), "1.66", "973") }
        selfTest.logQueryRunnerForTesting = { _ in RegistrationCommandResult(status: 1, output: "") }

        let done = expectation(description: "self test finished evidenceUnavailable")
        var observedOutcome: QuickLookSelfTest.Outcome?
        selfTest.startWithOutcome { outcome in
            observedOutcome = outcome
            done.fulfill()
        }
        wait(for: [done], timeout: 5.0)
        XCTAssertEqual(observedOutcome, .evidenceUnavailable)
        XCTAssertEqual(defaults.string(forKey: "quickLookLastProbeResult"), "evidence-unavailable")

        let summary = QuickLookRegistration.diagnosticSummary(
            appURL: app,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            orderStateProvider: { .valid([QuickLookRegistration.identifier]) },
            editorProvider: { _ in nil },
            defaultsStore: defaults
        )
        XCTAssertTrue(summary.contains("- lastExplicitPreviewTest: evidence-unavailable"))
        XCTAssertTrue(summary.contains("- lastVerifiedPreviewTest: rendered"))

        var incident = ErrorIncident(kind: .quickLook, source: .app, phase: .failed, environment: [:])
        incident.previewTest = "evidence-unavailable"
        XCTAssertTrue(incident.isValid)
        XCTAssertEqual(
            IncidentQuickLookCheck.sanitize([
                "lastExplicitPreviewTest": "evidence-unavailable",
                "lastVerifiedPreviewTest": "rendered",
            ])["lastExplicitPreviewTest"],
            "evidence-unavailable"
        )
    }

    // MARK: - H18-21: usage-read failure has read-specific localized title in all 6 locales

    func testH18_21_UsageReadFailureHasLocalizedReadSpecificTitleInAllSixLocales() {
        let readIncident = ErrorIncident(kind: .usageSettings, source: .app, phase: .failed, environment: [:], stage: "usage-read")
        let enableIncident = ErrorIncident(kind: .usageSettings, source: .app, phase: .failed, environment: [:], stage: "usage-enable")
        let disableIncident = ErrorIncident(kind: .usageSettings, source: .app, phase: .failed, environment: [:], stage: "usage-disable")

        XCTAssertEqual(readIncident.displayTitle, "Usage statistics status could not be read")
        XCTAssertEqual(enableIncident.displayTitle, "Usage statistics preference could not be saved")
        XCTAssertEqual(disableIncident.displayTitle, "Usage statistics preference could not be saved")

        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        for loc in locales {
            LocalizationManager.apply(languageCode: loc)
            let readTitle = ErrorFeedback.text(readIncident.displayTitle)
            let writeTitle = ErrorFeedback.text(enableIncident.displayTitle)
            XCTAssertFalse(readTitle.isEmpty, "Blank read title for \(loc)")
            XCTAssertNotEqual(readTitle, writeTitle, "Read and write titles must remain distinct in \(loc)")
        }
    }

    // MARK: - H18-22: Byte counts localize per UI language and plain-text save status re-localizes live

    @MainActor
    func testH18_22_ByteCountsAndPlainTextSaveStatusLocalizeAcrossAllSixLocales() throws {
        let zhSize = FeedbackMaterialWindow.formattedByteCount(512, languagePreference: "zh-Hans")
        let arSize = FeedbackMaterialWindow.formattedByteCount(512, languagePreference: "ar")
        XCTAssertFalse(zhSize.contains("bytes"), "zh-Hans byte count must not hard-code English 'bytes': \(zhSize)")
        XCTAssertFalse(arSize.contains("bytes"), "ar byte count must not hard-code English 'bytes': \(arSize)")
        XCTAssertTrue(zhSize.contains("512"))

        LocalizationManager.apply(languageCode: "en")
        let docURL = isolation.rootDirectory.appendingPathComponent("empty-doc.md")
        try "Initial doc content".write(to: docURL, atomically: true, encoding: .utf8)
        let draft = IncidentDraft(ErrorIncident(kind: .general, source: .app, phase: .started, environment: [:]))
        let win = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting("Fragment saved for localization check")
        win.beginChooseDocumentForTesting(docURL)
        XCTAssertTrue(waitUntil { !win.isChoosingDocumentForTesting && win.editorTextForTesting == "Initial doc content" })
        win.setEditorTextForTesting("")
        let saveURL = isolation.rootDirectory.appendingPathComponent("localized-plain.md")
        win.savePlainTextDestinationProviderForTesting = { saveURL }

        let savedExp = expectation(description: "plain text saved")
        win.savePlainTextDraftForTesting { ok in
            XCTAssertTrue(ok)
            savedExp.fulfill()
        }
        wait(for: [savedExp], timeout: 3.0)
        XCTAssertTrue(win.statusTextForTesting.contains("Saved draft text locally."))
        XCTAssertTrue(win.statusTextForTesting.contains("Failed fragment"))

        LocalizationManager.apply(languageCode: "zh-Hans")
        win.applyLocalization()
        XCTAssertTrue(
            win.statusTextForTesting.contains(ErrorFeedback.text("Saved draft text locally.")),
            "Plain-text save status must re-localize live on language change: \(win.statusTextForTesting)"
        )
        XCTAssertTrue(
            win.statusTextForTesting.contains(ErrorFeedback.text("Failed fragment")),
            "Slot role label must re-localize live on language change: \(win.statusTextForTesting)"
        )
        XCTAssertFalse(win.statusTextForTesting.contains("Saved draft text locally."))
        win.window?.close()
    }
}
