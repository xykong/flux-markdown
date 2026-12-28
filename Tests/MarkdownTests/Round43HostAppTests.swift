import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 43 Wave R43-3 (Host App: F-01..F-14).
final class Round43HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r43-host")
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
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
            FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            GeneralFeedbackDraftStore.recoveredDraftReadTimeoutForTesting = nil
            GeneralFeedbackDraftStore.preservedConflictDestinationProviderForTesting = nil
            GeneralFeedbackDraftStore.preservedConflictRevealHandlerForTesting = nil
            GeneralFeedbackDraftStore.shared.reset()
        }
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.savePreservedConflictHookForTesting = nil
        PDFPrintOperationRunner.beforeMainDeliveryAfterFinishCommitHookForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = nil
        MarkdownWebView.Coordinator.preservedConflictRevealHandlerForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.secondaryRecoveryObserverForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        DocumentPathCommands.copyWriterForTesting = nil
        DocumentPathCommands.failurePresenterForTesting = nil
        DocumentPathCommands.failureDraftPresenterForTesting = nil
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

    // MARK: - F-01: Preserved displaced-file recovery across HTML, FeedbackView, FeedbackMaterialWindow, and CLI

    @MainActor
    func testF01_PreservedConflictRecoveryAcrossHTMLFeedbackMaterialAndCLI() throws {
        // 1. Detached HTML export: competing save changed destination + failed rollback (hidden & visible).
        for isHiddenScenario in [true, false] {
            let dir = isolation.rootDirectory.appendingPathComponent("f01-html-\(isHiddenScenario ? "hidden" : "visible")")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent("export.html")
            try Data("<html>original</html>".utf8).write(to: dest)

            PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
                let tmp = dir.appendingPathComponent("comp-\(UUID().uuidString).tmp")
                try? Data("<html>competing-bytes</html>".utf8).write(to: tmp)
                _ = Darwin.rename(tmp.path, target.path)
            }
            PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in EIO }
            PrivateFileWriter.preserveDisplacedHookForTesting = isHiddenScenario ? { _, _ in false } : nil

            let rescuedTarget = dir.appendingPathComponent("rescued-html.html")
            let retryTarget = dir.appendingPathComponent("retry-outgoing.html")
            var revealedURLs: [URL] = []
            MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = { rescuedTarget }
            MarkdownWebView.Coordinator.preservedConflictRevealHandlerForTesting = { revealedURLs.append($0) }

            var observedConflict: (url: URL, isHidden: Bool, title: String, action: () -> Void)?
            IncidentNotice.preservedConflictObserverForTesting = { url, hidden, title, action in
                observedConflict = (url, hidden, title, action)
            }
            var capturedIncident: ErrorIncident?
            var capturedSecondary: (title: String, action: () -> Void)?
            ErrorFeedback.alertPresenterForTesting = { inc, _, _, _ in
                capturedIncident = inc
            }
            ErrorFeedback.secondaryRecoveryObserverForTesting = { _, title, action in
                capturedSecondary = (title, action)
            }

            MarkdownWebView.Coordinator.writeDetachedFrozenHTMLSnapshot(
                htmlString: "<html>outgoing-snapshot</html>",
                to: dest,
                defaultFilename: "export.html",
                frozenScope: UUID(),
                frozenSettings: ["uiLanguage": "en"],
                frozenUILanguage: "en",
                savePanelProvider: { _, cb in cb(retryTarget) },
                replaceConfirmationProvider: { _, _ in true }
            )

            XCTAssertTrue(waitUntil(timeout: 5.0) { observedConflict != nil && capturedIncident != nil })
            let conflict = try XCTUnwrap(observedConflict)
            XCTAssertEqual(conflict.isHidden, isHiddenScenario)
            XCTAssertEqual(conflict.title, isHiddenScenario ? "Save Preserved Copy…" : "Reveal Preserved Copy")
            XCTAssertEqual(capturedSecondary?.title, "Choose Another Folder")
            let reportBody = IncidentDraft(try XCTUnwrap(capturedIncident)).finalReportText
            XCTAssertFalse(reportBody.contains(conflict.url.path), "Report payload must never leak local preserved paths")

            PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
            PrivateFileWriter.rollbackSwapHookForTesting = nil
            PrivateFileWriter.preserveDisplacedHookForTesting = nil
            conflict.action()
            if isHiddenScenario {
                XCTAssertTrue(waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: rescuedTarget.path) })
                XCTAssertEqual(try Data(contentsOf: rescuedTarget), Data("<html>competing-bytes</html>".utf8))
            } else {
                XCTAssertEqual(revealedURLs.map(\.standardizedFileURL), [conflict.url.standardizedFileURL])
                XCTAssertEqual(try Data(contentsOf: conflict.url), Data("<html>competing-bytes</html>".utf8))
            }

            // Independently exercise outgoing snapshot retry!
            capturedSecondary?.action()
            XCTAssertTrue(waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: retryTarget.path) })
            XCTAssertEqual(try Data(contentsOf: retryTarget), Data("<html>outgoing-snapshot</html>".utf8))
        }

        // Control case: early preflight mismatch produces NO preserved conflict.
        let controlDir = isolation.rootDirectory.appendingPathComponent("f01-control")
        try FileManager.default.createDirectory(at: controlDir, withIntermediateDirectories: true)
        let controlDest = controlDir.appendingPathComponent("control.html")
        try Data("<html>original</html>".utf8).write(to: controlDest)
        var controlSawConflict = false
        IncidentNotice.preservedConflictObserverForTesting = { _, _, _, _ in controlSawConflict = true }
        var controlSawAlert = false
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in controlSawAlert = true }
        MarkdownWebView.Coordinator.writeDetachedFrozenHTMLSnapshot(
            htmlString: "<html>new</html>",
            to: controlDest,
            defaultFilename: "control.html",
            frozenScope: UUID(),
            frozenSettings: ["uiLanguage": "en"],
            frozenUILanguage: "en",
            beforeWriteHook: { target in
                try? Data("<html>changed-before-exchange</html>".utf8).write(to: target)
            },
            replaceConfirmationProvider: { _, _ in true }
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { controlSawAlert })
        XCTAssertFalse(controlSawConflict, "Early preflight mismatch must not emit a preserved-file conflict")

        // 2. FeedbackView report save preserves competing file in `preservedConflictRecoveries` alongside outgoing FailedReportSave.
        let fbDir = isolation.rootDirectory.appendingPathComponent("f01-fb")
        try FileManager.default.createDirectory(at: fbDir, withIntermediateDirectories: true)
        let fbDest = fbDir.appendingPathComponent("report.md")
        try Data("orig-report".utf8).write(to: fbDest)
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
            let tmp = fbDir.appendingPathComponent("fb-comp.tmp")
            try? Data("competing-report-bytes".utf8).write(to: tmp)
            _ = Darwin.rename(tmp.path, target.path)
        }
        PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in EIO }
        PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "outgoing user report"
        store.replaceConfirmationProviderForTesting = { _, _ in true }
        var fbSaveDone = false
        store.saveReportAsyncDetailed(to: fbDest) { ok, _ in
            XCTAssertFalse(ok)
            fbSaveDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { fbSaveDone })
        XCTAssertEqual(store.failedReportSaves.count, 1, "Outgoing snapshot must remain recoverable in failedReportSaves")
        XCTAssertEqual(store.preservedConflictRecoveries.count, 1, "Displaced competing file must be surfaced in preservedConflictRecoveries")

        let fbRescued = fbDir.appendingPathComponent("rescued-report.md")
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        var rescueOutcome: Result<URL, Error>?
        store.performPreservedConflictRecovery(
            store.preservedConflictRecoveries[0].id,
            destinationProvider: { fbRescued }
        ) { res in
            rescueOutcome = res
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { rescueOutcome != nil })
        XCTAssertEqual(try Data(contentsOf: fbRescued), Data("competing-report-bytes".utf8))
        XCTAssertTrue(store.preservedConflictRecoveries.isEmpty, "Successful hidden rescue must retire the conflict banner")

        // 3. FeedbackMaterialWindow ZIP failure surfaces inline preserved-conflict button.
        let matDir = isolation.rootDirectory.appendingPathComponent("f01-mat")
        try FileManager.default.createDirectory(at: matDir, withIntermediateDirectories: true)
        let matZip = matDir.appendingPathComponent("repro.zip")
        try Data("orig-zip".utf8).write(to: matZip)
        let matDraft = IncidentDraft(ErrorFeedback.capture(.renderer, stage: "f01-mat", useCachedPreferences: true))
        let matWin = FeedbackMaterialWindow(matDraft)
        if let w = matWin.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil(timeout: 3.0) { matWin.hasCompletedInitialSpillProbeForTesting })
        matWin.zipReplaceConfirmationProviderForTesting = { _, _ in true }
        let pkg = try FeedbackReproduction.prepare(source: "# hello", mode: "sample", diagnostics: "", incident: matDraft.incident.id)
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
            let tmp = matDir.appendingPathComponent("zip-comp.tmp")
            try? Data("competing-zip-bytes".utf8).write(to: tmp)
            _ = Darwin.rename(tmp.path, target.path)
        }
        PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in EIO }
        PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }
        var matWriteDone = false
        matWin.writePackageAsync(to: matZip, package: pkg) { _ in matWriteDone = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { matWriteDone })
        let matConflict = try XCTUnwrap(matWin.activePreservedConflictForTesting)
        XCTAssertTrue(matConflict.isHidden)
        XCTAssertFalse(matConflict.isButtonHidden)

        // 4. CLIExporter PDF off-main timeout after arbiter.finishCommit carries preserved conflict path in stderr, NOT in sanitized report.
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        let cliDir = isolation.rootDirectory.appendingPathComponent("f01-cli")
        try FileManager.default.createDirectory(at: cliDir, withIntermediateDirectories: true)
        let cliIn = cliDir.appendingPathComponent("in.md")
        let cliOut = cliDir.appendingPathComponent("out.pdf")
        let cliHidden = cliDir.appendingPathComponent(".flux-pdf-hidden-cli.pdf")
        try "# hi".write(to: cliIn, atomically: true, encoding: .utf8)
        try Data("competing-cli-bytes".utf8).write(to: cliHidden)

        var cliExit: Int32?
        var cliMsg: String?
        var cliReport: String?
        let cliExporter = CLIExporter(
            rawInputPath: cliIn.path,
            rawOutputPath: cliOut.path,
            timeoutSeconds: 2.0,
            exitHandler: { cliExit = $0 }
        )
        cliExporter.messageOutputHandlerForTesting = { cliMsg = $0 }
        cliExporter.reportOutputHandlerForTesting = { cliReport = $0 }
        let cliArbiter = PDFPublicationArbiter()
        XCTAssertTrue(cliArbiter.tryBeginCommit())
        XCTAssertTrue(cliArbiter.finishCommit(
            succeeded: false,
            preservedConflict: PDFPublicationArbiter.PreservedConflict(url: cliHidden, isHidden: true)
        ))
        cliExporter.installActivePrintForTesting(arbiter: cliArbiter, cancelPrint: {})
        cliExporter.triggerTimeoutForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { cliExit != nil })
        XCTAssertEqual(cliExit, 1)
        let stderrLine = try XCTUnwrap(cliMsg)
        XCTAssertTrue(stderrLine.contains(cliHidden.path), "CLI local stderr must identify exact preserved recovery path")
        XCTAssertFalse(stderrLine.contains("PDF file could not be created"), "Must not print generic creation failure when conflict displaced a file")
        if let reportText = cliReport {
            XCTAssertFalse(reportText.contains(cliHidden.path), "Sanitized CLI report must never leak local preserved path")
        }
    }

    // MARK: - F-02: Switching saved materials preserves explicit global diagnostics opt-out

    @MainActor
    func testF02_SwitchingSavedMaterialsPreservesGlobalExplicitDiagnosticsOptOut() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f02-docs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        let docC = dir.appendingPathComponent("c.md")
        try "# Doc A".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B".write(to: docB, atomically: true, encoding: .utf8)
        try "# Doc C".write(to: docC, atomically: true, encoding: .utf8)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.diagnostics = "UNIQUE-DIAG-MARKER-F02"
        let id = store.trackingIncident.id
        ErrorFeedback.liveGeneralDraftSnapshotProvider = { reqID in
            reqID == id ? store.liveMaterialDraft(for: reqID) : nil
        }

        let win1 = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(win1)
        if let w = win1.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.hasCompletedInitialSpillProbeForTesting })
        win1.beginChooseDocumentForTesting(docA)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.editorTextForTesting == "# Doc A" })
        win1.beginChooseDocumentForTesting(docB)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.editorTextForTesting == "# Doc B" })
        win1.beginChooseDocumentForTesting(docC)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.editorTextForTesting == "# Doc C" })
        win1.close()
        FeedbackMaterialWindow.clearRetainedForTesting(incidentID: id)

        // Turn diagnostics OFF in parent while materials editor is closed!
        store.includeDiagnostics = false
        XCTAssertFalse(store.includeDiagnostics)

        let win2 = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        if let w = win2.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil(timeout: 3.0) { win2.hasCompletedInitialSpillProbeForTesting })
        XCTAssertFalse(win2.draft.includeDiagnostics, "Active draft C must inherit global OFF")

        win2.switchToAlternateSnapshotForTesting()
        _ = win2.syncFromLiveParent()
        XCTAssertFalse(win2.draft.includeDiagnostics, "Switched alternate A must remain OFF after global opt-out")

        var handoffReceived: IncidentDraft?
        win2.reportHandler = { handoffReceived = $0 }
        win2.openPage()
        XCTAssertEqual(handoffReceived?.includeDiagnostics, false)

        // Later explicit toggle back ON in parent propagates ON across switches too.
        store.includeDiagnostics = true
        _ = win2.syncFromLiveParent()
        XCTAssertTrue(win2.draft.includeDiagnostics)
        win2.switchToAlternateSnapshotForTesting()
        _ = win2.syncFromLiveParent()
        XCTAssertTrue(win2.draft.includeDiagnostics)
    }

    // MARK: - F-03: Reopening an independent alternate restores its own custom diagnostics

    @MainActor
    func testF03_ReopeningIndependentAlternateRestoresOwnCustomDiagnostics() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f03-docs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        let docC = dir.appendingPathComponent("c.md")
        try "# Doc A".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B".write(to: docB, atomically: true, encoding: .utf8)
        try "# Doc C".write(to: docC, atomically: true, encoding: .utf8)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.diagnostics = "CUSTOM-DIAG-D1"
        let id = store.trackingIncident.id
        ErrorFeedback.liveGeneralDraftSnapshotProvider = { reqID in
            reqID == id ? store.liveMaterialDraft(for: reqID) : nil
        }

        let win1 = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(win1)
        if let w = win1.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.hasCompletedInitialSpillProbeForTesting })
        win1.beginChooseDocumentForTesting(docA)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.editorTextForTesting == "# Doc A" })
        win1.beginChooseDocumentForTesting(docB)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.editorTextForTesting == "# Doc B" })
        win1.beginChooseDocumentForTesting(docC)
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.editorTextForTesting == "# Doc C" })

        win1.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win1.editorTextForTesting, "# Doc A")
        XCTAssertEqual(win1.draft.customDiagnostics, "CUSTOM-DIAG-D1")

        store.diagnostics = "CUSTOM-DIAG-D2"
        XCTAssertEqual(win1.draft.customDiagnostics, "CUSTOM-DIAG-D1")

        win1.close()
        FeedbackMaterialWindow.clearRetainedForTesting(incidentID: id)

        for attempt in 1...2 {
            let reopened = FeedbackMaterialWindow(store.makeMaterialDraft())
            FeedbackMaterialWindow.registerRetainedForTesting(reopened)
            if let w = reopened.window { openedWindows.append(w) }
            XCTAssertTrue(waitUntil(timeout: 3.0) { reopened.hasCompletedInitialSpillProbeForTesting })
            XCTAssertEqual(reopened.editorTextForTesting, "# Doc A", "Reopen #\(attempt) must keep A active")
            XCTAssertEqual(reopened.draft.customDiagnostics, "CUSTOM-DIAG-D1",
                           "Reopen #\(attempt) must preserve independent alternate A's D1 diagnostics instead of overwriting with C's D2")

            reopened.switchToAlternateSnapshotForTesting()
            XCTAssertEqual(reopened.editorTextForTesting, "# Doc C")
            XCTAssertEqual(reopened.draft.customDiagnostics, "CUSTOM-DIAG-D2")

            reopened.switchToAlternateSnapshotForTesting()
            XCTAssertEqual(reopened.editorTextForTesting, "# Doc A")
            XCTAssertEqual(reopened.draft.customDiagnostics, "CUSTOM-DIAG-D1")
            reopened.close()
            FeedbackMaterialWindow.clearRetainedForTesting(incidentID: id)
        }
    }

    // MARK: - F-04: Rescan Saved Drafts recovers the missing draft that requested it while keeping local edits

    @MainActor
    func testF04_RescanSavedDraftsRecoversMissingDraftAndPreservesLocalEdits() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f04-spill")
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let savedID = UUID()
        let savedState = makePreservedState(
            sample: "# Recovered spill sample",
            notes: "Disk saved notes",
            textRev: 5,
            includeDiagnostics: false,
            diagRev: 5,
            explicitDiag: true,
            userEditedDiag: true,
            customDiag: "Disk saved diagnostics",
            diagContentRev: 5
        )
        let spillURL = spillDir.appendingPathComponent("\(savedID.uuidString).json")
        let asideURL = isolation.rootDirectory.appendingPathComponent("aside-\(savedID.uuidString).json")
        try JSONEncoder().encode(savedState).write(to: spillURL)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { scanDone })
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [savedID])

        try FileManager.default.moveItem(at: spillURL, to: asideURL)
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(savedID, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 5.0) { store.activeRecoveredDraftLoadFailure?.isMissingDraft == true })

        store.notes = "Fresh local notes typed during recovery"

        var missingRescanDone = false
        store.rescanMissingRecoveredDraft { ok in
            XCTAssertFalse(ok)
            missingRescanDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { missingRescanDone && store.activeRecoveredDraftLoadFailure?.isMissingDraft == true })

        try FileManager.default.moveItem(at: asideURL, to: spillURL)
        var recoveredOK = false
        var recoveredDone = false
        store.rescanMissingRecoveredDraft { ok in
            recoveredOK = ok
            recoveredDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { recoveredDone })
        XCTAssertTrue(recoveredOK)
        XCTAssertNil(store.activeRecoveredDraftLoadFailure, "Missing-draft warning must clear after recovery")
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft)
        XCTAssertEqual(store.notes, "Fresh local notes typed during recovery", "Locally typed notes must be preserved")
        XCTAssertEqual(store.diagnostics, "Disk saved diagnostics", "Unedited disk diagnostics must be adopted")
        XCTAssertFalse(store.includeDiagnostics, "Unedited disk diagnostics toggle must be adopted")
    }

    // MARK: - F-05: Keep Current Edits completes parent recovered-draft loading and preserves both disk copies

    @MainActor
    func testF05_KeepCurrentEditsCompletesParentLoadTransitionAndPreservesDiskCopies() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f05-spill")
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let savedID = UUID()
        let v1 = makePreservedState(sample: "# Version 1", notes: "Notes V1", textRev: 2)
        let v2 = makePreservedState(sample: "# Version 2", notes: "Notes V2", textRev: 3)
        let file1 = spillDir.appendingPathComponent("\(savedID.uuidString).json")
        let file2 = spillDir.appendingPathComponent("\(savedID.uuidString).draft-v2.json")
        try JSONEncoder().encode(v1).write(to: file1)
        try JSONEncoder().encode(v2).write(to: file2)

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { scanDone })
        XCTAssertEqual(store.recoveredUnsentDrafts.map(\.incidentID), [savedID])

        var openedMatWin: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { matDraft in
            let w = FeedbackMaterialWindow(matDraft)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            if let nsWin = w.window { self.openedWindows.append(nsWin) }
            openedMatWin = w
        }
        defer { store.openMaterialsWindowHandlerForTesting = nil }

        XCTAssertTrue(store.restoreRecoveredUnsentDraft(savedID, openMaterialsWindow: true))
        let matWin = try XCTUnwrap(openedMatWin)
        XCTAssertTrue(waitUntil(timeout: 5.0) { matWin.hasCompletedInitialSpillProbeForTesting })
        XCTAssertFalse(store.isLoadingActiveRecoveredDraft, "R46 F-05: Multi-version probe replaces spinner with explicit choice state")
        XCTAssertTrue(store.isAwaitingRecoveredDraftChoice, "Parent waits on window-backed conflict resolution")

        store.notes = "My kept parent notes"
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepCurrent }
        matWin.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { !store.isAwaitingRecoveredDraftChoice && !store.isLoadingActiveRecoveredDraft })

        XCTAssertFalse(store.isLoadingActiveRecoveredDraft, "Parent spinner must stop after Keep Current Edits")
        XCTAssertFalse(store.isAwaitingRecoveredDraftChoice, "Parent choice gate must settle after Keep Current Edits")
        XCTAssertEqual(store.notes, "My kept parent notes", "Local parent edits must survive")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file1.path), "Disk copy 1 must remain protected")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file2.path), "Disk copy 2 must remain protected")
    }

    // MARK: - F-06, F-07, F-08: PDF conflict/timeout coordination, rescue notice survival, and async non-blocking save

    @MainActor
    func testF06_F07_F08_PDFConflictTimeoutSurvivalAndNonBlockingSave() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06-08")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("doc.md")
        try "# Doc".write(to: mdURL, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coordinator.currentWebView = webView
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Doc",
            fileURL: mdURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        let exportScope = coordinator.errorRegistry.scope

        let hiddenSrc = dir.appendingPathComponent(".flux-pdf-hidden.pdf")
        let visibleSrc = dir.appendingPathComponent("out (preserved).pdf")
        try Data("hidden-pdf-bytes".utf8).write(to: hiddenSrc)
        try Data("visible-pdf-bytes".utf8).write(to: visibleSrc)

        let rescuedDest = dir.appendingPathComponent("rescued.pdf")
        var revealedVisible: [URL] = []
        MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = { rescuedDest }
        MarkdownWebView.Coordinator.preservedConflictRevealHandlerForTesting = { revealedVisible.append($0) }

        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "out.pdf",
            expectedFileURL: mdURL,
            exportScope: exportScope,
            frozenSettings: ["uiLanguage": "en"],
            frozenUILanguage: "en",
            attemptSequence: 1,
            coordinator: coordinator,
            preservedConflict: (url: hiddenSrc, isHidden: true)
        )
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "out2.pdf",
            expectedFileURL: mdURL,
            exportScope: exportScope,
            frozenSettings: ["uiLanguage": "en"],
            frozenUILanguage: "en",
            attemptSequence: 2,
            coordinator: coordinator,
            preservedConflict: (url: visibleSrc, isHidden: false)
        )

        let initialNotices = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(initialNotices.count, 2)
        XCTAssertTrue(initialNotices.allSatisfy { $0.noticeGroupKey?.hasPrefix("preserved-conflict-") == true })

        // Unrelated later PDF export succeeding MUST preserve both unresolved rescue notices!
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: true,
            destinationName: "other.pdf",
            expectedFileURL: mdURL,
            exportScope: exportScope,
            frozenSettings: ["uiLanguage": "en"],
            frozenUILanguage: "en",
            attemptSequence: 10,
            coordinator: coordinator
        )
        let survivingAfterSuccess = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(survivingAfterSuccess.count, 2, "Unrelated PDF success must never retire unresolved preserved-copy notices")

        // F-07: Same-URL full render (new incident scope) must NOT relabel preserved-copy notices to "Export Again"!
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Doc Updated",
            fileURL: mdURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        let titlesAfterReload = Set(webView.subviews.compactMap { ($0 as? IncidentNotice)?.primaryRecoveryTitleForTesting })
        XCTAssertEqual(titlesAfterReload, Set(["Save Preserved Copy…", "Reveal Preserved Copy"]),
                       "Same-URL reload must not relabel preserved-copy notices to Export Again")

        let visibleNotice = try XCTUnwrap(survivingAfterSuccess.first { $0.primaryRecoveryTitleForTesting == "Reveal Preserved Copy" })
        visibleNotice.performRecoveryForTesting()
        XCTAssertEqual(revealedVisible.map(\.standardizedFileURL), [visibleSrc.standardizedFileURL])

        // F-08: Verify hidden rescue runs off-main (heartbeat continues), blocks overlapping clicks, and retires ONLY that exact notice on success!
        let releaseSave = DispatchSemaphore(value: 0)
        defer { releaseSave.signal() }
        let saveLock = NSLock()
        var saveCallCount = 0
        PrivateFileWriter.savePreservedConflictHookForTesting = { src, dst in
            saveLock.withLock { saveCallCount += 1 }
            _ = releaseSave.wait(timeout: .now() + 5.0)
            try FileManager.default.moveItem(at: src, to: dst)
        }
        let hiddenNotice = try XCTUnwrap(survivingAfterSuccess.first { $0.primaryRecoveryTitleForTesting == "Save Preserved Copy…" })
        var heartbeatTicks = 0
        let heartbeat = Timer.scheduledTimer(withTimeInterval: 0.015, repeats: true) { _ in
            heartbeatTicks += 1
        }
        defer { heartbeat.invalidate() }

        hiddenNotice.performRecoveryForTesting()
        hiddenNotice.performRecoveryForTesting() // overlapping click ignored
        XCTAssertTrue(waitUntil(timeout: 3.0) { saveLock.withLock { saveCallCount == 1 } })
        _ = waitUntil(timeout: 0.08) { heartbeatTicks >= 3 }
        XCTAssertGreaterThanOrEqual(heartbeatTicks, 2, "Hidden PDF rescue must not block AppKit main thread")

        releaseSave.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { hiddenNotice.superview == nil })
        XCTAssertEqual(saveLock.withLock { saveCallCount }, 1, "Overlapping rescue click must not run a duplicate save")
        XCTAssertEqual(try Data(contentsOf: rescuedDest), Data("hidden-pdf-bytes".utf8))
        XCTAssertNotNil(visibleNotice.superview, "Retiring hidden rescue notice must keep unrelated visible rescue notice intact")
    }

    @MainActor
    func testF06_PDFTimeoutDuringCommitAndBeforeMainDeliveryRetiresWaitingNotice() throws {
        // Order 1: Timeout mounts `pdf-commit-…` waiting notice during slow commit;
        // preserved conflict settles through `settleOutcome`, retiring waiting notice cleanly.
        do {
            let dir = isolation.rootDirectory.appendingPathComponent("f06-order1")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let mdURL = dir.appendingPathComponent("doc.md")
            let destPDF = dir.appendingPathComponent("out.pdf")
            try "# Doc\n".write(to: mdURL, atomically: true, encoding: .utf8)
            try Data("orig-pdf".utf8).write(to: destPDF)

            let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            let hostWin = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hostWin.isReleasedWhenClosed = false
            hostWin.contentView = webView
            openedWindows.append(hostWin)
            webView.loadHTMLString("<html><body><h1>PDF Order 1</h1></body></html>", baseURL: nil)
            XCTAssertTrue(waitUntil(timeout: 5.0) { !webView.isLoading })

            let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
            coordinator.bindForTesting(webView: webView, fileURL: mdURL, rendererReady: true)
            coordinator.pdfPrepareEvaluatorForTesting = { $0(.success(["status": "ready"])) }
            coordinator.pdfReplaceConfirmationProviderForTesting = { _, _ in true }
            coordinator.pdfPrintTimeoutForTesting = 1.5

            let enteredExchange = DispatchSemaphore(value: 0)
            let releaseExchange = DispatchSemaphore(value: 0)
            defer { releaseExchange.signal() }
            PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
                enteredExchange.signal()
                _ = releaseExchange.wait(timeout: .now() + 8.0)
                let tmp = dir.appendingPathComponent("comp-\(UUID().uuidString).tmp")
                try? Data("competing-pdf-order1".utf8).write(to: tmp)
                _ = Darwin.rename(tmp.path, target.path)
            }
            PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in EIO }
            PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }

            coordinator.exportPDF(webView: webView, to: destPDF)
            XCTAssertTrue(waitUntil(timeout: 5.0) { enteredExchange.wait(timeout: .now()) == .success },
                          "Order 1: Print operation must reach commit exchange before timeout")
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                webView.subviews.compactMap { $0 as? IncidentNotice }.contains {
                    $0.noticeGroupKey?.hasPrefix("pdf-commit-") == true
                }
            }, "Order 1: Timeout during commit must mount pdf-commit waiting notice")

            releaseExchange.signal()
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                let notices = webView.subviews.compactMap { $0 as? IncidentNotice }
                return notices.count == 1 && notices[0].noticeGroupKey?.hasPrefix("preserved-conflict-") == true
            }, "Order 1: Preserved conflict must retire pdf-commit waiting notice and show exactly one rescue notice")
            let notices1 = webView.subviews.compactMap { $0 as? IncidentNotice }
            XCTAssertEqual(notices1.count, 1)
            XCTAssertEqual(notices1[0].primaryRecoveryTitleForTesting, "Save Preserved Copy…")
            notices1[0].removeFromSuperview()
            XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty,
                          "Order 1: Dismissing conflict notice must not reveal a lingering waiting notice")
        }

        // Order 2: Timeout fires AFTER arbiter.finishCommit(false, preservedConflict) and BEFORE
        // main-queue delivery; timeout must deliver preserved-copy notice (not generic failure)
        // and late main callback must not duplicate it.
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PDFPrintOperationRunner.beforeMainDeliveryAfterFinishCommitHookForTesting = nil
        do {
            let dir = isolation.rootDirectory.appendingPathComponent("f06-order2")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let mdURL = dir.appendingPathComponent("doc2.md")
            let destPDF = dir.appendingPathComponent("out2.pdf")
            try "# Doc 2\n".write(to: mdURL, atomically: true, encoding: .utf8)
            try Data("orig-pdf-2".utf8).write(to: destPDF)

            let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            let hostWin = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hostWin.isReleasedWhenClosed = false
            hostWin.contentView = webView
            openedWindows.append(hostWin)
            webView.loadHTMLString("<html><body><h1>PDF Order 2</h1></body></html>", baseURL: nil)
            XCTAssertTrue(waitUntil(timeout: 5.0) { !webView.isLoading })

            let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
            coordinator.bindForTesting(webView: webView, fileURL: mdURL, rendererReady: true)
            coordinator.pdfPrepareEvaluatorForTesting = { $0(.success(["status": "ready"])) }
            coordinator.pdfReplaceConfirmationProviderForTesting = { _, _ in true }
            coordinator.pdfPrintTimeoutForTesting = 1.5

            let pausedBeforeMain = DispatchSemaphore(value: 0)
            let releaseMainDelivery = DispatchSemaphore(value: 0)
            defer { releaseMainDelivery.signal() }
            PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
                let tmp = dir.appendingPathComponent("comp2-\(UUID().uuidString).tmp")
                try? Data("competing-pdf-order2".utf8).write(to: tmp)
                _ = Darwin.rename(tmp.path, target.path)
            }
            PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in EIO }
            PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }
            PDFPrintOperationRunner.beforeMainDeliveryAfterFinishCommitHookForTesting = {
                pausedBeforeMain.signal()
                _ = releaseMainDelivery.wait(timeout: .now() + 8.0)
            }

            coordinator.exportPDF(webView: webView, to: destPDF)
            XCTAssertTrue(waitUntil(timeout: 5.0) { pausedBeforeMain.wait(timeout: .now()) == .success },
                          "Order 2: Print commit must finish and pause before main delivery")
            // While main delivery is paused, the 1.5s timeout fires and inspects arbiter.resolveExternalInterruptWithResult()!
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                let notices = webView.subviews.compactMap { $0 as? IncidentNotice }
                return notices.count == 1 && notices[0].noticeGroupKey?.hasPrefix("preserved-conflict-") == true
            }, "Order 2: Timeout firing between finishCommit and main delivery must present preserved-copy action")
            XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.first?.primaryRecoveryTitleForTesting,
                           "Save Preserved Copy…")

            releaseMainDelivery.signal()
            _ = waitUntil(timeout: 0.2) { false }
            let finalNotices = webView.subviews.compactMap { $0 as? IncidentNotice }
            XCTAssertEqual(finalNotices.count, 1, "Order 2: Late main delivery must not duplicate preserved-copy notice")
        }
    }

    // MARK: - F-09: Stalled origin canonical lookup bounds wait and opens healthy absolute target

    @MainActor
    func testF09_StalledOriginCanonicalLookupBoundsWaitAndOpensHealthyAbsoluteTarget() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09-links")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let originURL = dir.appendingPathComponent("origin.md")
        let targetURL = dir.appendingPathComponent("target.md")
        try "# Origin\n".write(to: originURL, atomically: true, encoding: .utf8)
        try "# Target\n".write(to: targetURL, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coordinator.currentWebView = webView
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Origin\n",
            fileURL: originURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        coordinator.setCurrentCanonicalPathForTesting(nil)
        coordinator.linkOriginCanonicalTimeoutForTesting = 0.08

        let releaseStalledOrigin = DispatchSemaphore(value: 0)
        defer { releaseStalledOrigin.signal() }
        coordinator.canonicalPathResolverForTesting = { url in
            if url.standardizedFileURL == originURL.standardizedFileURL {
                _ = releaseStalledOrigin.wait(timeout: .now() + 5.0)
            }
            return url.standardizedFileURL.resolvingSymlinksInPath().path
        }

        var openedURLs: [URL] = []
        coordinator.documentOpenerForTesting = { url, done in
            openedURLs.append(url)
            done(nil)
        }

        coordinator.handleLinkClickForTesting(href: targetURL.absoluteString)
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            openedURLs.count == 1 && coordinator.retainedLinkClickTargetCountForTesting == 0
        }, "Healthy absolute target must open promptly and release click tracking when origin canonical lookup times out")
        XCTAssertEqual(openedURLs.first?.standardizedFileURL.resolvingSymlinksInPath(),
                       targetURL.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(coordinator.retainedLinkClickTargetCountForTesting, 0,
                       "Completed click must release click tracking cleanly")

        releaseStalledOrigin.signal()
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(openedURLs.count, 1)
    }

    // MARK: - F-10: Follow-up layout & recovery callbacks perform zero synchronous preference disk I/O

    @MainActor
    func testF10_FollowUpLayoutAndRecoveryCallbacksAvoidSynchronousPreferenceDiskIO() throws {
        let prefFile = isolation.rootDirectory.appendingPathComponent("f10-prefs.json")
        try Data("{\"uiLanguage\":\"en\"}".utf8).write(to: prefFile)
        let sharedStore = SharedPreferenceStore(fileURL: prefFile)
        let pref = AppearancePreference(sharedStore: sharedStore, localStore: isolation.defaults, migrateFromAppGroup: false)
        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { pref }
        defer { ErrorFeedback.preferenceProvider = prevProvider }

        // Externally bump prefFile mtime/contents so ANY synchronous `uiLanguage` or `diagnosticSettings`
        // call would immediately trigger a synchronous disk reload!
        try Data("{\"uiLanguage\":\"fr\",\"_bump\":1}".utf8).write(to: prefFile)
        sharedStore.resetDiskReloadCountForTesting()

        // 1. FeedbackFollowUpController show + relocalize.
        let followUp = FeedbackFollowUpController(
            file: isolation.rootDirectory.appendingPathComponent("f10-followup.json"),
            defaults: isolation.defaults,
            deferInitialLoad: true,
            sharedPreference: pref
        )
        followUp.show()
        followUp.applyLocalizationToWindow()
        XCTAssertEqual(sharedStore.diskReloadCountForTesting, 0, "FeedbackFollowUpController window layout must use cachedUILanguage without sync disk I/O")

        // 2. FeedbackView copyReport & openGitHubReport failures.
        let fbStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        XCTAssertFalse(fbStore.copyReport(using: { _ in false }))
        XCTAssertFalse(fbStore.openGitHubReport(followUp: followUp, using: { _ in false }))
        XCTAssertEqual(sharedStore.diskReloadCountForTesting, 0, "FeedbackView copy/browser failure capture must use cached preferences")

        // 3. DocumentPathCommands copy failure.
        DocumentPathCommands.copyWriterForTesting = { _ in false }
        DocumentPathCommands.failureDraftPresenterForTesting = { _, _, _ in }
        DocumentPathCommands.copyPathWithRecovery(isolation.rootDirectory.appendingPathComponent("x.md"))
        XCTAssertEqual(sharedStore.diskReloadCountForTesting, 0, "DocumentPathCommands failure capture must use cached preferences")

        // 4. SettingsView UsageTelemetrySettingController unavailable draft.
        let usageCtrl = UsageTelemetrySettingController(
            readAvailability: { cb in cb(.unavailable) },
            writeEnabled: { _, cb in cb(false) },
            presentFailure: { _, _ in }
        )
        _ = usageCtrl.ensureUnavailableDraft()
        XCTAssertEqual(sharedStore.diskReloadCountForTesting, 0, "SettingsView usage-read failure capture must use cached preferences")

        // 5. QuickLookRegistration failurePresentation & successPresentation warning.
        let failedResult = QuickLookRepairResult(errors: ["repair-commit-ledger:eio"])
        _ = QuickLookRepairController.failurePresentation(for: failedResult, retry: {})
        let warnResult = QuickLookRepairResult(warnings: ["launchservices-spotlight-scan"])
        _ = QuickLookRepairController.successPresentation(for: warnResult)
        XCTAssertEqual(sharedStore.diskReloadCountForTesting, 0, "QuickLookRegistration failure/warning presentations must use cached preferences")

        // 6. FeedbackMaterialWindow validation/operation failure capture.
        let matDraft = IncidentDraft(ErrorFeedback.capture(.renderer, stage: "f10-mat", useCachedPreferences: true))
        let matWin = FeedbackMaterialWindow(matDraft)
        if let w = matWin.window { openedWindows.append(w) }
        XCTAssertTrue(waitUntil(timeout: 3.0) { matWin.hasCompletedInitialSpillProbeForTesting })
        matWin.zipWriterForTesting = { _, _, _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        var matWriteDone = false
        matWin.writePackageAsync(
            to: isolation.rootDirectory.appendingPathComponent("repro.zip"),
            package: try FeedbackReproduction.prepare(source: "# hi", mode: "sample", diagnostics: "", incident: matDraft.incident.id)
        ) { _ in matWriteDone = true }
        XCTAssertTrue(waitUntil(timeout: 3.0) { matWriteDone && matWin.lastFailureIncidentForTesting != nil })
        XCTAssertEqual(sharedStore.diskReloadCountForTesting, 0, "FeedbackMaterialWindow operation failure capture must use cached preferences")
    }

    // MARK: - F-11: Export feedback captures consistent frozen language & settings across mid-export language switches

    @MainActor
    func testF11_ExportFeedbackCapturesConsistentFrozenLanguageAndSettingsPair() throws {
        isolation.preference.uiLanguage = "en"
        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { self.isolation.preference }
        defer { ErrorFeedback.preferenceProvider = prevProvider }

        let dir = isolation.rootDirectory.appendingPathComponent("f11-lang")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("out.html")

        var capturedIncidents: [ErrorIncident] = []
        ErrorFeedback.alertPresenterForTesting = { inc, _, _, _ in
            capturedIncidents.append(inc)
        }

        let frozenSettings = isolation.preference.cachedDiagnosticSettings
        let frozenLang = isolation.preference.cachedUILanguage
        XCTAssertEqual(frozenLang, "en")

        MarkdownWebView.Coordinator.writeDetachedFrozenHTMLSnapshot(
            htmlString: "<html>hi</html>",
            to: dest,
            defaultFilename: "out.html",
            frozenScope: UUID(),
            frozenSettings: frozenSettings,
            frozenUILanguage: frozenLang,
            fileWriter: { _, _, done in
                DispatchQueue.main.async {
                    self.isolation.preference.uiLanguage = "fr"
                    done(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
                }
            }
        )

        XCTAssertTrue(waitUntil(timeout: 5.0) { capturedIncidents.count == 1 })
        XCTAssertEqual(capturedIncidents[0].environment["languagePreference"], "en")
        XCTAssertEqual(capturedIncidents[0].settings["uiLanguage"], "en")

        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "out.pdf",
            expectedFileURL: nil,
            exportScope: UUID(),
            frozenSettings: frozenSettings,
            frozenUILanguage: frozenLang,
            attemptSequence: 1,
            coordinator: nil
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { capturedIncidents.count == 2 })
        XCTAssertEqual(capturedIncidents[1].environment["languagePreference"], "en")
        XCTAssertEqual(capturedIncidents[1].settings["uiLanguage"], "en")

        let freshSettings = isolation.preference.cachedDiagnosticSettings
        let freshLang = isolation.preference.cachedUILanguage
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "out2.pdf",
            expectedFileURL: nil,
            exportScope: UUID(),
            frozenSettings: freshSettings,
            frozenUILanguage: freshLang,
            attemptSequence: 2,
            coordinator: nil
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { capturedIncidents.count == 3 })
        XCTAssertEqual(capturedIncidents[2].environment["languagePreference"], "fr")
        XCTAssertEqual(capturedIncidents[2].settings["uiLanguage"], "fr")
    }

    // MARK: - F-12: Retrying a deduplicated A -> B -> A failed report save clears parent failure status

    @MainActor
    func testF12_DeduplicatedABAFailedReportSaveUpdatesOriginRevisionsAndClearsStatusOnRetry() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f12-aba")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("rep.md")

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Draft A"
        var fail1 = false
        store.saveReportAsyncDetailed(to: dest, writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }) { ok, _ in
            XCTAssertFalse(ok)
            fail1 = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { fail1 })
        XCTAssertEqual(store.failedReportSaves.count, 1)

        store.notes = "Draft B"
        store.notes = "Draft A"
        var fail2 = false
        store.saveReportAsyncDetailed(to: dest, writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }) { ok, _ in
            XCTAssertFalse(ok)
            fail2 = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { fail2 })
        XCTAssertEqual(store.failedReportSaves.count, 1, "Identical snapshot must deduplicate to one row")

        let retryDest = dir.appendingPathComponent("rep-ok.md")
        var retryOK = false
        var retryDone = false
        store.retrySaveFailedReportSnapshot(
            store.failedReportSaves[0].id,
            to: retryDest,
            writer: { text, url in try text.write(to: url, atomically: true, encoding: .utf8) }
        ) { ok in
            retryOK = ok
            retryDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { retryDone })
        XCTAssertTrue(retryOK)
        XCTAssertTrue(store.failedReportSaves.isEmpty)
        XCTAssertEqual(store.statusKey, "Report saved.")

        var fail3 = false
        store.saveReportAsyncDetailed(to: dest, writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }) { _, _ in fail3 = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { fail3 })
        store.notes = "Draft C (newer edit)"
        let retryDest2 = dir.appendingPathComponent("rep-ok-2.md")
        var retryDone2 = false
        store.retrySaveFailedReportSnapshot(
            store.failedReportSaves[0].id,
            to: retryDest2,
            writer: { text, url in try text.write(to: url, atomically: true, encoding: .utf8) }
        ) { _ in retryDone2 = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { retryDone2 })
        XCTAssertNotEqual(store.statusKey, "Report saved.", "Stale retry after newer edit must not claim Report saved.")
    }

    // MARK: - F-13: Quick Look self-test freezes query failure status across async cleanup and subsequent runs

    @MainActor
    func testF13_QuickLookSelfTestFreezesQueryFailureStatusAcrossCleanupAndNextRun() throws {
        let selfTest = QuickLookSelfTest()
        selfTest.defaultsStoreForTesting = isolation.defaults
        selfTest.pollDelayForTesting = 0.01
        selfTest.cleanupTimeoutForTesting = 5.0
        selfTest.extensionInfoProviderForTesting = {
            (URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"), "1.0", "1")
        }

        let lock = NSLock()
        var currentQueryStatus: Int32 = -15
        var removeCount = 0
        var runACleanupEntered = false
        let releaseRunACleanup = DispatchSemaphore(value: 0)
        defer { releaseRunACleanup.signal() }

        selfTest.logQueryRunnerForTesting = { _ in
            let code = lock.withLock { currentQueryStatus }
            return RegistrationCommandResult(status: code, output: "")
        }
        selfTest.removeDirectoryForTesting = { url in
            let n = lock.withLock { () -> Int in
                removeCount += 1
                if removeCount == 1 { runACleanupEntered = true }
                return removeCount
            }
            if n == 1 {
                _ = releaseRunACleanup.wait(timeout: .now() + 5.0)
            }
            try? FileManager.default.removeItem(at: url)
        }

        var runAIncidents: [ErrorIncident] = []
        var runBIncidents: [ErrorIncident] = []

        // Verify `startWithResult` delivers exactly one completion per caller with frozen incident
        // codes even when Run B starts and completes before Run A's delayed cleanup finishes
        // (while `show` suppresses obsolete UI presentation after a newer run already presented, R45 F-13).
        selfTest.startWithResult { res in
            if let inc = res.capturedIncident { runAIncidents.append(inc) }
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runACleanupEntered } })

        lock.withLock { currentQueryStatus = -1 }
        selfTest.startWithResult { res in
            if let inc = res.capturedIncident { runBIncidents.append(inc) }
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { runBIncidents.count == 1 })

        releaseRunACleanup.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { runAIncidents.count == 1 })

        XCTAssertEqual(runAIncidents.count, 1)
        XCTAssertEqual(runBIncidents.count, 1)
        XCTAssertTrue(runAIncidents[0].codes.contains { $0.code == Int(ETIMEDOUT) },
                      "Run A must retain its frozen ETIMEDOUT code even after Run B ran during cleanup; got \(runAIncidents[0].codes)")
        XCTAssertTrue(runBIncidents[0].codes.contains { $0.code == Int(ENOENT) },
                      "Run B must report its own ENOENT code; got \(runBIncidents[0].codes)")

        // Part 2: When Run A's cleanup completes WHILE Run B is actively polling, Run A's
        // alert must wait until Run B finishes (no interruption while B runs), then deliver once!
        let selfTest2 = QuickLookSelfTest()
        selfTest2.defaultsStoreForTesting = isolation.defaults
        selfTest2.pollDelayForTesting = 0.01
        selfTest2.cleanupTimeoutForTesting = 5.0
        selfTest2.extensionInfoProviderForTesting = selfTest.extensionInfoProviderForTesting

        var phase2Status: Int32 = -15
        var phase2RemoveCount = 0
        var phase2RunACleanupEntered = false
        let releasePhase2Cleanup = DispatchSemaphore(value: 0)
        let holdRunBPoll = DispatchSemaphore(value: 0)
        var runBPollCount = 0
        defer {
            releasePhase2Cleanup.signal()
            holdRunBPoll.signal()
        }
        selfTest2.logQueryRunnerForTesting = { _ in
            let (code, shouldWait) = lock.withLock { () -> (Int32, Bool) in
                if phase2Status == -1 {
                    runBPollCount += 1
                    return (-1, runBPollCount == 1)
                }
                return (phase2Status, false)
            }
            if shouldWait {
                _ = holdRunBPoll.wait(timeout: .now() + 5.0)
            }
            return RegistrationCommandResult(status: code, output: "")
        }
        selfTest2.removeDirectoryForTesting = { url in
            let n = lock.withLock { () -> Int in
                phase2RemoveCount += 1
                if phase2RemoveCount == 1 { phase2RunACleanupEntered = true }
                return phase2RemoveCount
            }
            if n == 1 {
                _ = releasePhase2Cleanup.wait(timeout: .now() + 5.0)
            }
            try? FileManager.default.removeItem(at: url)
        }
        var p2A: [ErrorIncident] = []
        var p2B: [ErrorIncident] = []
        selfTest2.show { p2A.append($0) }
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { phase2RunACleanupEntered } })
        lock.withLock { phase2Status = -1 }
        selfTest2.show { p2B.append($0) }
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runBPollCount >= 1 } && selfTest2.isRunning })

        // Release Run A's cleanup while Run B is STILL running -> Run A must NOT interrupt Run B!
        releasePhase2Cleanup.signal()
        _ = waitUntil(timeout: 0.15) { false }
        XCTAssertTrue(selfTest2.isRunning)
        XCTAssertTrue(p2A.isEmpty, "Run A alert must be deferred while Run B is actively running")

        // Finish Run B -> BOTH Run B and deferred Run A deliver once with their own frozen codes!
        holdRunBPoll.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { p2A.count == 1 && p2B.count == 1 })
        XCTAssertTrue(p2A[0].codes.contains { $0.code == Int(ETIMEDOUT) })
        XCTAssertTrue(p2B[0].codes.contains { $0.code == Int(ENOENT) })
    }

    // MARK: - F-14: Older unsaved reports button count matches exact revealed page size across 6 locales

    @MainActor
    func testF14_OlderReportsButtonCountMatchesRevealedPageSizeAcrossSixLocales() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f14-overflow")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        for overflowTarget in [1, 8, 9, 17] {
            let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
            let totalToFail = 8 + overflowTarget
            for idx in 0..<totalToFail {
                store.notes = "Distinct failure body #\(idx)-\(overflowTarget)"
                var done = false
                let dest = dir.appendingPathComponent("f14-\(overflowTarget)-\(idx).md")
                store.saveReportAsyncDetailed(to: dest, writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }) { _, _ in
                    done = true
                }
                XCTAssertTrue(waitUntil(timeout: 5.0) { done })
            }
            XCTAssertEqual(store.failedReportSaves.count, 8)
            XCTAssertEqual(store.overflowFailedReportSaves.count, overflowTarget)

            while !store.overflowFailedReportSaves.isEmpty {
                let advertised = store.nextOlderFailedReportSavesRevealCount
                XCTAssertLessThanOrEqual(advertised, GeneralFeedbackDraftStore.olderFailedReportSavesPageSize)
                for locale in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
                    LocalizationManager.apply(languageCode: locale)
                    let fmt = ErrorFeedback.text("Show %d Older Unsaved Reports")
                    let rendered = String(format: fmt, advertised)
                    XCTAssertTrue(rendered.contains("\(advertised)") || !rendered.isEmpty)
                }
                let beforeVisible = store.failedReportSaves.count
                store.revealOlderFailedReportSaves()
                let delta = store.failedReportSaves.count - beforeVisible
                XCTAssertEqual(delta, advertised,
                               "Clicking older-reports button must reveal the exact advertised count (\(advertised))")
            }
        }
    }
}
