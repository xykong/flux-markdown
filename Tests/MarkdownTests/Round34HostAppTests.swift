import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round34HostMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func setHandler(_ newHandler: ((URLRequest) -> (Int, [String: String], Data))?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let h: ((URLRequest) -> (Int, [String: String], Data))?
        Self.lock.lock()
        h = Self.handler
        Self.lock.unlock()
        guard let h, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (status, headers, data) = h(req)
            if status == 0 {
                self.client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            }
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 34 Wave R34-3 (Host App & CLI: H-01..H-16).
final class Round34HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [NSWindow] = []
    private var openedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r34-host")
        Round34HostMockProtocol.setHandler(nil)
        CLIErrorGuidance.diagnosticEnvironmentProviderForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        DocumentOpenSupport.resolverForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        AppDelegate.presentOpenFailureForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            for win in openedMaterialWindows {
                win.window?.isReleasedWhenClosed = false
                win.close()
            }
            openedMaterialWindows.removeAll()
            for win in openedWindows {
                win.isReleasedWhenClosed = false
                win.close()
            }
            openedWindows.removeAll()
            Self.resetMainActorHooks()
        }
        Round34HostMockProtocol.setHandler(nil)
        CLIErrorGuidance.diagnosticEnvironmentProviderForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        ErrorFeedback.liveMaterialDraftProvider = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        DocumentOpenSupport.resolverForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        AppDelegate.presentOpenFailureForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    @MainActor
    private static func resetMainActorHooks() {
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
        GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
        GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = nil
        GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = nil
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
        GeneralFeedbackDraftStore.discardOperationTimeoutForTesting = nil
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
        GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
        FeedbackMaterialWindow.maxConcurrentZIPPreparesForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.test.r34host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    // MARK: - H-01 (P1): Oldest-draft export suppresses auto-copied superseded parent notes after partial redaction or clearing

    @MainActor
    func testH34_01_oldestDraftExportSuppressesAutoCopiedSupersededParentNotesOnPartialRedactionAndClear() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h34-01", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let doc1 = dir.appendingPathComponent("doc1.md")
        let doc2 = dir.appendingPathComponent("doc2.md")
        let doc3 = dir.appendingPathComponent("doc3.md")
        try "# Document One\n".write(to: doc1, atomically: true, encoding: .utf8)
        try "# Document Two\n".write(to: doc2, atomically: true, encoding: .utf8)
        try "# Document Three\n".write(to: doc3, atomically: true, encoding: .utf8)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.includeDiagnostics = false
        store.notes = "SECRET_TOKEN_XYZ original unredacted notes"
        let oldestID = store.trackingIncident.id

        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        openedMaterialWindows.append(matWin)
        XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })

        // Selecting 3 distinct documents automatically archives doc1 into retainedAlternates
        // with an automatic copy of the original unredacted parent notes.
        matWin.applyChosenDocument(doc1)
        matWin.applyChosenDocument(doc2)
        matWin.applyChosenDocument(doc3)
        XCTAssertEqual(matWin.allRetainedAlternatesForTesting.count, 1)
        XCTAssertTrue(matWin.allRetainedAlternatesForTesting[0].notesCopiedFromParent)

        // Replace parent notes with a nonempty redacted summary!
        store.notes = "Public redacted summary"

        // Case 1: Direct supplement check with partial redaction -> MUST suppress SECRET_TOKEN_XYZ.
        var redactedSupplement: FeedbackMaterialWindow.MaterialExportSupplement?
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(
            for: oldestID,
            parentNotes: store.notes,
            parentNotesEditRevision: store.notesEditRevision,
            parentIncludeDiagnostics: false,
            parentDiagnostics: nil
        ) { result in
            if case .success(let sup) = result { redactedSupplement = sup }
        }
        XCTAssertTrue(waitUntil { redactedSupplement != nil })
        let redactedMD = redactedSupplement?.markdown ?? ""
        XCTAssertFalse(redactedMD.contains("SECRET_TOKEN_XYZ"),
                       "H34-01: Partial redaction must not reinsert auto-copied unredacted parent notes")
        XCTAssertTrue(redactedMD.contains("# Document One"))
        XCTAssertTrue(redactedMD.contains("# Document Three"))

        // Case 2: Full Save Oldest Draft… export at 10-draft limit!
        for i in 1...10 {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "Later draft \(i)"
        }
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertEqual(store.oldestEvictableDraftIfStartingNewReport?.id, oldestID)

        let exportURL = dir.appendingPathComponent("oldest-redacted.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL }
        var started = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in started = ok }
        XCTAssertTrue(waitUntil(timeout: 5.0) { started })

        let exportedText = try String(contentsOf: exportURL, encoding: .utf8)
        XCTAssertTrue(exportedText.contains("Public redacted summary"))
        XCTAssertFalse(exportedText.contains("SECRET_TOKEN_XYZ"),
                       "H34-01: Save Oldest Draft export must never restore removed private text from auto-copied alternates")

        // Case 3: Deleting ALL parent notes also suppresses auto-copied notes.
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store2.includeDiagnostics = false
        store2.notes = "CLEARED_SECRET_999"
        let id2 = store2.trackingIncident.id
        let matWin2 = FeedbackMaterialWindow(store2.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matWin2)
        openedMaterialWindows.append(matWin2)
        XCTAssertTrue(waitUntil { matWin2.hasCompletedInitialSpillProbeForTesting })
        matWin2.applyChosenDocument(doc1)
        matWin2.applyChosenDocument(doc2)
        matWin2.applyChosenDocument(doc3)
        store2.notes = ""

        var clearedSupplement: FeedbackMaterialWindow.MaterialExportSupplement?
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(
            for: id2,
            parentNotes: store2.notes,
            parentNotesEditRevision: store2.notesEditRevision,
            parentIncludeDiagnostics: false,
            parentDiagnostics: nil
        ) { result in
            if case .success(let sup) = result { clearedSupplement = sup }
        }
        XCTAssertTrue(waitUntil { clearedSupplement != nil })
        XCTAssertFalse((clearedSupplement?.markdown ?? "").contains("CLEARED_SECRET_999"))
    }

    // MARK: - H-02 (P1): Quit / Restart Now durably persists fresh general reports and short (<24 MiB) samples

    @MainActor
    func testH34_02_terminationPersistsFreshGeneralReportAndShortSampleAndRecoversAfterRelaunch() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h34-02-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // 1. Fresh general draft + short (<24 MiB) sample in an open FeedbackMaterialWindow.
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.includeDiagnostics = false
        store.notes = "Fresh problem description typed before Restart Now"
        let freshID = store.trackingIncident.id

        ErrorFeedback.liveMaterialDraftProvider = { id in
            store.liveMaterialDraft(for: id)
        }
        let matWin = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        openedMaterialWindows.append(matWin)
        XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })
        matWin.setSourceTextForTesting("# Short sample under 24 MiB\n")

        // Also create a second unsaved archived draft with NO open materials window!
        store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
        store.notes = "Active notes without open materials window"
        let activeNoMatID = store.trackingIncident.id

        // Trigger the exact termination persistence hooks invoked before Restart Now / Quit!
        let openBatch = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        let generalBatch = store.persistUnsavedDraftsOnTermination()
        XCTAssertNotNil(openBatch, "H34-02: Fresh <24 MiB edited materials window must schedule durable termination persistence")
        XCTAssertNotNil(generalBatch, "H34-02: Unsaved general report without open materials window must schedule durable termination persistence")

        var openSaved = false
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: openBatch, timeout: 4.0) { openSaved = $0 }
        var genSaved = false
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: generalBatch, timeout: 4.0) { genSaved = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { openSaved && genSaved })

        // Simulate fresh relaunch: clear in-memory windows/stores, scan unclaimed recovered drafts!
        matWin.window?.isReleasedWhenClosed = false
        matWin.close()
        openedMaterialWindows.removeAll()
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

        let relaunchedStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        relaunchedStore.reconcileRecoveredUnsentMaterialDraftsOnLaunch(reconcileDiscardTransactions: false) { scanDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { scanDone })

        let recoveredIDs = Set(relaunchedStore.recoveredUnsentDrafts.map(\.incidentID))
        XCTAssertTrue(recoveredIDs.contains(freshID), "H34-02: Short sample + notes must be recoverable after relaunch")
        XCTAssertTrue(recoveredIDs.contains(activeNoMatID), "H34-02: General report notes must be recoverable after relaunch")

        // Restore activeNoMatID and verify notes recover without even opening a GUI materials window!
        XCTAssertTrue(relaunchedStore.restoreRecoveredUnsentDraft(activeNoMatID, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 3.0) { relaunchedStore.notes == "Active notes without open materials window" })

        // Restore freshID and verify BOTH parent notes and short sample recover!
        var recoveredFreshState: FeedbackMaterialWindow.PreservedMaterialState?
        FeedbackMaterialWindow.readRecoveredDraftStateAsync(for: freshID) { recoveredFreshState = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { recoveredFreshState != nil })
        XCTAssertEqual(recoveredFreshState?.sampleSlot.text, "# Short sample under 24 MiB\n")
        XCTAssertEqual(recoveredFreshState?.notes, "Fresh problem description typed before Restart Now")
    }

    // MARK: - H-03 (P1): Earlier slow Save Elsewhere to A cannot remove row and silently cancel newer save to B

    @MainActor
    func testH34_03_earlierSlowSaveElsewhereToADoesNotRetireRowOrCancelNewerSaveToB() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h34-03", isDirectory: true)
        let spillDir = dir.appendingPathComponent("failed-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Critical report payload for H34-03"
        let failedDest = dir.appendingPathComponent("initial-fail.md")
        var initialSettled = false
        store.saveReportAsync(to: failedDest, writer: { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }) { _ in initialSettled = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { initialSettled && !store.failedReportSaves.isEmpty && !store.hasPendingRecoveryPersistence })
        // Simulate relaunch so the recovered failed-save entry is strictly disk-backed (snapshot == nil).
        let relaunched = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        relaunched.reconcilePersistedFailedSavesOnLaunch()
        XCTAssertTrue(waitUntil(timeout: 4.0) { !relaunched.failedReportSaves.isEmpty })
        let rowID = try XCTUnwrap(relaunched.failedReportSaves.first?.id)

        let destA = dir.appendingPathComponent("dest-A.md")
        let destB = dir.appendingPathComponent("dest-B.md")
        let writeALock = NSLock()
        var writeAEnteredFlag = false
        let releaseWriteA = DispatchSemaphore(value: 0)
        var readBEnteredFlag = false
        let releaseReadB = DispatchSemaphore(value: 0)
        defer {
            releaseWriteA.signal()
            releaseReadB.signal()
        }

        var readCallCount = 0
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            writeALock.lock()
            readCallCount += 1
            let idx = readCallCount
            writeALock.unlock()
            if idx == 2 {
                // Hold B's snapshot read until A finishes writing!
                writeALock.lock(); readBEnteredFlag = true; writeALock.unlock()
                _ = releaseReadB.wait(timeout: .now() + 5.0)
            }
            return try Data(contentsOf: url)
        }

        // Start retry A (slow write to destA).
        var aResult: Bool?
        relaunched.retrySaveFailedReportSnapshot(rowID, to: destA, writer: { text, url in
            writeALock.lock(); writeAEnteredFlag = true; writeALock.unlock()
            _ = releaseWriteA.wait(timeout: .now() + 5.0)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }) { aResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            writeALock.lock(); defer { writeALock.unlock() }
            return writeAEnteredFlag
        })
        XCTAssertTrue(relaunched.inFlightFailedSaveRetryIDs.contains(rowID))

        // While A is writing, confirm newer retry B to destB; hold B's async snapshot read!
        var bResult: Bool?
        relaunched.retrySaveFailedReportSnapshot(rowID, to: destB, writer: { text, url in
            try text.write(to: url, atomically: true, encoding: .utf8)
        }) { bResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            writeALock.lock(); defer { writeALock.unlock() }
            return readBEnteredFlag
        })

        // Let slow retry A finish FIRST while B's snapshot read is still pending.
        releaseWriteA.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { aResult != nil })
        XCTAssertEqual(aResult, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destA.path))
        // Row MUST still exist while B is pending!
        XCTAssertTrue(relaunched.failedReportSaves.contains(where: { $0.id == rowID }),
                      "H34-03: Older write A must NOT remove the recovery row while newer save B is in flight")

        // Now release B's snapshot read -> B MUST complete and write to destB, THEN retire the row!
        releaseReadB.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { bResult != nil })
        XCTAssertEqual(bResult, true, "H34-03: Newer confirmed save B must succeed rather than being silently cancelled")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destB.path),
                      "H34-03: Destination B must receive the saved report")
        XCTAssertFalse(relaunched.failedReportSaves.contains(where: { $0.id == rowID }))
        XCTAssertFalse(relaunched.inFlightFailedSaveRetryIDs.contains(rowID))
    }

    // MARK: - H-04 (P1): Missing-input CLI PDF failure stays bounded when diagnostic environment reader stalls forever

    func testH34_04_missingInputPDFCommandExitsWithinDeadlineWhenDiagnosticReaderStalls() {
        let neverReturns = DispatchSemaphore(value: 0)
        defer { neverReturns.signal() }
        CLIErrorGuidance.diagnosticEnvironmentProviderForTesting = { _ in
            _ = neverReturns.wait(timeout: .now() + 30.0)
            return [:]
        }

        let missingInput = isolation.rootDirectory.appendingPathComponent("does-not-exist-\(UUID().uuidString).md").path
        let outPDF = isolation.rootDirectory.appendingPathComponent("out.pdf").path
        let exitExp = expectation(description: "cli exits within deadline")
        let lock = NSLock()
        var capturedExitCode: Int32?
        var stderrLines: [String] = []

        let exporter = CLIExporter(
            rawInputPath: missingInput,
            rawOutputPath: outPDF,
            currentDirectory: isolation.rootDirectory.path,
            timeoutSeconds: 0.4,
            exitHandler: { code in
                lock.lock()
                if capturedExitCode == nil {
                    capturedExitCode = code
                    lock.unlock()
                    exitExp.fulfill()
                } else {
                    lock.unlock()
                }
            }
        )
        exporter.formattingGraceSecondsForTesting = 0.15
        exporter.terminalOutputGraceSecondsForTesting = 0.15
        exporter.terminalOutputWriterForTesting = { text, isStdout in
            if !isStdout {
                lock.lock(); stderrLines.append(text); lock.unlock()
            }
        }
        exporter.renderingPreferencesProvider = { WebRendererHost.RenderingPreferences() }

        let startedAt = ProcessInfo.processInfo.systemUptime
        exporter.run()
        wait(for: [exitExp], timeout: 2.0)
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt

        XCTAssertEqual(capturedExitCode, 1)
        XCTAssertLessThan(elapsed, 1.5, "H34-04: Missing-input CLI error must exit within deadline despite stalled preferences/diagnostic reader")
        let combinedStderr = stderrLines.joined()
        XCTAssertTrue(combinedStderr.contains("Stage: resolve-input"), "Expected safe fallback diagnostic stderr; got: \(combinedStderr)")
    }

    // MARK: - H-05 (P2): One position or Find request only affects ONE window when two windows display the same file

    @MainActor
    func testH34_05_singlePositionAndFindRequestDoesNotAffectSecondWindowOfSameFile() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("shared-two-win.md")
        try "# Top\n\n## Section\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let canonical = ReadingJourneyStore.path(docURL)

        let win1 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        let win2 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(contentsOf: [win1, win2])
        let web1 = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        let web2 = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        win1.contentView = web1
        win2.contentView = web2

        let coord1 = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let coord2 = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord1.currentWebView = web1
        coord2.currentWebView = web2
        coord1.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord2.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }

        var navCalls1 = 0
        var navCalls2 = 0
        // Hold navigation async completion so BOTH coordinators would have raced before discard!
        var finishNav1: ((Result<Any, Error>) -> Void)?
        var finishNav2: ((Result<Any, Error>) -> Void)?
        coord1.positionNavigatorForTesting = { _, cb in navCalls1 += 1; finishNav1 = cb }
        coord2.positionNavigatorForTesting = { _, cb in navCalls2 += 1; finishNav2 = cb }

        coord1.simulateRendererReadyForTesting()
        coord2.simulateRendererReadyForTesting()
        for (coord, web) in [(coord1, web1), (coord2, web2)] {
            coord.render(
                webView: web, content: "# Top\n\n## Section\nBody\n", fileURL: docURL,
                viewMode: .preview, appearanceMode: .light, baseFontSize: 16,
                enableMermaid: false, enableKatex: false, enableEmoji: false, enableTypst: false,
                codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
                showLineNumbers: false, showCopyButtons: false
            )
        }
        XCTAssertTrue(waitUntil { coord1.committedDOMCanonicalPathForTesting == canonical && coord2.committedDOMCanonicalPathForTesting == canonical })

        // Broadcast ONE line request WITHOUT targetWindowNumber -> atomic claim guarantees ONLY ONE window runs JS!
        let seq = DocumentPositionStore.nextArrivalSequence()
        _ = DocumentPositionStore.shared.setIfNewer(.line(3), for: docURL, canonicalPath: canonical, arrivalSequence: seq)
        NotificationCenter.default.post(
            name: DocumentPositionStore.notification,
            object: docURL,
            userInfo: ["canonicalPath": canonical, "arrivalSequence": seq]
        )
        XCTAssertEqual(navCalls1 + navCalls2, 1,
                       "H34-05: Only ONE mounted window may evaluate position JS even while async navigation is still in flight")
        finishNav1?(.success(["matched": true]))
        finishNav2?(.success(["matched": true]))
    }

    // MARK: - H-06 (P2): Zooming during a slow render is preserved for deferred PDF export

    @MainActor
    func testH34_06_zoomDuringSlowRenderIsPreservedForDeferredPDFExport() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("slow-zoom.md")
        try "# Slow Diagram\n".write(to: docURL, atomically: true, encoding: .utf8)
        let canonical = ReadingJourneyStore.path(docURL)
        ReadingJourneyStore.shared.save(
            ReadingSnapshot(id: "top", hash: "", index: 0, top: 0, scrollY: 0, zoom: 1.0),
            for: docURL,
            canonicalPath: canonical
        )

        let prefs = isolation.preference
        prefs.baseFontSize = 20
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        webView.appearancePreferences = prefs
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator(appearancePreferences: prefs)
        coord.currentWebView = webView

        var finishRender: ((Result<Any, Error>) -> Void)?
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in finishRender = cb }
        var capturedDefaultPDFSize: CGFloat?
        coord.pdfSavePanelProviderForTesting = { _, fontSize, done in
            capturedDefaultPDFSize = fontSize
            done(nil, fontSize)
        }

        coord.simulateRendererReadyForTesting()
        coord.render(
            webView: webView, content: "# Slow Diagram\n", fileURL: docURL,
            viewMode: .preview, appearanceMode: .light, baseFontSize: 20,
            enableMermaid: true, enableKatex: false, enableEmoji: false, enableTypst: false,
            codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: false
        )
        XCTAssertTrue(waitUntil { finishRender != nil })

        // User zooms in to 110% while slow render is still running, then triggers PDF export (deferred)!
        webView.readingZoom = 1.1
        coord.performExportPDF(requireKeyWindow: false)
        XCTAssertNil(capturedDefaultPDFSize, "PDF panel should defer until render completes")

        // Render completes; must NOT revert readingZoom to 1.0!
        finishRender?(.success(["status": "completed"]))
        XCTAssertTrue(waitUntil { capturedDefaultPDFSize != nil })
        XCTAssertEqual(webView.readingZoom, 1.1, accuracy: 0.001)
        XCTAssertEqual(capturedDefaultPDFSize ?? 0, 22.0, accuracy: 0.01,
                       "H34-06: Deferred PDF slider must default to zoomed 22px (20px * 1.1), not stale 20px")
    }

    // MARK: - H-07 (P2): Retrying stalled TSV preview coalesces canonical lookups and mounts from memory

    @MainActor
    func testH34_07_retryingStalledTSVPreviewCoalescesLookupsAndMountsFromMemory() throws {
        let tsvURL = isolation.rootDirectory.appendingPathComponent("stalled.tsv")
        try "a\tb\n1\t2\n".write(to: tsvURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.tsvCanonicalGraceSecondsForTesting = 0.05

        let lookupCountLock = NSLock()
        var lookupCount = 0
        let releaseLookup = DispatchSemaphore(value: 0)
        defer { releaseLookup.signal() }
        coord.canonicalPathResolverForTesting = { url in
            lookupCountLock.lock(); lookupCount += 1; lookupCountLock.unlock()
            _ = releaseLookup.wait(timeout: .now() + 5.0)
            return url.standardizedFileURL.path
        }

        var renderCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            renderCount += 1
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()

        // Render 1 and Retry 2 while canonical lookup is stalled -> BOTH mount from memory, ONLY ONE lookup runs!
        for (idx, body) in ["a\tb\n1\t2\n", "a\tb\n1\t3\n"].enumerated() {
            coord.render(
                webView: webView, content: body, fileURL: tsvURL,
                viewMode: .preview, appearanceMode: .light, baseFontSize: 16,
                enableMermaid: false, enableKatex: false, enableEmoji: false, enableTypst: false,
                codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
                showLineNumbers: false, showCopyButtons: false
            )
            XCTAssertTrue(waitUntil(timeout: 2.0) { renderCount == idx + 1 })
        }
        XCTAssertEqual(renderCount, 2, "H34-07: TSV must mount from memory without stalling on blocked canonical lookup")
        lookupCountLock.lock()
        let totalLookups = lookupCount
        lookupCountLock.unlock()
        XCTAssertEqual(totalLookups, 1, "H34-07: Retrying TSV preview must coalesce canonical path lookups to 1 worker")
        XCTAssertEqual(coord.activeCanonicalLookupWorkerCountForTesting, 1)

        // Release stalled storage -> worker exits cleanly and releases slot!
        releaseLookup.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { coord.activeCanonicalLookupWorkerCountForTesting == 0 })
    }

    // MARK: - H-08 (P2): Slow first link click failure is suppressed after second click to same target succeeds

    @MainActor
    func testH34_08_slowFirstLinkClickFailureSuppressedAfterSecondClickSucceeds() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h34-08", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        let docC = dir.appendingPathComponent("c.md")
        try "[B](b.md) [C](c.md)".write(to: docA, atomically: true, encoding: .utf8)
        try "# B".write(to: docB, atomically: true, encoding: .utf8)
        try "# C".write(to: docC, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.simulateRendererReadyForTesting()
        coord.render(
            webView: webView, content: "[B](b.md) [C](c.md)", fileURL: docA,
            viewMode: .preview, appearanceMode: .light, baseFontSize: 16,
            enableMermaid: false, enableKatex: false, enableEmoji: false, enableTypst: false,
            codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: false
        )
        XCTAssertTrue(waitUntil { coord.committedDOMCanonicalPathForTesting != nil })

        let releaseFirstB = DispatchSemaphore(value: 0)
        defer { releaseFirstB.signal() }
        let bResolveLock = NSLock()
        var bResolveCount = 0
        var firstBEnteredFlag = false
        DocumentOpenSupport.resolverForTesting = { url in
            if url.lastPathComponent == "b.md" {
                bResolveLock.lock()
                bResolveCount += 1
                let idx = bResolveCount
                if idx == 1 { firstBEnteredFlag = true }
                bResolveLock.unlock()
                if idx == 1 {
                    _ = releaseFirstB.wait(timeout: .now() + 5.0)
                    return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
                }
                return .success(url)
            }
            return .failure(CocoaError(.fileReadNoSuchFile))
        }
        var openedB = false
        coord.documentOpenerForTesting = { url, done in
            if url.lastPathComponent == "b.md" { openedB = true }
            done(nil)
        }

        // Click B #1 (stalls and will fail), then Click B #2 (succeeds)!
        coord.handleLinkClickForTesting(href: "b.md")
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            bResolveLock.lock(); defer { bResolveLock.unlock() }
            return firstBEnteredFlag
        })
        coord.handleLinkClickForTesting(href: "b.md")
        XCTAssertTrue(waitUntil(timeout: 3.0) { openedB })

        // Release stalled Click B #1 failure -> MUST NOT attach open failure notice on A!
        releaseFirstB.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.15))
        XCTAssertTrue(webView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty,
                      "H34-08: Superseded first click to B must not display an open failure after second click opened B")

        // Independent failure for DIFFERENT target C MUST still display!
        coord.handleLinkClickForTesting(href: "c.md")
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            !webView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty
        }, "H34-08: Independent open failure for a different target C must still surface")
    }

    // MARK: - H-09 (P2): Overlay-deferred Find and Command-F toggle retire stale position-jump and document-find notices

    @MainActor
    func testH34_09_overlayWaitForwardsMissingTargetGroupKeyAndToggleSearchRetiresFindNotice() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("find-retire.md")
        try "# Doc\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.simulateRendererReadyForTesting()
        coord.render(
            webView: webView, content: "# Doc\n", fileURL: docURL,
            viewMode: .preview, appearanceMode: .light, baseFontSize: 16,
            enableMermaid: false, enableKatex: false, enableEmoji: false, enableTypst: false,
            codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: false
        )
        XCTAssertTrue(waitUntil { coord.committedDOMCanonicalPathForTesting != nil })

        // Path 1: Missing-heading notice with groupKey; Find... activated while overlay open -> overlay closes -> Find succeeds -> notice retired!
        let posGroupKey = "position-jump:test-scope"
        coord.showFailure(.search, recoveryTitle: "Find...", recovery: {}, dismissesOnRecovery: false, noticeGroupKey: posGroupKey)
        XCTAssertTrue(webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.noticeGroupKey == posGroupKey }))

        var evalAttempt = 0
        coord.showSearchExplicitly(
            in: webView,
            allowOverlayWait: true,
            retiringMissingTargetGroupKey: posGroupKey,
            evaluator: { _, cb in
                evalAttempt += 1
                // Attempt 1 blocked by overlay (false); Attempt 2 succeeds after overlay closes (true)!
                cb(evalAttempt >= 2, nil)
            },
            waitEvaluator: { _, cb in cb(.success(true)) }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            !webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.noticeGroupKey == posGroupKey })
        }, "H34-09: Forwarding retiringMissingTargetGroupKey through overlay wait must retire position-jump notice")

        // Path 2: Stale document-find timeout notice retired when Command-F toggleSearch verifies Find opened (returns true)!
        coord.showFailure(.search, recoveryTitle: "Find...", recovery: {}, dismissesOnRecovery: false, noticeGroupKey: "document-find")
        XCTAssertTrue(webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.noticeGroupKey == "document-find" }))

        // Returning false (e.g. closing Find or blocked) MUST NOT retire the failure notice!
        coord.runToggleSearch(in: webView, evaluator: { _, cb in cb(false, nil) })
        XCTAssertTrue(webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.noticeGroupKey == "document-find" }))

        // Returning true (verified Find opened) MUST retire the stale document-find notice!
        coord.runToggleSearch(in: webView, evaluator: { _, cb in cb(true, nil) })
        XCTAssertFalse(webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.noticeGroupKey == "document-find" }),
                       "H34-09: Verified toggleSearch open must retire stale document-find failure notice")
    }

    // MARK: - H-10 (P2): Preparing reproduction ZIP enforces deadline, re-enables Save, and bounds physical reads

    @MainActor
    func testH34_10_prepareZIPTimeoutRecoversSaveAndBoundsPhysicalReads() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h34-10-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxConcurrentZIPPreparesForTesting = 1

        let incident = ErrorFeedback.capture(.general, stage: "h34-10")
        let win = FeedbackMaterialWindow(IncidentDraft(incident))
        openedMaterialWindows.append(win)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting("# Repro with stalled resource\n")
        win.prepareZIPTimeoutForTesting = 0.08

        let releaseStalledPrepare = DispatchSemaphore(value: 0)
        defer { releaseStalledPrepare.signal() }
        var prepareCalls = 0
        win.zipPreparerForTesting = { _, _, _, _, _, _, _, _, _, _, _, _ in
            prepareCalls += 1
            _ = releaseStalledPrepare.wait(timeout: .now() + 5.0)
            throw CancellationError()
        }

        // First Save ZIP stalls -> deadline expires -> Save re-enables with actionable timeout error!
        win.triggerSaveZIPForTesting()
        XCTAssertFalse(win.isSaveEnabledForTesting)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.isSaveEnabledForTesting && win.lastFailureIncidentForTesting != nil })
        XCTAssertEqual(win.lastFailureIncidentForTesting?.stage, "material-package")
        XCTAssertTrue(win.lastFailureIncidentForTesting?.codes.contains(IncidentCode(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))) == true)
        XCTAssertEqual(FeedbackMaterialWindow.activePhysicalZIPPrepareCountForTesting, 1)

        // Retry while stalled worker still occupies the sole physical slot -> bounded (no 2nd worker spawned)!
        win.triggerSaveZIPForTesting()
        XCTAssertEqual(prepareCalls, 1, "H34-10: Physical ZIP prepare concurrency cap must block stacking stalled workers")
        XCTAssertTrue(win.isSaveEnabledForTesting)
        XCTAssertTrue(win.lastFailureIncidentForTesting?.codes.contains(IncidentCode(domain: NSPOSIXErrorDomain, code: Int(EBUSY))) == true)

        releaseStalledPrepare.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { FeedbackMaterialWindow.activePhysicalZIPPrepareCountForTesting == 0 })
    }

    // MARK: - H-11 (P2): Switch Saved Draft cancels in-flight document read and resource validation watchdogs

    @MainActor
    func testH34_11_switchSavedDraftCancelsInFlightDocumentReadAndResourceValidation() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h34-11", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.12

        let d1 = dir.appendingPathComponent("d1.md")
        let d2 = dir.appendingPathComponent("d2.md")
        let d3 = dir.appendingPathComponent("d3.md")
        let d4 = dir.appendingPathComponent("d4.md")
        let img = dir.appendingPathComponent("img.png")
        try "# Doc 1\n![i](img.png)\n".write(to: d1, atomically: true, encoding: .utf8)
        try "# Doc 2\n".write(to: d2, atomically: true, encoding: .utf8)
        try "# Doc 3\n![i](img.png)\n".write(to: d3, atomically: true, encoding: .utf8)
        try "# Doc 4\n".write(to: d4, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)

        let win = FeedbackMaterialWindow(IncidentDraft(ErrorFeedback.capture(.general, stage: "h34-11")))
        openedMaterialWindows.append(win)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.applyChosenDocument(d1)
        win.applyChosenDocument(d2)
        win.applyChosenDocument(d3)
        XCTAssertTrue(win.hasAlternateSnapshotForTesting)

        // Part A: Start slow document choose d4, immediately Switch Saved Draft -> Save stays enabled & late timeout does NOT fire!
        let releaseD4 = DispatchSemaphore(value: 0)
        defer { releaseD4.signal() }
        win.documentReaderForTesting = { _ in
            _ = releaseD4.wait(timeout: .now() + 5.0)
            return FeedbackReproduction.Snapshot(source: "# Doc 4\n")
        }
        win.beginChooseDocumentForTesting(d4)
        XCTAssertFalse(win.isSaveEnabledForTesting)

        win.switchToAlternateSnapshotForTesting()
        XCTAssertTrue(win.isSaveEnabledForTesting, "H34-11: Switch Saved Draft must cancel old document read and re-enable Save immediately")

        // Wait past the old watchdog timeout -> MUST NOT record any failure on the replacement draft!
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.22))
        XCTAssertNil(win.lastFailureIncidentForTesting, "H34-11: Cancelled old document read watchdog must not fire onto switched draft")
        releaseD4.signal()

        // Part B: Start slow resource validation, immediately Switch Saved Draft -> validation cancelled & watchdog silent!
        let releaseVal = DispatchSemaphore(value: 0)
        defer { releaseVal.signal() }
        var valDone = false
        win.applyResourceSelectionAsync([img], validator: { _, _, _, _ in
            _ = releaseVal.wait(timeout: .now() + 5.0)
            return true
        }) { _ in valDone = true }
        XCTAssertTrue(win.isValidatingResources)
        XCTAssertFalse(win.isSaveEnabledForTesting)

        win.switchToAlternateSnapshotForTesting()
        XCTAssertFalse(win.isValidatingResources, "H34-11: Switch Saved Draft must cancel active resource validation")
        XCTAssertTrue(win.isSaveEnabledForTesting)
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.22))
        XCTAssertNil(win.lastFailureIncidentForTesting, "H34-11: Cancelled old resource validation watchdog must not fire onto switched draft")
        releaseVal.signal()
        _ = waitUntil(timeout: 2.0) { valDone }
    }

    // MARK: - H-12 (P2): Slow attachment review coalesces duplicates, isolates list scans, and enforces timeout + concurrency cap

    @MainActor
    func testH34_12_slowAttachmentReviewCoalescesIsolatesListScansAndEnforcesTimeout() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h34-12", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let job = FeedbackAttachmentJob(
            incident: ErrorFeedback.capture(.general, stage: "h34-12"),
            notes: "",
            includeDiagnostics: false,
            document: "# Attachment Doc\n",
            displayName: "doc.md",
            fingerprint: "fp-1",
            key: "job-key-1",
            receipt: nil,
            sharePublic: false
        )

        let defaults = makeIsolatedDefaults()
        let ctrl = FeedbackFollowUpController(
            file: dir.appendingPathComponent("history.json"),
            openURL: { _ in true },
            defaults: defaults,
            attachmentScanProvider: {
                FeedbackAttachmentMetadataScanResult(jobs: [job], unreadableIncidentIDs: [], corruptIncidentIDs: [])
            }
        )
        ctrl.attachmentReviewTimeoutForTesting = 0.12
        ctrl.maxConcurrentAttachmentReviewReadsForTesting = 1

        let loadLock = NSLock()
        var loadCalls = 0
        let enteredLoad = DispatchSemaphore(value: 0)
        let releaseLoad = DispatchSemaphore(value: 0)
        defer { releaseLoad.signal() }
        ctrl.attachmentMetadataLoaderForTesting = { _ in
            loadLock.lock(); loadCalls += 1; loadLock.unlock()
            enteredLoad.signal()
            _ = releaseLoad.wait(timeout: .now() + 5.0)
            return job
        }

        // Duplicate clicks on same job coalesce into ONE read!
        var outcome1: AttachmentReviewOutcome?
        var outcome2: AttachmentReviewOutcome?
        ctrl.reviewAttachmentJobWithOutcome(job) { outcome1 = $0 }
        XCTAssertEqual(enteredLoad.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(ctrl.isReviewingAttachment(job))
        ctrl.reviewAttachmentJobWithOutcome(job) { outcome2 = $0 }

        // Attachment list refresh runs on isolated attachmentIOQueue and finishes immediately despite blocked review!
        var scanRefreshed = false
        ctrl.reloadAttachmentJobs(explicitRefresh: true) { scanRefreshed = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { scanRefreshed },
                      "H34-12: Blocked attachment review must NOT block attachment list scans")

        // Logical timeout settles BOTH coalesced callers with .readFailed + ETIMEDOUT + Retry Review!
        XCTAssertTrue(waitUntil(timeout: 2.0) { outcome1 != nil && outcome2 != nil })
        XCTAssertEqual(outcome1, .readFailed)
        XCTAssertEqual(outcome2, .readFailed)
        XCTAssertFalse(ctrl.isReviewingAttachment(job))
        XCTAssertNotNil(ctrl.scopedFailures[.attachmentReview(job.incident.id, job.key)])
        loadLock.lock()
        let callsAfterCoalesce = loadCalls
        loadLock.unlock()
        XCTAssertEqual(callsAfterCoalesce, 1, "H34-12: Duplicate clicks on same job must coalesce into a single metadata read")

        // Retrying while stalled worker still occupies physical slot fails fast with EBUSY (bounded)!
        var retryOutcome: AttachmentReviewOutcome?
        ctrl.reviewAttachmentJobWithOutcome(job) { retryOutcome = $0 }
        XCTAssertEqual(retryOutcome, .readFailed)
        loadLock.lock()
        let callsAfterCappedRetry = loadCalls
        loadLock.unlock()
        XCTAssertEqual(callsAfterCappedRetry, 1)

        releaseLoad.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { ctrl.activePhysicalReviewReadCountForTesting == 0 })
    }

    // MARK: - H-13 (P2): Unlink Issue updates Dock badge immediately even when history persistence fails

    @MainActor
    func testH34_13_unlinkIssueClearsDockBadgeImmediatelyWhenHistoryWriteFails() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h34-13", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let historyURL = dir.appendingPathComponent("history.json")
        let incidentID = UUID()
        let issue = FeedbackIssue(number: 77, title: "Test", body: "Incident: \(incidentID.uuidString)", author: "reporter", createdAt: Date())
        let reply = FeedbackReply(id: 501, author: "maintainer", body: "Thanks!", createdAt: Date())
        var state = FeedbackFollowUpState()
        state.register(incident: incidentID, date: Date())
        try state.associate(incident: incidentID, candidates: [issue], manual: true, bodyAlreadyVerified: true)
        state.merge(number: 77, replies: [reply])
        try state.save(to: historyURL)

        let defaults = makeIsolatedDefaults()
        let ctrl = FeedbackFollowUpController(
            file: historyURL,
            openURL: { _ in true },
            defaults: defaults,
            attachmentScanProvider: { FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: []) }
        )
        XCTAssertTrue(waitUntil { ctrl.unreadCount == 1 })

        var badgeUpdates: [String?] = []
        ctrl.onDockBadgeUpdatedForTesting = { badgeUpdates.append($0) }
        // Make history storage unwritable!
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

        ctrl.confirmUnlinkIssueForTesting = { id, num in id == incidentID && num == 77 }
        var unlinkSaved: Bool?
        ctrl.unlinkIssue(for: incidentID, expectedIssueNumber: 77) { unlinkSaved = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { unlinkSaved != nil })
        XCTAssertEqual(unlinkSaved, false, "History write should fail on read-only directory")
        XCTAssertEqual(ctrl.unreadCount, 0)
        XCTAssertFalse(badgeUpdates.isEmpty, "H34-13: Unlink Issue must emit immediate Dock badge update even when history write fails")
        XCTAssertNil(badgeUpdates.last ?? "non-nil", "H34-13: Dock badge must clear to nil when last unread reply is unlinked")
    }

    // MARK: - H-14 (P2): Incomplete legacy v1 repair journal with preEditors but missing editorsRestored stays unresolved

    func testH34_14_incompleteLegacyRepairRecordWithPreEditorsAndMissingFlagIsPreservedUnresolved() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h34-14", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Incomplete legacy v1 record: preEditors present, editorsRestored missing!
        let incompleteLedger = dir.appendingPathComponent("incomplete-v1.json")
        let incompleteJSON = #"{"schemaVersion":1,"transactionState":"active","preEditors":{"public.markdown":"com.example.Editor"}}"#
        try incompleteJSON.write(to: incompleteLedger, atomically: true, encoding: .utf8)

        let reconciledIncomplete = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: incompleteLedger,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in "com.xykong.Markdown" },
            setEditorProvider: { _, _ in noErr }
        )
        XCTAssertFalse(reconciledIncomplete,
                       "H34-14: Legacy active journal with preEditors and missing editorsRestored must remain unresolved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: incompleteLedger.path),
                      "H34-14: Incomplete legacy journal must be preserved on disk for recovery")

        // 2. Valid order-only legacy v1 journal (NO preEditors / preEditorRoles baseline) still reconciles cleanly!
        let orderOnlyLedger = dir.appendingPathComponent("order-only-v1.json")
        let orderOnlyJSON = #"{"schemaVersion":1,"transactionState":"active","userHasOrderedIntent":false,"displayOrderIntent":false}"#
        try orderOnlyJSON.write(to: orderOnlyLedger, atomically: true, encoding: .utf8)

        let reconciledOrderOnly = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: orderOnlyLedger,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in "com.example.Editor" },
            setEditorProvider: { _, _ in noErr }
        )
        XCTAssertTrue(reconciledOrderOnly, "Valid order-only legacy journal must still reconcile cleanly")
        XCTAssertFalse(FileManager.default.fileExists(atPath: orderOnlyLedger.path))
    }

    // MARK: - H-15 (P3): Stop Tracking on last report retires reply-sync failure and ignores obsolete pending sync

    @MainActor
    func testH34_15_stopTrackingLastReportRetiresReplySyncFailureAndIgnoresLateSyncResult() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h34-15", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Round34HostMockProtocol.self]
        Round34HostMockProtocol.setHandler { _ in (0, [:], Data()) } // offline error (no rate limit)

        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "feedback.followReplies")
        let ctrl = FeedbackFollowUpController(
            file: dir.appendingPathComponent("history.json"),
            session: URLSession(configuration: config),
            openURL: { _ in true },
            defaults: defaults,
            attachmentScanProvider: { FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: []) },
            directRegistrationDirectory: dir.appendingPathComponent("direct-reg", isDirectory: true)
        )
        let inc = ErrorFeedback.capture(.general, stage: "h34-15")
        ctrl.register(inc)
        XCTAssertTrue(waitUntil(timeout: 4.0) { ctrl.scopedFailures[.replySync] != nil })
        XCTAssertEqual(ctrl.scopedFailures[.replySync]?.recoveryTitle, "Check Now")

        // Click Stop Tracking on the sole report -> reply-sync failure & status must retire immediately!
        ctrl.untrack(inc.id)
        XCTAssertTrue(ctrl.state.reports.isEmpty)
        XCTAssertNil(ctrl.scopedFailures[.replySync],
                     "H34-15: Stop Tracking on the last report must retire unrecoverable Check Now failure banner")
        XCTAssertFalse(ctrl.orderedBannerFailures.contains(where: { $0.key == FollowUpOperationKey.replySync }))
        XCTAssertFalse(ctrl.status.contains("Could not check replies"))
    }

    // MARK: - H-16 (P3): Quick Look self-test and other CLI mode argument errors use distinct stages and accurate recovery

    func testH34_16_quickLookCLIArgumentValidationUsesModeSpecificStagesAndSelfTestGuidance() {
        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        let cases: [(args: [String], expectedMode: String, expectedStage: String, mustContain: String, mustNotContain: String?)] = [
            (["FluxMarkdown", "--quicklook-self-test", "--probe-token", "bad"],
             "--quicklook-self-test", "self-test-validate-arguments", "--quicklook-self-test", "--repair-quicklook"),
            (["FluxMarkdown", "--repair-quicklook", "--editor-state"],
             "--repair-quicklook", "repair-validate-arguments", "--repair-quicklook", nil),
            (["FluxMarkdown", "--quicklook-diagnostics", "extra"],
             "--quicklook-diagnostics", "diagnostics-validate-arguments", "--quicklook-diagnostics", "--repair-quicklook"),
            (["FluxMarkdown", "--default-md-state", "extra"],
             "--default-md-state", "default-state-validate-arguments", "--default-md-state", "--repair-quicklook"),
            (["FluxMarkdown", "--register-only", "extra"],
             "--register-only", "register-validate-arguments", "--register-only", "--repair-quicklook")
        ]

        for item in cases {
            let parsed = CLIArgumentRouter.parse(item.args)
            guard case .invalid(let msg, let mode) = parsed else {
                XCTFail("Expected .invalid for \(item.args)")
                continue
            }
            XCTAssertEqual(mode, item.expectedMode)
            for locale in locales {
                let output = CLIErrorGuidance.formatInvalidInvocation(message: msg, mode: mode, languagePreference: locale)
                XCTAssertTrue(output.contains("Stage: \(item.expectedStage)"),
                              "Expected Stage: \(item.expectedStage) for \(item.expectedMode) in \(locale); got:\n\(output)")
                let stageOccurrences = output.components(separatedBy: "Stage: \(item.expectedStage)").count - 1
                XCTAssertGreaterThanOrEqual(stageOccurrences, 2,
                              "Expected allowlisted Stage: \(item.expectedStage) in both CLI header and diagnostic summary for \(item.expectedMode) in \(locale)")
                XCTAssertTrue(output.contains(item.mustContain),
                              "Expected recovery command \(item.mustContain) in \(locale)")
                if let forbidden = item.mustNotContain {
                    XCTAssertFalse(output.contains(forbidden),
                                   "H34-16: \(item.expectedMode) validation error in \(locale) must NOT suggest \(forbidden)")
                }
            }
        }
    }

    // MARK: - B-28 (P2): Bounded subprocess helper skips posix_spawn when setup exhausts the timeout budget

    func testB34_28_boundedSubprocessSkipsSpawnWhenWriteStdinExhaustsBudget() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("b34-28", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sentinelFile = dir.appendingPathComponent("spawned.marker")
        let probeExe = dir.appendingPathComponent("sentinel.sh")
        let script = "#!/bin/sh\necho spawned > '\(sentinelFile.path)'\nexit 0\n"
        try script.write(to: probeExe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: probeExe.path)

        let res = try runBoundedSubprocess(
            executable: probeExe.path,
            arguments: [],
            stdinData: Data("payload".utf8),
            timeout: 0.05,
            temporaryParentDirectory: dir,
            writeStdin: { data, url in
                Thread.sleep(forTimeInterval: 0.12)
                try data.write(to: url)
            }
        )
        XCTAssertTrue(res.timedOut, "B34-28: Exhausting timeout during writeStdin must report timedOut=true")
        XCTAssertEqual(res.terminationStatus, 124)
        XCTAssertFalse(res.unresolvedOwnership)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinelFile.path),
                       "B34-28: Child executable must NOT be spawned after setup exhausts the monotonic deadline")
    }
}
