import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

/// Regression tests for ALL 39 Round 17 Host App & CLI behavioral findings (H17-01..H17-34, H17-42..H17-44, H17-47..H17-48).
final class Round17HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round17-host")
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
        FeedbackMaterialWindow.choosePlainTextSlotForTesting = nil
        FeedbackMaterialWindow.presentPlainTextChooserAlertForTesting = nil
        FeedbackMaterialWindow.accessibilityNotificationObserverForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        DocumentPathCommands.copyWriterForTesting = nil
        DocumentPathCommands.failurePresenterForTesting = nil
        DocumentPathCommands.selectableFallbackPresenterForTesting = nil
        DocumentPathCommands.selectableFallbackAlertPresenterForTesting = nil
        DocumentPathCommands.selectableFallbackReporterForTesting = nil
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

    private func waitUntilAsync(timeout: TimeInterval = 3.0, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func waitUntil(timeout: TimeInterval = 3.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeFakeApp(in dir: URL, name: String = "FluxMarkdown.app") throws -> (app: URL, ext: URL) {
        let app = dir.appendingPathComponent(name, isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return (app, ext)
    }

    /// Writes a valid JSON spill file directly into `FeedbackMaterialWindow.spillDirectoryForTesting`.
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

    // MARK: - H17-01: Keep Both preserves original B even after editing adopted B

    @MainActor
    func testH17_01_KeepBothPreservesOriginalOfEditedAdoptedSnapshot() throws {
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 48 * 1024

        let incident = ErrorFeedback.capture(.general, stage: "h17-01")
        let id = incident.id
        let textA = String(repeating: "A", count: 10_000)
        let textB = String(repeating: "B", count: 10_000)
        let snapIDB = UUID()

        _ = try writeSpillJSON(filename: "\(id.uuidString).json", sampleText: textA)
        _ = try writeSpillJSON(filename: "\(id.uuidString).new-draft.json", sampleText: textB, activeSnapshotID: snapIDB)

        let win = FeedbackMaterialWindow(IncidentDraft(incident))
        win.loadWindow()
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasSpillConflictForTesting })
        XCTAssertEqual(win.editorTextForTesting, textB, "Reopen adopts B")

        // Edit adopted B AFTER automatic adoption -> must receive fresh ID and preserve saved B!
        let editedB = "short-edited-B"
        win.setEditorTextForTesting(editedB)
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && !win.isSpillSaveInFlightForTesting && !win.hasSpillConflictForTesting })

        // Cycle through all three distinct texts: editedB, textA, textB!
        var seen: Set<String> = [win.editorTextForTesting]
        for _ in 0..<4 {
            win.switchToAlternateSnapshotForTesting()
            seen.insert(win.editorTextForTesting)
        }
        XCTAssertTrue(seen.contains(editedB), "Edited B must survive")
        XCTAssertTrue(seen.contains(textA), "Original A must survive")
        XCTAssertTrue(seen.contains(textB), "Original saved B MUST NOT be erased by Keep Both")
    }

    // MARK: - H17-02: Unchanged close reuses protected copy; Discard Edits retains protected drafts

    @MainActor
    func testH17_02_UnchangedCloseReusesProtectedDraftAndDiscardEditsRetainsProtectedFiles() throws {
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 24 * 1024 // room for 2 copies, NOT 3!

        let incident = ErrorFeedback.capture(.general, stage: "h17-02")
        let id = incident.id
        let textA = String(repeating: "A", count: 9_000)
        let textB = String(repeating: "B", count: 9_000)
        let fileA = try writeSpillJSON(filename: "\(id.uuidString).json", sampleText: textA)
        let fileB = try writeSpillJSON(filename: "\(id.uuidString).new-draft.json", sampleText: textB)

        // Part 1: Close WITHOUT editing -> reuses already-saved protected B, zero 3rd write, no alert!
        let win1 = FeedbackMaterialWindow(IncidentDraft(incident))
        win1.loadWindow()
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting && win1.hasSpillConflictForTesting })
        var closePromptShown = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            closePromptShown = true
            return .discardAndClose
        }
        let canCloseUnchanged = win1.windowShouldClose(try XCTUnwrap(win1.window))
        XCTAssertFalse(canCloseUnchanged, "H24-11: Unchanged protected draft verifies backing file off-main before closing")
        XCTAssertTrue(waitUntil { !win1.isSpillSaveInFlightForTesting && win1.isClosedForTesting })
        XCTAssertFalse(closePromptShown)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))

        // Part 2: Make a 9 KB edit C exceeding the 24 KB 2-copy quota -> Discard Edits keeps A & B!
        let win2 = FeedbackMaterialWindow(IncidentDraft(incident))
        win2.loadWindow()
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting && win2.hasSpillConflictForTesting })
        win2.setEditorTextForTesting(String(repeating: "C", count: 9_000))
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            closePromptShown = true
            return .discardAndClose
        }
        let immediate = win2.windowShouldClose(try XCTUnwrap(win2.window))
        XCTAssertFalse(immediate)
        XCTAssertTrue(waitUntil { closePromptShown && win2.isClosedForTesting })
        // Drain async cleanup queue.
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path), "Protected draft A MUST survive Discard Edits")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path), "Protected draft B MUST survive Discard Edits")
    }

    // MARK: - H17-03 & H17-44: Pending Discard Draft locks/preserves newer edits and surfaces contextual failure row

    @MainActor
    func testH17_03_And_H17_44_DiscardDraftProtectsPostClickEditsAndCapturesContextualFailure() throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "initial-notes"
        let oldID = store.trackingIncident.id
        _ = try writeSpillJSON(filename: "\(oldID.uuidString).json", sampleText: "spill-body")

        // Part 1 (H17-03): Gate the first remover call, verify isDiscardingDraft blocks New Report/re-discard and preserves newer edits!
        let gateLock = NSLock()
        var removerBlockedOnce = false
        var removerEnteredFlag = false
        let releaseRemover = DispatchSemaphore(value: 0)
        defer { releaseRemover.signal() }
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            gateLock.lock()
            let shouldBlock = !removerBlockedOnce
            if shouldBlock {
                removerBlockedOnce = true
                removerEnteredFlag = true
            }
            gateLock.unlock()
            if shouldBlock {
                _ = releaseRemover.wait(timeout: .now() + 5)
            }
            try? FileManager.default.removeItem(at: url)
        }

        var discardOutcome: Bool?
        store.discardCurrentDraft { ok in discardOutcome = ok }
        XCTAssertTrue(store.isDiscardingDraft, "isDiscardingDraft must lock UI while cleanup runs")
        XCTAssertTrue(waitUntil {
            gateLock.lock(); defer { gateLock.unlock() }; return removerEnteredFlag
        })

        // Starting a new report while discarding must be ignored so outgoing draft isn't archived mid-discard!
        store.startNewReport(preserveCurrent: true)
        XCTAssertTrue(store.previousDrafts.isEmpty)
        XCTAssertEqual(store.trackingIncident.id, oldID)

        // Simulate a programmatic edit arriving before completion -> defense-in-depth preserves newer edits!
        store.notes = "typed-after-click"
        releaseRemover.signal()
        XCTAssertTrue(waitUntil { discardOutcome != nil && !store.isDiscardingDraft })
        XCTAssertEqual(store.notes, "typed-after-click", "Post-click edits MUST survive async discard completion")
        XCTAssertNotEqual(store.trackingIncident.id, oldID, "Surviving edits rotate to a fresh incident UUID")

        // Part 2 (H17-44): Failed removal captures a frozen contextual failure draft honoring consent toggle!
        let failID = store.trackingIncident.id
        _ = try writeSpillJSON(filename: "\(failID.uuidString).json", sampleText: "undeletable")
        FeedbackMaterialWindow.spillFileRemoverForTesting = { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        var failResult: Bool?
        store.discardCurrentDraft { ok in failResult = ok }
        XCTAssertTrue(waitUntil { failResult != nil })
        XCTAssertEqual(failResult, false)
        XCTAssertEqual(store.notes, "typed-after-click", "Failed discard must preserve active draft")
        let failureDraft = try XCTUnwrap(store.discardMaterialsFailure, "Must capture frozen contextual IncidentDraft")
        XCTAssertEqual(failureDraft.incident.stage, "material-discard")

        var reported: (draft: IncidentDraft, review: Bool)?
        store.discardFailureReportHandlerForTesting = { d, review in reported = (d, review) }
        store.includeDiscardFailureDiagnostics = false
        store.reportDiscardMaterialsFailure(review: false)
        XCTAssertTrue(reported?.draft === failureDraft)
        XCTAssertEqual(reported?.draft.includeDiagnostics, false, "Report must honor diagnostic opt-out")
        XCTAssertEqual(reported?.review, false)
    }

    // MARK: - H17-04: Quit catches spill failure even when failure callback queues before waiter registration

    @MainActor
    func testH17_04_QuitReportsSpillFailureWhenFailureQueuedBeforeWaiter() throws {
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .keepOpen }

        let writerStarted = DispatchSemaphore(value: 0)
        let releaseWriter = DispatchSemaphore(value: 0)
        defer { releaseWriter.signal() }
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in
            writerStarted.signal()
            _ = releaseWriter.wait(timeout: .now() + 5)
            throw CocoaError(.fileWriteOutOfSpace)
        }

        let win = FeedbackMaterialWindow(IncidentDraft(ErrorFeedback.capture(.general, stage: "h17-04")))
        win.loadWindow()
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setEditorTextForTesting(String(repeating: "Z", count: 2_000))
        XCTAssertFalse(win.windowShouldClose(try XCTUnwrap(win.window)))
        XCTAssertEqual(writerStarted.wait(timeout: .now() + 3), .success)

        // Capture batch ID and release the failing writer BEFORE registering the waiter (reverse order!).
        let batchID = try XCTUnwrap(FeedbackMaterialWindow.capturePendingSpillSaveBatchID())
        releaseWriter.signal()
        // Wait briefly so worker queues its failure completion onto the main queue first!
        Thread.sleep(forTimeInterval: 0.05)

        var flushResult: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 2.0) { ok in
            flushResult = ok
        }
        XCTAssertTrue(waitUntil { flushResult != nil })
        XCTAssertEqual(flushResult, false, "Spill failure queued ahead of waiter registration MUST return false for quit")
    }

    // MARK: - H17-05 & H17-16: Close defers during resource validation/document choose & selection alone protects New Report

    @MainActor
    func testH17_05_And_H17_16_CloseDefersDuringAsyncSelectionAndSelectionProtectsNewReport() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h17-05", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docFile = dir.appendingPathComponent("doc.md")
        let imgFile = dir.appendingPathComponent("pic.png")
        try "![pic](pic.png)\n".write(to: docFile, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgFile)

        // H17-16: Choose a complete document in an open materials window without typing -> protects New Report!
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let draftForParent = store.makeMaterialDraft()
        let win = FeedbackMaterialWindow(draftForParent)
        win.loadWindow()
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        XCTAssertFalse(store.hasUnsavedEditableContent)
        win.applyChosenDocument(docFile)
        XCTAssertTrue(store.hasUnsavedEditableContent, "H17-16: Accepted document selection alone must protect open report during New Report")

        // H17-05: Gate resource validation, request Close while validating, let validation succeed ->
        // close defers until validation settles and persists the ACCEPTED resources!
        let validatorEntered = DispatchSemaphore(value: 0)
        let releaseValidator = DispatchSemaphore(value: 0)
        defer { releaseValidator.signal() }
        var validationDone = false
        win.applyResourceSelectionAsync([imgFile], validator: { _, _, _, _ in
            validatorEntered.signal()
            _ = releaseValidator.wait(timeout: .now() + 5)
            return true
        }, completion: { _ in
            validationDone = true
        })
        XCTAssertEqual(validatorEntered.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(win.isValidatingResources)

        // Request close while resource validation is still running -> MUST defer!
        let revBeforeValidationSettles = win.resourceSelectionRevisionForTesting
        XCTAssertFalse(win.windowShouldClose(try XCTUnwrap(win.window)), "Close must defer while validating resources")
        XCTAssertFalse(win.isClosedForTesting)

        releaseValidator.signal()
        XCTAssertTrue(waitUntil { validationDone && win.isClosedForTesting })
        XCTAssertGreaterThan(win.resourceSelectionRevisionForTesting, revBeforeValidationSettles)

        // Reopen and confirm the accepted resource survived!
        let reopened = FeedbackMaterialWindow(IncidentDraft(draftForParent.incident))
        reopened.loadWindow()
        XCTAssertTrue(waitUntil { reopened.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(reopened.currentResourcesForTesting, [imgFile], "Accepted resources must survive deferred close")
    }

    // MARK: - H17-06: Evicting an admissible RAM draft spills it to disk (or retains it in RAM on spill failure)

    @MainActor
    func testH17_06_EvictedPreservedDraftSpillsToDiskAndRecoversOnReopen() throws {
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1_500
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 64 * 1024

        let incA = ErrorFeedback.capture(.general, stage: "h17-06-A")
        let incB = ErrorFeedback.capture(.general, stage: "h17-06-B")
        let sampleA = String(repeating: "A", count: 1_000)
        let sampleB = String(repeating: "B", count: 1_000)

        let winA = FeedbackMaterialWindow(IncidentDraft(incA))
        winA.loadWindow()
        XCTAssertTrue(waitUntil { winA.hasCompletedInitialSpillProbeForTesting })
        winA.setEditorTextForTesting(sampleA)
        winA.window?.close()

        let winB = FeedbackMaterialWindow(IncidentDraft(incB))
        winB.loadWindow()
        XCTAssertTrue(waitUntil { winB.hasCompletedInitialSpillProbeForTesting })
        winB.setEditorTextForTesting(sampleB)
        winB.window?.close()

        // Wait for A's eviction spill write to complete.
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        XCTAssertLessThanOrEqual(FeedbackMaterialWindow.preservedTotalBytesForTesting, 1_500)

        // Reopen A -> A's full 1,000-byte sample MUST be recovered from disk spill!
        let reopenedA = FeedbackMaterialWindow(IncidentDraft(incA))
        reopenedA.loadWindow()
        XCTAssertTrue(waitUntil { reopenedA.hasCompletedInitialSpillProbeForTesting && reopenedA.editorTextForTesting == sampleA })
        XCTAssertEqual(reopenedA.editorTextForTesting, sampleA, "Evicted draft A must recover intact from disk spill")

        // If eviction spill fails on disk, A stays in RAM rather than being dropped!
        let incC = ErrorFeedback.capture(.general, stage: "h17-06-C")
        let incD = ErrorFeedback.capture(.general, stage: "h17-06-D")
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        let winC = FeedbackMaterialWindow(IncidentDraft(incC))
        winC.loadWindow()
        XCTAssertTrue(waitUntil { winC.hasCompletedInitialSpillProbeForTesting })
        winC.setEditorTextForTesting(String(repeating: "C", count: 1_000))
        winC.window?.close()
        let winD = FeedbackMaterialWindow(IncidentDraft(incD))
        winD.loadWindow()
        XCTAssertTrue(waitUntil { winD.hasCompletedInitialSpillProbeForTesting })
        winD.setEditorTextForTesting(String(repeating: "D", count: 1_000))
        winD.window?.close()
        XCTAssertTrue(waitUntil { FeedbackMaterialWindow.preservedInMemoryIncidentIDsForTesting.contains(incC.id) })
    }

    // MARK: - H17-07: Copy Document Path shares ONE IncidentDraft between fallback accessory and reporting

    @MainActor
    func testH17_07_CopyPathFallbackSharesSingleDraftAndHonorsDiagnosticExclusion() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("path-h17-07.md")
        try "# Path".write(to: doc, atomically: true, encoding: .utf8)

        DocumentPathCommands.copyWriterForTesting = { _ in false }
        DocumentPathCommands.failurePresenterForTesting = { _, _, retry in retry() }

        var accessoryDraft: IncidentDraft?
        var reportedDraft: IncidentDraft?
        DocumentPathCommands.selectableFallbackAlertPresenterForTesting = { alert, draft in
            accessoryDraft = draft
            let controls = alert.accessoryView?.subviews.first { $0 is IncidentFeedbackControls } as? IncidentFeedbackControls
            XCTAssertNotNil(controls, "Selectable path fallback must embed IncidentFeedbackControls")
            if let checkbox = controls?.arrangedSubviews.compactMap({ $0 as? NSButton }).first(where: {
                $0.title == ErrorFeedback.text("Include diagnostics")
            }) {
                checkbox.performClick(nil)
            } else {
                XCTFail("Expected Include diagnostics checkbox")
            }
            return .alertSecondButtonReturn // Report This Problem
        }
        DocumentPathCommands.selectableFallbackReporterForTesting = { draft in
            reportedDraft = draft
        }

        DocumentPathCommands.copyPathWithRecovery(doc)
        let expected = try XCTUnwrap(accessoryDraft)
        let actual = try XCTUnwrap(reportedDraft)
        XCTAssertTrue(actual === expected, "Copy Document Path fallback must pass the exact same IncidentDraft instance to reporting")
        XCTAssertFalse(actual.includeDiagnostics, "Unchecking Include diagnostics in Copy Path fallback must survive to Report")
    }

    // MARK: - H17-08: Explicit CLI --editor-state still uses default journal and reconciles prior journal

    func testH17_08_ExplicitEditorStateStillUsesDefaultRecoveryJournal() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let defaultLedger = isolation.rootDirectory.appendingPathComponent("h17-08-default-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = defaultLedger

        // Test BOTH populated and empty explicit snapshots with NO FLUX_QL_CHANGE_LEDGER env override!
        for explicit in [["net.daringfireball.markdown": "com.apple.TextEdit"], [:]] {
            var observedPreLedgerPayload: [String: Any]?
            var lsregisterCalls = 0
            let res = QuickLookRegistration.repair(
                appURL: app,
                explicitEditors: explicit,
                captureEditors: { ["public.markdown": "com.sublimetext.4"] },
                currentEditorProvider: { $0 == "net.daringfireball.markdown" ? "com.apple.TextEdit" : "com.sublimetext.4" },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: { .init(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true)) },
                runner: { exec, args in
                    if exec.hasSuffix("lsregister") {
                        lsregisterCalls += 1
                        if let data = try? Data(contentsOf: defaultLedger),
                           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            observedPreLedgerPayload = json
                        }
                    }
                    if exec.hasSuffix("pluginkit") && args.first == "-m" {
                        return .init(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    return .init(status: 0, output: "")
                }
            )
            XCTAssertTrue(res.succeeded, "errors=\(res.errors)")
            XCTAssertEqual(lsregisterCalls, 1)
            let preLedger = try XCTUnwrap(observedPreLedgerPayload, "Default journal MUST be persisted before lsregister even with explicitEditors=\(explicit)")
            let recordedPreEditors = try XCTUnwrap(preLedger["preEditors"] as? [String: String])
            if let expectedExplicit = explicit["net.daringfireball.markdown"] {
                XCTAssertEqual(recordedPreEditors["net.daringfireball.markdown"], expectedExplicit)
            }
            XCTAssertEqual(recordedPreEditors["public.markdown"], "com.sublimetext.4")
            XCTAssertFalse(FileManager.default.fileExists(atPath: defaultLedger.path), "Committed default journal cleans up cleanly")
        }
    }

    // MARK: - H17-09: Different ledger paths serialize under ONE stable per-user global repair lock

    func testH17_09_DifferentLedgerPathsSerializeUnderGlobalRepairLock() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledgerA = isolation.rootDirectory.appendingPathComponent("ledger-A.json")
        let ledgerB = isolation.rootDirectory.appendingPathComponent("ledger-B.json")
        let globalLock = isolation.rootDirectory.appendingPathComponent("global-h17-09.lock")
        QuickLookRegistration.globalRepairLockURLForTesting = globalLock
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerA

        let payloadA: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": ext.path,
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": true,
            "priorPluginElection": "disabled",
            "pluginElectionRollbackState": "pending",
        ]
        try JSONSerialization.data(withJSONObject: payloadA).write(to: ledgerA)

        let aInside = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }
        let stateLock = NSLock()
        var aDoneCritical = false
        var bRanWhileAHeld = false
        var bStarted = false

        let aExp = expectation(description: "A finishes")
        let bExp = expectation(description: "B finishes")
        let bNoEarly = expectation(description: "B blocked during A")
        bNoEarly.isInverted = true

        DispatchQueue.global(qos: .userInitiated).async {
            var state = "enabled"
            _ = QuickLookRegistration.reconcileInterruptedGUILedger(
                at: ledgerA,
                runner: { exec, args in
                    if exec.hasSuffix("pluginkit") && args.first == "-m" {
                        if state == "enabled" {
                            aInside.signal()
                            _ = releaseA.wait(timeout: .now() + 5)
                            return .init(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                        }
                        stateLock.lock(); aDoneCritical = true; stateLock.unlock()
                        return .init(status: 0, output: "-    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    if exec.hasSuffix("pluginkit") && args.first == "-e" { state = "disabled" }
                    return .init(status: 0, output: "")
                },
                currentEditorProvider: { _ in nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
            )
            aExp.fulfill()
        }

        XCTAssertEqual(aInside.wait(timeout: .now() + 3), .success)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = QuickLookRegistration.repair(
                appURL: app,
                explicitEditors: nil,
                captureEditors: { [:] },
                currentEditorProvider: { _ in nil },
                setEditorProvider: { _, _ in noErr },
                orderSnapshotProvider: { .init(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true)) },
                runner: { exec, args in
                    if exec.hasSuffix("lsregister") {
                        stateLock.lock()
                        bStarted = true
                        if !aDoneCritical {
                            bRanWhileAHeld = true
                            bNoEarly.fulfill()
                        }
                        stateLock.unlock()
                    }
                    if exec.hasSuffix("pluginkit") && args.first == "-m" {
                        return .init(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                    }
                    return .init(status: 0, output: "")
                },
                ledgerURL: ledgerB
            )
            bExp.fulfill()
        }
        wait(for: [bNoEarly], timeout: 0.12)
        releaseA.signal()
        wait(for: [aExp, bExp], timeout: 5.0)
        stateLock.lock()
        XCTAssertTrue(bStarted)
        XCTAssertFalse(bRanWhileAHeld, "Repair using distinct ledgerB must wait for A under shared per-user global repair lock")
        stateLock.unlock()
    }

    // MARK: - H17-10: Live lock holder triggers bounded lock-busy result instead of hanging

    func testH17_10_LiveLockHolderReturnsBoundedLockBusyWithLocalizedGuidance() throws {
        let (app, _) = try makeFakeApp(in: isolation.rootDirectory)
        let ledger = isolation.rootDirectory.appendingPathComponent("h17-10.json")
        let globalLock = isolation.rootDirectory.appendingPathComponent("h17-10-global.lock")
        QuickLookRegistration.defaultLedgerURLForTesting = ledger
        QuickLookRegistration.globalRepairLockURLForTesting = globalLock
        QuickLookRegistration.lockAcquireTimeoutForTesting = 0.08

        let sentinel = Data("{\"untouched\":true}\n".utf8)
        try sentinel.write(to: ledger)

        // Hold cross-process flock on globalLock from another open file descriptor.
        let holderFD = Darwin.open(globalLock.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(holderFD, 0)
        defer {
            _ = flock(holderFD, LOCK_UN)
            Darwin.close(holderFD)
        }
        XCTAssertEqual(flock(holderFD, LOCK_EX | LOCK_NB), 0)

        let start = Date()
        var mutations = 0
        let res = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in mutations += 1; return noErr },
            runner: { exec, _ in
                if exec.hasSuffix("codesign") { return .init(status: 0, output: "") }
                mutations += 1
                return .init(status: 0, output: "")
            },
            ledgerURL: ledger
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0, "Held lock must time out within bounded budget")
        XCTAssertEqual(res.errors, ["repair-ledger-lock-busy"])
        XCTAssertEqual(res.failureStage, "repair-ledger-lock-busy")
        XCTAssertEqual(mutations, 0)
        XCTAssertEqual(try Data(contentsOf: ledger), sentinel, "Ledger must remain untouched on lock timeout")

        let pres = QuickLookRepairController.failurePresentation(for: res, retry: {})
        XCTAssertEqual(pres.recoveryTitle, "Try Again")
        XCTAssertTrue(pres.guidance?.contains("Another Quick Look repair") == true)
        let cliText = CLIErrorGuidance.formatQuickLookRepairFailure(result: res, languagePreference: "en")
        XCTAssertTrue(cliText.contains("Stage: repair-ledger-lock-busy"))
        XCTAssertTrue(cliText.contains("Another Quick Look repair"))
    }

    // MARK: - H17-11: Terminal output stays bounded even if output sink blocks after success or timeout

    func testH17_11_TerminalOutputStallIsBoundedAndPreservesExitCode() throws {
        let input = isolation.rootDirectory.appendingPathComponent("h17-11.md")
        try "# Bounded exit".write(to: input, atomically: true, encoding: .utf8)

        let blocker = DispatchSemaphore(value: 0)
        defer { blocker.signal() }
        var decidedExit: Int32?
        let exp = CLIExporter(
            rawInputPath: input.path,
            rawOutputPath: input.path, // triggers immediate exit(1) validation failure
            timeoutSeconds: 5.0,
            exitHandler: { decidedExit = $0 }
        )
        exp.terminalOutputGraceSecondsForTesting = 0.08
        exp.terminalOutputWriterForTesting = { _, _ in
            // Simulate a blocked full stdout/stderr pipe that never drains!
            _ = blocker.wait(timeout: .now() + 10)
        }
        let start = Date()
        exp.run()
        XCTAssertTrue(waitUntil(timeout: 2.0) { decidedExit != nil }, "Stalled terminal pipe must not hang process exit")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
        XCTAssertEqual(decidedExit, 1, "Bounded terminal output watchdog must preserve decided exit code")
    }

    // MARK: - H17-12 & H17-13 & H17-48: Keep Both honors diagnostic exclusion, tracks quit save, and posts announcement

    @MainActor
    func testH17_12_H17_13_H17_48_KeepBothDiagnosticsExclusionQuitTrackingAndAnnouncement() throws {
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 256
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 64 * 1024

        let incident = ErrorFeedback.capture(.general, stage: "h17-12-13")
        let id = incident.id
        // Saved spill has a NEWER explicit diagnostic exclusion (`includeDiagnostics: false`, rev 50)!
        _ = try writeSpillJSON(
            filename: "\(id.uuidString).json",
            sampleText: String(repeating: "S", count: 400),
            includeDiagnostics: false,
            diagnosticsEditRevision: 50,
            explicitDiagnosticsChoice: true
        )

        var firstRead = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if firstRead {
                firstRead = false
                throw CocoaError(.fileReadUnknown)
            }
            return try Data(contentsOf: url)
        }

        let initialDraft = IncidentDraft(incident)
        initialDraft.includeDiagnostics = true
        initialDraft.diagnosticsEditRevision = 1
        let win = FeedbackMaterialWindow(initialDraft)
        win.loadWindow()
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })
        win.setEditorTextForTesting(String(repeating: "L", count: 400))

        // Gate the combined spill writer to verify H17-13 quit tracking!
        // Use a lock-guarded flag + waitUntil so main queue callbacks from the read pass aren't blocked!
        let writerLock = NSLock()
        var writerEnteredFlag = false
        let releaseWriter = DispatchSemaphore(value: 0)
        defer { releaseWriter.signal() }
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            writerLock.lock(); writerEnteredFlag = true; writerLock.unlock()
            _ = releaseWriter.wait(timeout: .now() + 5)
            try data.write(to: url, options: .atomic)
        }

        // Observe H17-48 accessibility notification!
        var observedNotifications: [NSAccessibility.Notification] = []
        FeedbackMaterialWindow.accessibilityNotificationObserverForTesting = { _, notification, _ in
            observedNotifications.append(notification)
        }

        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil {
            writerLock.lock(); defer { writerLock.unlock() }; return writerEnteredFlag
        })
        XCTAssertTrue(win.isSpillSaveInFlightForTesting, "H17-13: Keep Both spill write must set isSpillSaveInFlight")
        XCTAssertTrue(FeedbackMaterialWindow.hasPendingSpillSaves, "H17-13: Quit must detect in-flight Keep Both spill write")
        XCTAssertFalse(win.isSaveEnabledForTesting, "H17-13: Conflicting Save action must be disabled while merge writes")

        releaseWriter.signal()
        XCTAssertTrue(waitUntil { !win.isSpillSaveInFlightForTesting && !win.hasProtectedUnreadableSpillForTesting })

        // H17-12: Both checkbox AND draft AND openPage handoff must honor the winning diagnostics opt-out!
        XCTAssertFalse(win.includeDiagnosticsStateForTesting, "H17-12: Checkbox must adopt winning diagnostics opt-out")
        XCTAssertFalse(win.draft.includeDiagnostics, "H17-12: Draft must adopt winning diagnostics opt-out")
        var handedOff: IncidentDraft?
        win.reportHandler = { handedOff = $0 }
        win.openPage()
        XCTAssertEqual(handedOff?.includeDiagnostics, false, "H17-12: Open Feedback Page must honor winning diagnostics opt-out with no live parent")

        // H17-48: Must post `.announcementRequested` (NOT `.focusedUIElementChanged`)!
        XCTAssertTrue(observedNotifications.contains(.announcementRequested), "H17-48: Must emit announcementRequested")
        XCTAssertFalse(observedNotifications.contains(.focusedUIElementChanged), "H17-48: Must NOT emit bogus focusedUIElementChanged")
    }

    // MARK: - H17-14: Switch Saved Draft restores all revision metadata atomically

    @MainActor
    func testH17_14_SwitchSavedDraftRestoresRevisionMetadataAtomically() throws {
        let incident = ErrorFeedback.capture(.general, stage: "h17-14")
        let id = incident.id
        _ = try writeSpillJSON(
            filename: "\(id.uuidString).json",
            sampleText: "version-A",
            includeDiagnostics: false,
            diagnosticsEditRevision: 100,
            explicitDiagnosticsChoice: true
        )
        var firstRead = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if firstRead { firstRead = false; throw CocoaError(.fileReadUnknown) }
            return try Data(contentsOf: url)
        }
        let d = IncidentDraft(incident)
        d.includeDiagnostics = true
        d.diagnosticsEditRevision = 10
        let win = FeedbackMaterialWindow(d)
        win.loadWindow()
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })
        win.setEditorTextForTesting("version-B")
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && win.hasAlternateSnapshotForTesting })

        // Now force the alternate snapshot to carry a lower revision (10) while current has 100, then switch and sync!
        win.setIncludeDiagnosticsForTesting(true) // current rev becomes > 100
        let currentRev = win.draft.diagnosticsEditRevision
        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.draft.includeDiagnostics, false)
        XCTAssertEqual(win.draft.diagnosticsEditRevision, 100, "Switching snapshot must restore its exact diagnosticsEditRevision")
        XCTAssertTrue(win.draft.explicitDiagnosticsChoice)

        // Syncing an intermediate parent (rev 50 < 100) MUST NOT overwrite version-A's opt-out!
        let parent = IncidentDraft(incident)
        parent.includeDiagnostics = true
        parent.diagnosticsEditRevision = 50
        parent.explicitDiagnosticsChoice = true
        win.sync(from: parent)
        XCTAssertFalse(win.draft.includeDiagnostics, "Restored rev 100 must not be overwritten by older parent rev 50")

        // Switch back -> rev returns to `currentRev`!
        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.draft.diagnosticsEditRevision, currentRev)
        XCTAssertTrue(win.draft.includeDiagnostics)
    }

    // MARK: - H17-15: Failed directory enumeration during discardArchivedMaterials fails closed

    @MainActor
    func testH17_15_FailedDirectoryListingPreventsFalseCompleteDiscard() throws {
        let id = UUID()
        let versioned = try writeSpillJSON(filename: "\(id.uuidString).draft-\(UUID().uuidString).json", sampleText: "keep-me")
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            throw CocoaError(.fileReadNoPermission)
        }
        var outcome: (ok: Bool, err: Error?)?
        FeedbackMaterialWindow.discardArchivedMaterials(for: id) { ok, err in
            outcome = (ok, err)
        }
        XCTAssertTrue(waitUntil { outcome != nil })
        XCTAssertEqual(outcome?.ok, false, "Directory listing error must NEVER report complete discard")
        XCTAssertNotNil(outcome?.err)
        XCTAssertTrue(FileManager.default.fileExists(atPath: versioned.path))
    }

    // MARK: - H17-17: Eleventh archived report prompts before evicting oldest unsaved draft

    @MainActor
    func testH17_17_EleventhReportPromptsBeforeEvictingOldestUnsavedDraft() throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        for i in 1...10 {
            store.notes = "unsaved-note-\(i)"
            store.startNewReport(preserveCurrent: true)
        }
        XCTAssertEqual(store.previousDrafts.count, 10)
        store.notes = "unsaved-note-11"
        XCTAssertEqual(store.oldestEvictableDraftIfStartingNewReport?.notes, "unsaved-note-1")

        // Cancel eviction -> ALL 10 previous drafts + 11th current note remain completely intact!
        var promptedOldest: String?
        store.confirmOldestDraftEvictionForTesting = { oldest in
            promptedOldest = oldest.notes
            return .cancel
        }
        var startedOnCancel: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { startedOnCancel = $0 }
        XCTAssertEqual(startedOnCancel, false)
        XCTAssertEqual(promptedOldest, "unsaved-note-1")
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertEqual(store.notes, "unsaved-note-11")
        XCTAssertTrue(store.previousDrafts.contains { $0.notes == "unsaved-note-1" })

        // Save oldest draft -> writes oldest note to disk, then evicts & rotates to report 12!
        let savedDest = isolation.rootDirectory.appendingPathComponent("oldest-saved.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in savedDest }
        var startedOnSave: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { startedOnSave = $0 }
        XCTAssertTrue(waitUntil { startedOnSave != nil })
        XCTAssertEqual(startedOnSave, true)
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertTrue(try String(contentsOf: savedDest, encoding: .utf8).contains("unsaved-note-1"))
        XCTAssertTrue(store.previousDrafts.contains { $0.notes == "unsaved-note-11" })
    }

    // MARK: - H17-18: Manual plain-text recovery chooser enumerates all slots (incl. alternate previousDocumentSlot) & selects item 4

    @MainActor
    func testH17_18_PlainTextRecoveryChooserExposesAllSlotsIncludingItemFour() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h17-18", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let prevDoc = dir.appendingPathComponent("prev.md")
        try "prev-doc-body".write(to: prevDoc, atomically: true, encoding: .utf8)

        let incident = ErrorFeedback.capture(.general, stage: "h17-18")
        let id = incident.id
        // Create spill with sample + document + previousDocumentSlot so alternate contributes 3 slots!
        let spillPayload: [String: Any] = [
            "stateVersion": UUID().uuidString,
            "activeSnapshotID": UUID().uuidString,
            "sampleSlot": ["text": "alt-sample", "provenance": "user-edited-sample", "displayName": "sample.md", "resources": []],
            "documentSlot": ["text": "alt-doc", "provenance": "selected-at-report-time", "displayName": "doc.md", "resources": []],
            "previousDocumentSlot": ["text": "alt-prev-doc-4th-slot", "provenance": "selected-at-report-time", "displayName": "alt-prev.md", "resources": []],
            "activeModeIndex": 0,
            "includeDiagnostics": true,
            "diagnosticsEditRevision": 0,
            "diagnosticsContentRevision": 0,
            "explicitDiagnosticsChoice": false,
            "notes": "",
            "textEditRevision": 0,
            "additionalAlternates": [],
        ]
        let spillDir = try XCTUnwrap(FeedbackMaterialWindow.spillDirectoryForTesting)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: spillPayload).write(to: spillDir.appendingPathComponent("\(id.uuidString).json"))

        var firstRead = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if firstRead { firstRead = false; throw CocoaError(.fileReadUnknown) }
            return try Data(contentsOf: url)
        }
        let win = FeedbackMaterialWindow(IncidentDraft(incident))
        win.loadWindow()
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })
        win.setEditorTextForTesting("live-sample-1")
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && win.hasAlternateSnapshotForTesting })

        // Make active editor empty (e.g. failed doc load while sample + 3 alternate slots = 4 populated slots exist!)
        win.applyChosenDocument(dir.appendingPathComponent("missing.md"))
        let candidates = win.populatedPlainTextCandidates()
        XCTAssertGreaterThanOrEqual(candidates.count, 4, "Must enumerate sample + alternate sample/doc/previousDocumentSlot")
        XCTAssertEqual(Set(candidates.map(\.label)).count, candidates.count, "Every chooser label must be unique")
        XCTAssertTrue(candidates.contains { $0.text == "alt-prev-doc-4th-slot" }, "Alternate previousDocumentSlot must be enumerated")

        // Drive real scrollable NSPopUpButton chooser and select item 4 (index 3)!
        let dest = dir.appendingPathComponent("rescued-item4.md")
        win.savePlainTextDestinationProviderForTesting = { dest }
        var popupCount = 0
        FeedbackMaterialWindow.presentPlainTextChooserAlertForTesting = { _, popup in
            popupCount = popup.numberOfItems
            popup.selectItem(at: 3)
            return .alertFirstButtonReturn
        }
        var savedOK = false
        win.savePlainTextDraftForTesting { savedOK = $0 }
        XCTAssertTrue(waitUntil { savedOK })
        XCTAssertEqual(popupCount, candidates.count, "Scrollable picker must expose ALL candidates, not prefix(3)")
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), candidates[3].text)
    }

    // MARK: - H17-19: Newly pasted fallback sample does not inherit old transferred tail format/origin

    @MainActor
    func testH17_19_PastedFallbackSampleDoesNotInheritTransferredTailMetadata() throws {
        let inc = ErrorFeedback.capture(.renderer, stage: "h17-19")
        let draft = IncidentDraft(inc)
        draft.materialContext = FeedbackMaterialContext(
            document: "a\tb\n1\t2\n",
            sample: "existing-fragment",
            originalURL: nil,
            provenance: "transferred-quicklook-tail",
            displayName: "tail.tsv",
            startLineOffset: 420,
            mode: "document",
            sourceFormat: .tsv,
            windowScope: .tail,
            startLineUnknown: true
        )
        let win = FeedbackMaterialWindow(draft)
        win.loadWindow()
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        // Fail document replacement so documentSlot becomes nil while sampleSlot is non-empty.
        win.applyChosenDocument(isolation.rootDirectory.appendingPathComponent("nonexistent.md"))
        // Paste an independent Markdown sample -> creates fallback sample slot with nil originalURL!
        win.setEditorTextForTesting("# Independent Markdown Sample\n")

        var handoff: IncidentDraft?
        win.reportHandler = { handoff = $0 }
        win.openPage()
        let ctx = try XCTUnwrap(handoff?.materialContext)
        XCTAssertEqual(ctx.mode, "sample")
        XCTAssertEqual(ctx.sourceFormat, .markdown, "Fallback sample must NOT inherit old .tsv format")
        XCTAssertEqual(ctx.windowScope, .full, "Fallback sample must NOT inherit old .tail windowScope")
        XCTAssertEqual(ctx.startLineOffset, 0, "Fallback sample must NOT inherit old startLineOffset 420")
        XCTAssertFalse(ctx.startLineUnknown, "Fallback sample must NOT inherit old startLineUnknown=true")
    }

    // MARK: - H17-20, H17-21, H17-22: Follow-up missing-folder message, replacement status prune, rate-limit action coherence

    @MainActor
    func testH17_20_H17_21_H17_22_FollowUpMissingRecordStatusPruneAndRateLimitCoherence() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h17-followup", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("follow-up.json")
        let suite = "Round17FollowUp.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        var currentDate = Date(timeIntervalSince1970: 1_750_000_000)
        var openedURLs: [URL] = []
        let incidentID = UUID()

        // H17-20: Missing local attachment record (.notFound) must NOT claim remote upload was absent!
        let ctrl20 = FeedbackFollowUpController(
            file: file,
            openURL: { openedURLs.append($0); return true },
            now: { currentDate },
            defaults: defaults,
            attachmentScanProvider: { FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: [incidentID]) }
        )
        ctrl20.confirmCorruptDiscardForTesting = { true }
        ctrl20.discardCorruptAttachmentFolder(incidentID)
        let gotStatus20 = await waitUntilAsync { !ctrl20.status.isEmpty }
        XCTAssertTrue(gotStatus20)
        XCTAssertEqual(
            ctrl20.status,
            ErrorFeedback.text("Local attachment record was already missing. Remote upload status could not be confirmed."),
            "H17-20: Missing local folder must explicitly leave remote status unconfirmed"
        )

        // H17-21: Replacement attachment job B prunes job A's managed window status too!
        let incident21 = ErrorFeedback.capture(.general, stage: "h17-21")
        let draftA = IncidentDraft(incident21)
        draftA.notes = "Notes A"
        draftA.includeDiagnostics = false
        draftA.materialContext = .captured(document: "# Doc A", url: nil, first: nil, last: nil)
        draftA.includeDocument = true
        let zipA = try draftA.prepareDocumentAttachment()
        let jobA = try FeedbackAttachmentJob.prepare(draftA, zip: zipA, expectedZipSHA256: try XCTUnwrap(draftA.attachmentZipSHA256))
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: incident21.id, expectedKey: jobA.key) { j in
            j.uploadState = .uncertain
            return true
        }
        let badConfig = URLSessionConfiguration.ephemeral
        badConfig.protocolClasses = [R17FailingURLProtocol.self]
        let ctrl21 = FeedbackFollowUpController(
            file: dir.appendingPathComponent("follow-up-21.json"),
            openURL: { _ in true },
            now: { currentDate },
            defaults: defaults
        )
        ctrl21.attachmentClientProvider = { FeedbackAttachmentClient(configuration: badConfig) }
        ctrl21.deleteAttachmentJob(jobA)
        let gotStatus21 = await waitUntilAsync { !ctrl21.status.isEmpty }
        XCTAssertTrue(gotStatus21)
        XCTAssertFalse(ctrl21.status.isEmpty)

        // Now replace jobA on disk with jobB (different key!) and reload -> old jobA window status MUST disappear!
        try FileManager.default.removeItem(at: jobA.folder)
        let draftB = IncidentDraft(incident21)
        draftB.notes = "Notes B"
        draftB.includeDiagnostics = false
        draftB.materialContext = .captured(document: "# Doc B", url: nil, first: nil, last: nil)
        draftB.includeDocument = true
        let zipB = try draftB.prepareDocumentAttachment()
        _ = try FeedbackAttachmentJob.prepare(draftB, zip: zipB, expectedZipSHA256: try XCTUnwrap(draftB.attachmentZipSHA256))
        var reloaded = false
        ctrl21.reloadAttachmentJobs { reloaded = true }
        let didReload21 = await waitUntilAsync { reloaded }
        XCTAssertTrue(didReload21)
        XCTAssertTrue(ctrl21.status.isEmpty, "H17-21: Replacing job A with job B must clear A's stale deletion error in window status")

        // H17-22: Rate-limit banner keeps advertised action across clock boundary & localizes live; unlinked offers GitHub Issues!
        let rateLimitConfig = URLSessionConfiguration.ephemeral
        rateLimitConfig.protocolClasses = [R17RateLimitURLProtocol.self]
        R17RateLimitURLProtocol.resetAt = Int(currentDate.addingTimeInterval(60).timeIntervalSince1970)

        let linkedInc = ErrorFeedback.capture(.general, stage: "h17-22-linked")
        let linkedIssueURL = URL(string: "https://github.com/xykong/flux-markdown/issues/777")!
        var seededState = FeedbackFollowUpState()
        seededState.register(incident: linkedInc.id, date: currentDate)
        try seededState.associate(
            incident: linkedInc.id,
            candidates: [FeedbackIssue(number: 777, title: "Linked test issue", body: "", author: "tester", createdAt: currentDate)],
            manual: true
        )
        let followUp22File = dir.appendingPathComponent("follow-up-22.json")
        try seededState.save(to: followUp22File)

        let ctrl22 = FeedbackFollowUpController(
            file: followUp22File,
            session: URLSession(configuration: rateLimitConfig),
            openURL: { openedURLs.append($0); return true },
            now: { currentDate },
            defaults: defaults,
            attachmentScanProvider: { FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: []) }
        )
        ctrl22.refresh(force: true)
        let gotRateLimit22 = await waitUntilAsync { ctrl22.scopedFailures[.replySync] != nil }
        XCTAssertTrue(gotRateLimit22)
        let linkedBanner = try XCTUnwrap(ctrl22.scopedFailures[.replySync])
        XCTAssertEqual(linkedBanner.recoveryTitle, "Open on GitHub")

        // Advance clock PAST cooldown deadline BEFORE clicking the still-open banner -> MUST STILL open Issue #777!
        currentDate = currentDate.addingTimeInterval(120)
        openedURLs.removeAll()
        ctrl22.performBannerPrimaryAction(for: linkedBanner)
        XCTAssertEqual(openedURLs, [linkedIssueURL], "H17-22: Clicking 'Open on GitHub' after clock passes deadline must still open the advertised issue")

        // Live language switch refreshes the rate-limit status text cleanly!
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        isolation.preference.uiLanguage = "zh-Hans"
        LocalizationManager.apply(languageCode: "zh-Hans")
        defer {
            isolation.preference.uiLanguage = "en"
            LocalizationManager.apply(languageCode: "en")
        }
        ctrl22.applyLocalizationToWindow()
        XCTAssertTrue(ctrl22.status.contains("GitHub") && ctrl22.status.contains("上限"), "H17-22: Rate-limit status must re-localize on language switch; got \(ctrl22.status)")
        isolation.preference.uiLanguage = "en"
        LocalizationManager.apply(languageCode: "en")

        // Unlinked-only reports during cooldown advertise and open GitHub Issues instead of repeating a blocked Check Now!
        let ctrlUnlinked = FeedbackFollowUpController(
            file: dir.appendingPathComponent("follow-up-unlinked.json"),
            session: URLSession(configuration: rateLimitConfig),
            openURL: { openedURLs.append($0); return true },
            now: { currentDate },
            defaults: defaults,
            attachmentScanProvider: { FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: []) }
        )
        R17RateLimitURLProtocol.resetAt = Int(currentDate.addingTimeInterval(60).timeIntervalSince1970)
        ctrlUnlinked.register(ErrorFeedback.capture(.general, stage: "h17-22-unlinked"))
        ctrlUnlinked.refresh(force: true)
        let gotUnlinkedRL = await waitUntilAsync { ctrlUnlinked.scopedFailures[.replySync] != nil }
        XCTAssertTrue(gotUnlinkedRL)
        let unlinkedBanner = try XCTUnwrap(ctrlUnlinked.scopedFailures[.replySync])
        XCTAssertEqual(unlinkedBanner.recoveryTitle, "Open GitHub Issues")
        openedURLs.removeAll()
        ctrlUnlinked.performBannerPrimaryAction(for: unlinkedBanner)
        XCTAssertEqual(openedURLs, [FeedbackFollowUpController.githubIssuesListURL])
    }

    // MARK: - H17-23, H17-24, H17-26, H17-47: Late Find eval, missing search API, PDF commit notice, byte-exact previousContent

    @MainActor
    func testH17_23_H17_24_H17_26_H17_47_FindEvalTokenSearchScriptPDFCommitAndNFCNFD() throws {
        // H17-24: Actual explicitSearchScript returns false when neither window.showSearch nor window.toggleSearch exists!
        let script = MarkdownWebView.Coordinator.explicitSearchScript
        XCTAssertTrue(script.contains("typeof window.showSearch === 'function'"), "Must check showSearch")
        XCTAssertTrue(script.contains("typeof window.toggleSearch === 'function'"), "Must check toggleSearch")
        XCTAssertTrue(script.contains(": false"), "H17-24: Must return false when neither search API exists")
        XCTAssertFalse(script.contains(", true)"), "H17-24: Must not unconditionally return true via comma operator")

        // Verify in a real headless WKWebView (empty page with neither function) -> evaluates to false!
        let blankWV = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        var evalResult: Any?
        var evalFinished = false
        blankWV.evaluateJavaScript(script) { value, _ in
            evalResult = value
            evalFinished = true
        }
        XCTAssertTrue(waitUntil { evalFinished })
        XCTAssertEqual(evalResult as? Bool, false, "H17-24: Empty page lacking search APIs MUST evaluate to false")

        // H17-23: Late showSearch completion from an older render scope MUST NOT discard a newer render's Find wait!
        let doc = isolation.rootDirectory.appendingPathComponent("h17-23.md")
        try "# Find".write(to: doc, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: doc)
        let wv = ResizableWKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let coord = MarkdownWebView.Coordinator()
        coord.appearancePreferences = isolation.preference
        coord.currentWebView = wv
        coord.seedCommittedRenderForThemeTesting(webView: wv, content: "# Find", fileURL: doc, appearanceMode: .light, resolvedTheme: "default")

        let reqID = DocumentPositionStore.searchRequests.set(.search, for: doc, canonicalPath: canon)
        defer { DocumentPositionStore.searchRequests.discard(for: doc, id: reqID, canonicalPath: canon, allowBlockingResolve: false) }

        var heldFirstEval: ((Any?, Error?) -> Void)?
        var evalCount = 0
        coord.attemptPendingSearch(
            in: wv,
            for: doc,
            requestID: reqID,
            canonicalPath: canon,
            evaluator: { _, cb in
                evalCount += 1
                heldFirstEval = cb
            },
            waitEvaluator: { _, _ in }
        )
        XCTAssertNotNil(heldFirstEval, "First evaluation must be held")

        // Commit a new render scope on the same file and install a new overlay-waiting attempt for the same reqID!
        let newScope = coord.stageDocumentScopeForTesting()
        coord.handleDOMCommittedForTesting(generation: newScope)
        coord.attemptPendingSearch(
            in: wv,
            for: doc,
            requestID: reqID,
            canonicalPath: canon,
            evaluator: { _, cb in
                evalCount += 1
                cb(false, nil) // overlay blocking in newer scope
            },
            waitEvaluator: { _, _ in }
        )
        XCTAssertEqual(evalCount, 2)

        // Now complete the OLD held evaluation (success must be ignored because eval sequence + scope moved on)!
        heldFirstEval?(true, nil)
        XCTAssertEqual(
            DocumentPositionStore.searchRequests.peek(for: doc, canonicalPath: canon, allowBlockingResolve: false)?.id,
            reqID,
            "H17-23: Late Find result from superseded render scope must NOT discard newer scope's pending request"
        )

        // H17-26: Later PDF export B succeeding must NOT retire export A's still-pending `pdf-commit-*` notice!
        let hostWin = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWin.contentView = wv
        let destA = isolation.rootDirectory.appendingPathComponent("out-A.pdf")
        let destB = isolation.rootDirectory.appendingPathComponent("out-B.pdf")
        var completeCommitA: ((Bool) -> Void)?
        var captureAReleased = false
        var exportBFinished = false
        var exportCallIndex = 0
        coord.bindForTesting(webView: wv, fileURL: doc, rendererReady: true)
        coord.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        coord.pdfPrintTimeoutForTesting = 0.08
        coord.pdfPrintOperationRunnerWithCaptureHookForTesting = { _, ticket, onCaptureFinished, completion in
            exportCallIndex += 1
            let callNum = exportCallIndex
            onCaptureFinished()
            if callNum == 1 {
                captureAReleased = true
                completeCommitA = { ok in
                    DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: ok ? .succeeded : .failed)
                    completion(ok)
                }
            } else {
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .succeeded)
                exportBFinished = true
                completion(true)
            }
        }
        coord.exportPDF(webView: wv, to: destA)
        XCTAssertTrue(waitUntil(timeout: 2.0) { captureAReleased && completeCommitA != nil && !wv.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty })
        let noticeCountBeforeB = wv.subviews.compactMap({ $0 as? IncidentNotice }).count
        XCTAssertEqual(noticeCountBeforeB, 1, "Export A slow commit warning must be mounted inline")

        // Export B to a second destination finishes FIRST -> MUST NOT hide Export A's pending commit warning!
        coord.exportPDF(webView: wv, to: destB)
        XCTAssertTrue(waitUntil(timeout: 2.0) { exportBFinished })
        _ = waitUntil(timeout: 0.1) { false }
        XCTAssertEqual(
            wv.subviews.compactMap({ $0 as? IncidentNotice }).count,
            1,
            "H17-26: Export B succeeding first must NOT retire Export A's still-pending commit warning"
        )
        // Now let Export A settle -> its attempt-specific commit notice retires cleanly!
        completeCommitA?(true)
        XCTAssertTrue(waitUntil(timeout: 2.0) { wv.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty })

        // H17-47: Byte-distinct Unicode NFC -> NFD change passes previousContent in BOTH preview and source!
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        XCTAssertEqual(nfc, nfd)
        XCTAssertFalse(nfc.utf8.elementsEqual(nfd.utf8))
        var capturedPreviewScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            capturedPreviewScripts.append(js)
            cb(.success(true))
        }
        coord.seedCommittedRenderForThemeTesting(webView: wv, content: nfc, fileURL: doc, appearanceMode: .light, resolvedTheme: "default")
        coord.render(webView: wv, content: nfd, fileURL: doc, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false)
        XCTAssertTrue(waitUntil(timeout: 2.0) { capturedPreviewScripts.contains { $0.contains("renderMarkdown") } })
        XCTAssertTrue(
            capturedPreviewScripts.contains { $0.contains("renderMarkdown") && $0.contains("\"prevContent\"") && ($0.contains(nfc) || $0.contains("caf\\u00e9")) },
            "H17-47: Preview render of NFC->NFD must include prevContent diff baseline; got \(capturedPreviewScripts)"
        )
    }

    // MARK: - H17-25: Old window coordinator teardown does not discard a newer coordinator's deferred placement

    @MainActor
    func testH17_25_OldCoordinatorTeardownPreservesNewerDeferredPlacement() throws {
        let store = DocumentWindowPlacementStore()
        let urlA = isolation.rootDirectory.appendingPathComponent("a-h17-25.md")
        let urlB = isolation.rootDirectory.appendingPathComponent("b-h17-25.md")
        try "# A".write(to: urlA, atomically: true, encoding: .utf8)
        try "# B".write(to: urlB, atomically: true, encoding: .utf8)
        let canonB = DocumentOpenSupport.canonicalPhysicalPath(for: urlB)

        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let coordA = WindowAccessor.Coordinator()
        coordA.currentFileURL = urlA
        coordA.monitor(window: window, startupPhase: .settled)

        let placementB = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 120, y: 120, width: 700, height: 500), displayID: 1))
        let idB = store.set(placementB, for: urlB, canonicalPath: canonB)

        // Attach coordinator B while window is in full-screen -> placement B is deferred and owned by B!
        let coordB = WindowAccessor.Coordinator()
        coordB.currentFileURL = urlB
        _ = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: urlB,
            canonicalPath: canonB,
            store: store,
            ownerID: coordB.attachmentID,
            fullScreenContextProvider: { _ in true }
        )
        coordB.monitor(window: window, startupPhase: .settled)

        // Now old coordinator A stops monitoring -> MUST NOT discard B's deferred placement!
        coordA.stopMonitoring()
        XCTAssertEqual(
            store.peekID(for: urlB, canonicalPath: canonB, allowBlockingResolve: false),
            idB,
            "H17-25: Old coordinator stopMonitoring must NOT discard newer coordinator's deferred placement"
        )

        // Exit full-screen -> B consumes its placement cleanly!
        let applied = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: urlB,
            canonicalPath: canonB,
            store: store,
            ownerID: coordB.attachmentID,
            fullScreenContextProvider: { _ in false },
            screensProvider: { [.init(id: 1, visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))] }
        )
        XCTAssertNotNil(applied)
        coordB.stopMonitoring()
    }

    // MARK: - H17-27: Missing / failed / malformed TSV status warns explicitly

    func testH17_27_UnavailableTSVStatusEmitsExplicitWarning() {
        let missing = CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: nil, evaluationError: nil, byteTruncated: false, languagePreference: "en")
        XCTAssertTrue(missing?.contains("completeness could not be verified") == true)

        let webKitErr = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: nil,
            evaluationError: NSError(domain: "WKErrorDomain", code: 4),
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertTrue(webKitErr?.contains("completeness could not be verified") == true)

        let malformed = CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["other": 123], evaluationError: nil, byteTruncated: false, languagePreference: "en")
        XCTAssertTrue(malformed?.contains("completeness could not be verified") == true)

        let verifiedUnlimited = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: ["tsvLimited": false, "tsvTruncated": false],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertNil(verifiedUnlimited, "Verified unlimited TSV must not emit false warning")

        let verifiedLimited = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: ["tsvLimited": true, "tsvTruncated": false],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertTrue(verifiedLimited?.contains("limited preview") == true)
    }

    // MARK: - H17-28, H17-29, H17-30: Per-role verification after .all write, strict ledger validation, unified pluginkit parsing

    func testH17_28_H17_29_H17_30_QuickLookRoleVerifyLedgerValidationAndDiagnosticParity() throws {
        let (_, ext) = try makeFakeApp(in: isolation.rootDirectory)

        // H17-28: Setter changes ONLY `.all` while leaving `.viewer` hijacked as self -> must restore `.viewer` individually!
        let ledger28 = isolation.rootDirectory.appendingPathComponent("h17-28.json")
        let payload28: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": ext.path,
            "editorsRestored": false,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "priorPluginElection": "enabled",
            "pluginElectionRollbackState": "not-needed",
            "preEditorRoles": [
                "net.daringfireball.markdown": [
                    "all": "com.editor.A",
                    "viewer": "com.editor.A",
                    "editor": "com.editor.A",
                ]
            ],
        ]
        try JSONSerialization.data(withJSONObject: payload28).write(to: ledger28)
        var liveRoles = QuickLookRegistration.EditorRoleHandlers(
            all: "com.xykong.Markdown",
            viewer: "com.xykong.Markdown",
            editor: "com.editor.A"
        )
        var setRoleCalls: [(LSRolesMask, String)] = []
        let ok28 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger28,
            runner: { _, _ in .init(status: 0, output: "") },
            roleHandlersProvider: { _ in liveRoles },
            setRoleHandlerProvider: { _, role, appID in
                setRoleCalls.append((role, appID))
                if role == .all {
                    // Simulate setter updating ONLY .all while leaving .viewer hijacked!
                    liveRoles = .init(all: appID, viewer: liveRoles.viewer, editor: liveRoles.editor)
                } else if role == .viewer {
                    liveRoles = .init(all: liveRoles.all, viewer: appID, editor: liveRoles.editor)
                }
                return noErr
            },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
        )
        XCTAssertTrue(ok28)
        XCTAssertEqual(liveRoles.viewer, "com.editor.A", "H17-28: Still-hijacked .viewer role must be restored individually after .all write")
        XCTAssertTrue(setRoleCalls.contains { $0.0 == .viewer && $0.1 == "com.editor.A" })

        // H17-29: Incomplete active records missing required fields MUST remain unresolved & intact!
        let incompleteCases: [[String: Any]] = [
            [
                "schemaVersion": 2,
                "transactionID": UUID().uuidString,
                "transactionState": "active",
                "wrotePluginElection": true,
                "pluginElectionRollbackState": "pending",
                // missing priorPluginElection!
            ],
            [
                "schemaVersion": 2,
                "transactionID": UUID().uuidString,
                "transactionState": "active",
                "editorsRestored": false,
                // missing BOTH preEditorRoles and preEditors!
            ],
            [
                "schemaVersion": 2,
                "transactionID": UUID().uuidString,
                "transactionState": "unknown-future-state",
            ],
        ]
        for (idx, badRecord) in incompleteCases.enumerated() {
            let badURL = isolation.rootDirectory.appendingPathComponent("h17-29-bad-\(idx).json")
            try JSONSerialization.data(withJSONObject: badRecord).write(to: badURL)
            let reconciled = QuickLookRegistration.reconcileInterruptedGUILedger(
                at: badURL,
                runner: { _, _ in .init(status: 0, output: "") },
                orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) }
            )
            XCTAssertFalse(reconciled, "H17-29 case \(idx): Incomplete active record MUST NOT be marked committed/retired")
            XCTAssertTrue(FileManager.default.fileExists(atPath: badURL.path), "Incomplete ledger must stay preserved on disk")
        }

        // H17-30: Conflicting `+`/`-` AND unversioned tab/space rows agree between classifyPluginElection & registrationSummary!
        let conflictingOutput = "+ \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n- \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        XCTAssertEqual(QuickLookRegistration.classifyPluginElection(conflictingOutput, expectedExtension: ext), "ambiguous")
        let conflictSummary = QuickLookRegistration.registrationSummary(conflictingOutput, expectedExtension: ext)
        XCTAssertEqual(conflictSummary["installedCopyEnabled"], "false", "H17-30: Conflicting +/- must NOT report installedCopyEnabled=true")
        XCTAssertEqual(conflictSummary["installedCopyElection"], "ambiguous")

        let unversionedOutput = "+ \(QuickLookRegistration.identifier)\t\(ext.path)\n"
        XCTAssertEqual(QuickLookRegistration.classifyPluginElection(unversionedOutput, expectedExtension: ext), "enabled")
        let unversionedSummary = QuickLookRegistration.registrationSummary(unversionedOutput, expectedExtension: ext)
        XCTAssertEqual(unversionedSummary["registeredCopies"], "1", "H17-30: Unversioned row must be parsed identically")
        XCTAssertEqual(unversionedSummary["installedCopyEnabled"], "true")

        // Failed pluginkit query stays inconclusive in diagnosticSummary!
        let failedDiag = QuickLookRegistration.diagnosticSummary(
            appURL: ext.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(),
            runner: { exec, _ in
                if exec.hasSuffix("pluginkit") {
                    return .init(status: 1, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
                }
                return .init(status: 0, output: "")
            },
            orderProvider: { [] },
            editorProvider: { _ in nil },
            defaultsStore: isolation.defaults
        )
        XCTAssertTrue(failedDiag.contains("- registrationQuery: failed"))
        XCTAssertTrue(failedDiag.contains("- installedCopyEnabled: unknown"))
    }

    // MARK: - H17-31: Hidden QuickLookSelfTest runs all 8 polls without cancelling as user close

    @MainActor
    func testH17_31_HiddenQuickLookSelfTestExercisesAllPollsAndDistinguishesOutcomes() async throws {
        let fakeExec = isolation.rootDirectory.appendingPathComponent("MarkdownPreview")
        try Data().write(to: fakeExec)

        // 1. All 8 queries fail -> .evidenceUnavailable (NOT .cancelled on poll 1!)
        var failPolls = 0
        let testFail = QuickLookSelfTest()
        testFail.defaultsStoreForTesting = isolation.defaults
        testFail.pollDelayForTesting = 0.002
        testFail.extensionInfoProviderForTesting = { (fakeExec, "1.0", "1") }
        testFail.logQueryRunnerForTesting = { _ in
            failPolls += 1
            return RegistrationCommandResult(status: -1, output: "")
        }
        let outcomeFail = await withCheckedContinuation { cont in
            testFail.startWithOutcome { cont.resume(returning: $0) }
        }
        XCTAssertEqual(outcomeFail, .evidenceUnavailable)
        XCTAssertEqual(failPolls, 8, "Hidden self-test must run all 8 polls instead of cancelling due to !isVisible")

        // 2. All 8 queries succeed with empty valid JSON -> .unconfirmed!
        var emptyPolls = 0
        let testEmpty = QuickLookSelfTest()
        testEmpty.defaultsStoreForTesting = isolation.defaults
        testEmpty.pollDelayForTesting = 0.002
        testEmpty.extensionInfoProviderForTesting = { (fakeExec, "1.0", "1") }
        testEmpty.logQueryRunnerForTesting = { _ in
            emptyPolls += 1
            return RegistrationCommandResult(status: 0, output: "[]")
        }
        let outcomeEmpty = await withCheckedContinuation { cont in
            testEmpty.startWithOutcome { cont.resume(returning: $0) }
        }
        XCTAssertEqual(outcomeEmpty, .unconfirmed)
        XCTAssertEqual(emptyPolls, 8)

        // 3. Explicit user close -> .cancelled!
        let testCancel = QuickLookSelfTest()
        testCancel.defaultsStoreForTesting = isolation.defaults
        testCancel.pollDelayForTesting = 0.2
        testCancel.extensionInfoProviderForTesting = { (fakeExec, "1.0", "1") }
        testCancel.logQueryRunnerForTesting = { _ in RegistrationCommandResult(status: 0, output: "[]") }
        let outcomeCancel = await withCheckedContinuation { cont in
            testCancel.startWithOutcome { cont.resume(returning: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                testCancel.simulateUserWindowCloseForTesting()
            }
        }
        XCTAssertEqual(outcomeCancel, .cancelled)
    }

    // MARK: - H17-32, H17-33, H17-34: Deferred close during spill retry, live spill label localization, oversized alert Report button

    @MainActor
    func testH17_32_H17_33_H17_34_RetryDeferredCloseLocalizationAndOversizedReportButton() throws {
        // H17-32 & H17-33: Unreadable spill banner localizes live AND close requested during retry settles cleanly!
        let incident = ErrorFeedback.capture(.general, stage: "h17-32-33")
        let id = incident.id
        let spillFile = try writeSpillJSON(filename: "\(id.uuidString).json", sampleText: "retry-sample")
        let readLock = NSLock()
        var retryEnteredFlag = false
        let releaseRetry = DispatchSemaphore(value: 0)
        defer { releaseRetry.signal() }
        var enumAttempt = 0
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in
            throw CocoaError(.fileReadUnknown)
        }
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            enumAttempt += 1
            if enumAttempt == 1 {
                return [(url: spillFile, mtime: Date(), size: 128)]
            }
            if enumAttempt == 2 {
                readLock.lock(); retryEnteredFlag = true; readLock.unlock()
                _ = releaseRetry.wait(timeout: .now() + 5)
                // File disappeared before retry settled -> absent spill resumes deferred close cleanly!
                try? FileManager.default.removeItem(at: spillFile)
            }
            return []
        }

        let win = FeedbackMaterialWindow(IncidentDraft(incident))
        win.loadWindow()
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })

        // H17-33: Switch language to Arabic -> spillRecoveryLabel MUST re-localize immediately!
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        LocalizationManager.apply(languageCode: "en")
        win.applyLocalization()
        let englishLabel = win.spillRecoveryLabelTextForTesting
        isolation.preference.uiLanguage = "ar"
        LocalizationManager.apply(languageCode: "ar")
        defer {
            isolation.preference.uiLanguage = "en"
            LocalizationManager.apply(languageCode: "en")
        }
        win.applyLocalization()
        XCTAssertNotEqual(win.spillRecoveryLabelTextForTesting, englishLabel, "H17-33: Spill recovery label must update on live language switch")
        isolation.preference.uiLanguage = "en"
        LocalizationManager.apply(languageCode: "en")
        win.applyLocalization()

        // H17-32: Click retry, then request close while retry is in flight -> resumes close cleanly!
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil {
            readLock.lock(); defer { readLock.unlock() }; return retryEnteredFlag
        })
        XCTAssertFalse(win.windowShouldClose(try XCTUnwrap(win.window)), "Close must defer while retry is reading")
        releaseRetry.signal()
        XCTAssertTrue(waitUntil { win.isClosedForTesting }, "H17-32: Deferred close during spill retry must resume and close cleanly")
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil

        // H17-34: Oversized-save alert includes direct "Report This Problem" button honoring unchecked diagnostics!
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }

        let win34 = FeedbackMaterialWindow(IncidentDraft(ErrorFeedback.capture(.general, stage: "h17-34")))
        win34.loadWindow()
        XCTAssertTrue(waitUntil { win34.hasCompletedInitialSpillProbeForTesting })
        win34.setEditorTextForTesting(String(repeating: "R", count: 2_000))

        var alertButtons: [String] = []
        var inspectedDraft: IncidentDraft?
        var reportedDraft: IncidentDraft?
        win34.failureReportHandler = { d, _ in reportedDraft = d }
        FeedbackMaterialWindow.oversizedCloseAlertPresenterForTesting = { alert, draft in
            inspectedDraft = draft
            alertButtons = alert.buttons.map(\.title)
            // Uncheck Include diagnostics in real accessory controls!
            if let controls = alert.accessoryView as? IncidentFeedbackControls,
               let checkbox = controls.arrangedSubviews.compactMap({ $0 as? NSButton }).first(where: {
                   $0.title == ErrorFeedback.text("Include diagnostics")
               }) {
                checkbox.performClick(nil)
            }
            let reportIdx = alert.buttons.firstIndex { $0.title == ErrorFeedback.text("Report This Problem") } ?? 0
            return NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + reportIdx)
        }

        XCTAssertFalse(win34.windowShouldClose(try XCTUnwrap(win34.window)))
        XCTAssertTrue(waitUntil { reportedDraft != nil })
        XCTAssertTrue(alertButtons.contains(ErrorFeedback.text("Report This Problem")), "H17-34: Oversized close alert must include Report This Problem button")
        XCTAssertTrue(reportedDraft === inspectedDraft, "H17-34: Report button must pass the exact configured IncidentDraft")
        XCTAssertEqual(reportedDraft?.includeDiagnostics, false, "H17-34: Report button must honor unchecked diagnostics")
        XCTAssertFalse(win34.isClosedForTesting, "H17-34: Clicking Report This Problem keeps materials editor open")
    }

    // MARK: - H17-42: Open Recent disambiguates colliding filenames while keeping unique filenames short

    func testH17_42_OpenRecentDisambiguatesCollidingFilenames() {
        let readmeA = URL(fileURLWithPath: "/Users/dev/alpha/README.md")
        let readmeB = URL(fileURLWithPath: "/Users/dev/beta/README.md")
        let uniqueDoc = URL(fileURLWithPath: "/Users/dev/gamma/CHANGELOG.md")
        let nestedA = URL(fileURLWithPath: "/Users/dev/org1/docs/GUIDE.md")
        let nestedB = URL(fileURLWithPath: "/Users/dev/org2/docs/GUIDE.md")

        let titles = RecentDocumentCommands.displayTitles(for: [readmeA, readmeB, uniqueDoc, nestedA, nestedB])
        XCTAssertEqual(titles[uniqueDoc], "CHANGELOG.md", "Unique filename stays short")
        XCTAssertEqual(titles[readmeA], "README.md — alpha")
        XCTAssertEqual(titles[readmeB], "README.md — beta")
        XCTAssertEqual(titles[nestedA], "GUIDE.md — org1/docs")
        XCTAssertEqual(titles[nestedB], "GUIDE.md — org2/docs")
    }

    // MARK: - H17-43: Welcome brings existing fallback Settings window directly to front on second click

    @MainActor
    func testH17_43_WelcomeBringsExistingFallbackSettingsWindowForwardOnSecondClick() {
        let welcomeWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let fallbackWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)

        let manager = SettingsWindowManager()
        var currentKey: NSWindow? = welcomeWindow
        var presentedCount = 0
        var createdCount = 0

        manager.activateApp = {}
        manager.keyWindowProvider = { currentKey }
        manager.performCmdComma = { false }
        manager.sendActionHandler = { _ in false }
        manager.performSettingsMenuItemHandler = { false }
        manager.scheduleFollowUp = { _, work in work() }
        manager.createFallbackWindow = {
            createdCount += 1
            return fallbackWindow
        }
        manager.presentFallbackWindow = { win in
            XCTAssertTrue(win === fallbackWindow)
            presentedCount += 1
            currentKey = win
        }

        // First click: native settings actions fail -> creates & presents fallback window.
        manager.show()
        XCTAssertEqual(createdCount, 1)
        XCTAssertEqual(presentedCount, 1)

        // Focus returns to Welcome while fallback remains visible in the background.
        currentKey = welcomeWindow

        // Second click: MUST bring existing fallback window forward directly (not skip via cached visibility)!
        manager.show()
        XCTAssertEqual(createdCount, 1, "Must reuse existing fallback window")
        XCTAssertEqual(presentedCount, 2, "Second click must bring existing fallback Settings window to front")
        XCTAssertTrue(currentKey === fallbackWindow)
    }
}

private final class R17FailingURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }
    override func stopLoading() {}
}

private final class R17RateLimitURLProtocol: URLProtocol {
    static var resetAt: Int = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: 429,
            httpVersion: nil,
            headerFields: ["X-RateLimit-Reset": String(Self.resetAt)]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"message\":\"API rate limit exceeded\"}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
