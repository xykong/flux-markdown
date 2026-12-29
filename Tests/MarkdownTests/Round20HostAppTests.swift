import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class R20MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, URL?, [String: String], Data))?
    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (status, overrideURL, headers, body) = try handler(req)
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let response = HTTPURLResponse(
                    url: overrideURL ?? req.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

/// Regression tests for ALL 18 Round 20 Host App & CLI findings (`H20-01..H20-18`).
final class Round20HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round20-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R20MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R20MockURLProtocol.handler = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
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
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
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
        WindowAccessor.canonicalPathResolverForTesting = nil
        WindowAccessor.delayedFrameSchedulerForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsMaterialSpillFlushOverrideForTesting = nil
        AppDelegate.terminationMaterialSpillFlusherForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R20MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    @MainActor
    private func makeFollowUpController(
        session: URLSession? = nil,
        fileName: String = "follow-up.json",
        openURL: @escaping (URL) -> Bool = { _ in true },
        attachmentScanProvider: (() -> FeedbackAttachmentMetadataScanResult)? = nil
    ) -> FeedbackFollowUpController {
        let fileURL = isolation.rootDirectory.appendingPathComponent(fileName)
        let suiteName = "com.xykong.Markdown.r20.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: "feedback.followReplies")
        let ctrl = FeedbackFollowUpController(
            file: fileURL,
            session: session ?? makeMockSession(),
            openURL: openURL,
            defaults: defaults,
            attachmentScanProvider: attachmentScanProvider,
            sharedPreference: nil
        )
        return ctrl
    }

    // MARK: - H20-01: Two failed document choices with fallback paste preserve edited A, S, F, and A's resources

    func testH20_01_SecondFailedDocumentChoicePreservesPreviousEditedDocumentAndResources() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-01", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("docA.md")
        let imgA = dir.appendingPathComponent("chart.png")
        let unreadableB = dir.appendingPathComponent("missingB.md")
        let unreadableC = dir.appendingPathComponent("missingC.md")
        try "![chart](chart.png)\nOriginal A\n".write(to: docA, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: imgA)

        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(incident)
        let win = FeedbackMaterialWindow(draft)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        // 1. Enter fragment S.
        win.setEditorTextForTesting("# Fragment S\n")
        XCTAssertEqual(win.sampleTextForTesting, "# Fragment S\n")

        // 2. Choose document A, attach resource chart.png, and edit A locally.
        win.applyChosenDocument(docA)
        let attachExp = expectation(description: "attach resource")
        win.applyResourceSelectionAsync([imgA], validator: { _, _, _, _ in true }) { ok in
            XCTAssertTrue(ok)
            attachExp.fulfill()
        }
        wait(for: [attachExp], timeout: 5.0)
        win.setEditorTextForTesting("![chart](chart.png)\nEdited A Locally\n")
        XCTAssertEqual(win.currentResourcesForTesting, [imgA])

        // 3. Choose unreadable B -> moves Edited A into previousDocumentSlot.
        win.applyChosenDocument(unreadableB)
        XCTAssertEqual(win.previousDocumentTextForTesting, "![chart](chart.png)\nEdited A Locally\n")

        // 4. Paste fallback F into empty editor -> creates fallback documentSlot F.
        win.setEditorTextForTesting("# Fallback F\n")
        XCTAssertEqual(win.documentTextForTesting, "# Fallback F\n")

        // 5. Choose unreadable C -> MUST archive Edited A (with chart.png!) into retainedAlternates before displacing previousDocumentSlot with F!
        win.applyChosenDocument(unreadableC)
        XCTAssertEqual(win.sampleTextForTesting, "# Fragment S\n")
        XCTAssertEqual(win.previousDocumentTextForTesting, "# Fallback F\n")
        XCTAssertTrue(win.hasAlternateSnapshotForTesting, "Displaced previousDocumentSlot (Edited A) must be archived into retainedAlternates")
        let archivedA = try XCTUnwrap(win.allRetainedAlternatesForTesting.first(where: { $0.documentSlot?.text == "![chart](chart.png)\nEdited A Locally\n" }))
        XCTAssertEqual(archivedA.documentSlot?.resources, [imgA], "Edited A's selected resources must remain intact")

        // 6. Restore brings back F, and Switch Saved Draft brings back Edited A with chart.png!
        win.restorePreviousDocument()
        XCTAssertEqual(win.documentTextForTesting, "# Fallback F\n")
        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.documentTextForTesting, "![chart](chart.png)\nEdited A Locally\n")
        XCTAssertEqual(win.currentResourcesForTesting, [imgA])

        // 7. Close and reopen: S, F, and Edited A remain separately preserved!
        win.window?.close()
        let win2 = FeedbackMaterialWindow(draft)
        openedWindows.append(win2.window!)
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(win2.sampleTextForTesting, "# Fragment S\n")
        XCTAssertEqual(win2.documentTextForTesting, "![chart](chart.png)\nEdited A Locally\n")
        XCTAssertEqual(win2.currentResourcesForTesting, [imgA])
        XCTAssertTrue(win2.allRetainedAlternatesForTesting.contains(where: { $0.documentSlot?.text == "# Fallback F\n" }))
    }

    // MARK: - H20-02: Saving one slot does NOT clear quit warning for unsaved sibling slots

    func testH20_02_SavingOneSlotRetainsQuitWarningUntilAllPopulatedSlotsAreSaved() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-02", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 2048
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 2048

        let docURL = dir.appendingPathComponent("doc.md")
        let docBody = String(repeating: "D", count: 1600)
        try docBody.write(to: docURL, atomically: true, encoding: .utf8)

        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let win = FeedbackMaterialWindow(IncidentDraft(incident))
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        // Populate BOTH fragment (1600 B) and complete document (1600 B) -> aggregate > 2048 B entry cap -> spill fails!
        let fragBody = String(repeating: "F", count: 1600)
        win.setEditorTextForTesting(fragBody)
        win.applyChosenDocument(docURL)
        win.selectModeForTesting(0) // fragment active

        var alerted = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            alerted = true
            return .keepOpen
        }
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isSpillSaveInFlightForTesting && alerted })
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures, "Failed aggregate spill must arm quit warning")

        // Save ONLY the active fragment via Save Plain Text -> complete document is STILL unsaved!
        let fragDest = dir.appendingPathComponent("frag.md")
        win.savePlainTextDestinationProviderForTesting = { fragDest }
        var savedFrag = false
        win.savePlainTextDraftForTesting { savedFrag = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { savedFrag })
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                      "Saving only fragment must NOT clear quit warning while complete document remains unsaved")

        // Now switch to complete document and save it too -> ALL populated slots are now durable -> quit warning clears!
        win.selectModeForTesting(1)
        let docDest = dir.appendingPathComponent("doc-saved.md")
        win.savePlainTextDestinationProviderForTesting = { docDest }
        var savedDoc = false
        win.savePlainTextDraftForTesting { savedDoc = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { savedDoc })
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                       "Saving all populated slots must clear quit warning")
    }

    // MARK: - H20-03: Opening an oversized spill keeps disk copy intact & dirty edits flush on Command-Q

    func testH20_03_RestoredOversizedSpillSurvivesOpenAndDirtyEditsFlushOnTermination() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-03", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32768
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65536

        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(incident)
        let initialOversized = String(repeating: "A", count: 4096)

        // 1. Spill oversized draft on close.
        let win1 = FeedbackMaterialWindow(draft)
        openedWindows.append(win1.window!)
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting })
        win1.setSourceTextForTesting(initialOversized)
        XCTAssertFalse(win1.windowShouldClose(win1.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win1.isSpillSaveInFlightForTesting && win1.isClosedForTesting })
        let spillURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillURL.path))

        // 2. Reopen same incident, wait for probe + I/O drain, and check disk copy STILL exists!
        let win2 = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        openedWindows.append(win2.window!)
        XCTAssertTrue(waitUntil(timeout: 5.0) { win2.hasCompletedInitialSpillProbeForTesting && !win2.isSpillRestoreInFlightForTesting })
        XCTAssertEqual(win2.editorTextForTesting, initialOversized)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillURL.path),
                      "Opening an oversized saved draft must NOT delete its only durable disk copy")

        // Quitting unchanged restored draft verifies the backing file off-main (H24-11), performs
        // NO rewrite, and keeps the exact durable bytes and file revision intact.
        let beforeRev = PrivateFileWriter.lstatRevision(at: spillURL)
        let beforeBytes = try Data(contentsOf: spillURL)
        let verifyBatchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(verifyBatchID, "H24-11: Unchanged restored draft must verify backing file off-main before approving quit")
        var verifyOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: verifyBatchID, timeout: 5.0) { verifyOK = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { verifyOK == true && !win2.isSpillSaveInFlightForTesting })
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillURL.path))
        XCTAssertEqual(PrivateFileWriter.lstatRevision(at: spillURL), beforeRev, "Unchanged backing file must not be rewritten")
        XCTAssertEqual(try Data(contentsOf: spillURL), beforeBytes)

        // 3. Make a NEW dirty edit while open, then request app termination via MarkdownAppDelegate!
        let editedOversized = String(repeating: "B", count: 4096)
        win2.setSourceTextForTesting(editedOversized)
        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchID, "Open window with dirty edits relative to adopted spill must trigger tracked termination save")
        var flushedOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 5.0) { flushedOK = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { flushedOK == true })

        // Verify the sole durable disk spill now contains the NEW edited bytes!
        let remainingSpills = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(incident.id.uuidString) && $0.pathExtension == "json" }
        XCTAssertEqual(remainingSpills.count, 1)
        let rawOnDisk = try Data(contentsOf: try XCTUnwrap(remainingSpills.first))
        let rawStr = String(decoding: rawOnDisk, as: UTF8.self)
        XCTAssertTrue(rawStr.contains(String(repeating: "B", count: 64)), "Termination flush must persist newer dirty edits to disk")
        XCTAssertFalse(rawStr.contains(String(repeating: "A", count: 64)))
    }

    // MARK: - H20-04: Save Oldest Draft preserves unique notes across every retained version while respecting diagnostic exclusions

    @MainActor
    func testH20_04_SaveOldestDraftPreservesUniqueNotesFromRetainedVersions() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-04", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32768
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65536

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.includeDiagnostics = false
        store.notes = "Notes A from earlier version"
        let oldestID = store.trackingIncident.id

        // Spill oversized fragment with notes A.
        let win1 = FeedbackMaterialWindow(IncidentDraft(store.trackingIncident))
        openedWindows.append(win1.window!)
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting })
        win1.draft.notes = "Notes A from earlier version"
        win1.draft.textEditRevision = ErrorFeedback.nextEditRevision(for: oldestID)
        win1.draft.includeDiagnostics = false
        win1.setSourceTextForTesting(String(repeating: "X", count: 2048))
        XCTAssertFalse(win1.windowShouldClose(win1.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win1.isSpillSaveInFlightForTesting && win1.isClosedForTesting })

        // Reopen with conflict during probe -> Keep Both retains alternate version carrying Notes A while active/parent has Notes B!
        let spillReadGate = DispatchSemaphore(value: 0)
        let spillReadEntered = expectation(description: "spill read entered")
        var didBlock = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if !didBlock {
                didBlock = true
                spillReadEntered.fulfill()
                _ = spillReadGate.wait(timeout: .now() + 5.0)
            }
            return try Data(contentsOf: url)
        }
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        let draftB = IncidentDraft(store.trackingIncident)
        draftB.notes = "Notes B on parent"
        draftB.textEditRevision = ErrorFeedback.nextEditRevision(for: oldestID)
        draftB.includeDiagnostics = false
        let win2 = FeedbackMaterialWindow(draftB)
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        openedWindows.append(win2.window!)
        wait(for: [spillReadEntered], timeout: 5.0)
        win2.setSourceTextForTesting("# Edited Fragment B\n")
        spillReadGate.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { win2.hasCompletedInitialSpillProbeForTesting && win2.hasSpillConflictForTesting })

        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        win2.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win2.hasSpillConflictForTesting && win2.hasAlternateSnapshotForTesting })

        store.notes = "Notes B on parent"
        store.includeDiagnostics = false

        // Archive oldest draft + 9 more drafts to reach the 10-draft archive limit.
        for i in 1...10 {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "Draft \(i)"
        }
        XCTAssertEqual(store.previousDrafts.count, 10)
        XCTAssertEqual(store.oldestEvictableDraftIfStartingNewReport?.id, oldestID)

        let exportURL = dir.appendingPathComponent("oldest-export.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL }
        var finished = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
            XCTAssertTrue(ok)
            finished = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { finished })

        let exported = try String(contentsOf: exportURL, encoding: .utf8)
        XCTAssertTrue(exported.contains("Notes B on parent"), "Export must contain parent notes B")
        XCTAssertTrue(exported.contains("Notes A from earlier version"), "Export must preserve unique notes A from retained alternate version")
        XCTAssertFalse(exported.contains("Observed problem:"), "Excluded diagnostics must remain excluded")
    }

    // MARK: - H20-05: Failed-save material reassembly detects changed/missing materials before copying or saving

    @MainActor
    func testH20_05_FailedSaveReassemblyRejectsSilentMaterialReplacementOrDisappearance() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-05", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 32768

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Parent report for H20-05"
        let oldestID = store.trackingIncident.id

        // Create spilled sample A.
        let win1 = FeedbackMaterialWindow(IncidentDraft(store.trackingIncident))
        openedWindows.append(win1.window!)
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting })
        win1.setSourceTextForTesting("SAMPLE-A-" + String(repeating: "a", count: 800))
        XCTAssertFalse(win1.windowShouldClose(win1.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win1.isSpillSaveInFlightForTesting && win1.isClosedForTesting })

        for i in 1...10 {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "Filler \(i)"
        }

        // Fail spill read during Save Oldest Draft -> creates FailedReportSave with needsMaterialReassembly = true!
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadUnknown) }
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in dir.appendingPathComponent("failed.md") }
        var firstDone = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { ok in
            XCTAssertFalse(ok)
            firstDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { firstDone })
        let failedEntry = try XCTUnwrap(store.failedReportSaves.first)
        XCTAssertTrue(failedEntry.needsMaterialReassembly)

        // Scenario 1: Access recovers, user reopens materials and replaces sample A with private sample B -> Copy MUST NOT silently copy B!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let winEdit = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .general, source: .app)))
        // Open with exact oldestID!
        let oldestDraft = try XCTUnwrap(store.previousDrafts.first(where: { $0.id == oldestID }))
        let winReopen = FeedbackMaterialWindow(IncidentDraft(oldestDraft.incident))
        FeedbackMaterialWindow.registerRetainedForTesting(winReopen)
        openedWindows.append(winReopen.window!)
        openedWindows.append(winEdit.window!)
        XCTAssertTrue(waitUntil { winReopen.hasCompletedInitialSpillProbeForTesting })
        winReopen.setSourceTextForTesting("PRIVATE-SAMPLE-B")

        var copiedText: String?
        var copyDone = false
        var copyOK = true
        _ = store.copyFailedReportSnapshot(failedEntry.id, using: { txt in
            copiedText = txt
            return true
        }) { ok in
            copyOK = ok
            copyDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { copyDone })
        XCTAssertFalse(copyOK, "Copy must reject silently substituting changed private sample B")
        XCTAssertNil(copiedText)
        XCTAssertTrue(store.failedReportSaves.first?.materialsDriftDetected == true)

        // Scenario 2: Spill disappears completely -> Save Elsewhere MUST NOT silently write parent-only text and remove recovery entry!
        winReopen.window?.close()
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        try? FileManager.default.removeItem(at: spillDir)
        let retryDest = dir.appendingPathComponent("retry-absent.md")
        var saveDone = false
        var saveOK = true
        store.retrySaveFailedReportSnapshot(failedEntry.id, to: retryDest) { ok in
            saveOK = ok
            saveDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { saveDone })
        XCTAssertFalse(saveOK, "Save Elsewhere must reject silently succeeding when original spill disappeared")
        XCTAssertFalse(FileManager.default.fileExists(atPath: retryDest.path))
        XCTAssertEqual(store.failedReportSaves.count, 1, "Recovery entry must remain intact after drift/absence")
    }

    // MARK: - H20-06: Ninth failed save does NOT silently drop the first unrecovered snapshot

    @MainActor
    func testH20_06_NinthFailedSaveRetainsFirstUnrecoveredSnapshotInOverflow() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })

        for i in 1...9 {
            store.notes = "UNIQUE-FAILED-NOTE-\(i)"
            let dest = dir.appendingPathComponent("fail-\(i).md")
            var done = false
            store.saveReportAsync(
                to: dest,
                writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) },
                completion: { _ in done = true }
            )
            XCTAssertTrue(waitUntil(timeout: 5.0) { done })
        }

        XCTAssertEqual(store.failedReportSaves.count, 8, "Visible recovery list stays bounded at 8")
        XCTAssertEqual(store.overflowFailedReportSaves.count, 1, "9th failed save must preserve 1st snapshot in overflow")
        XCTAssertEqual(store.allFailedReportSaves.count, 9)
        let firstSnapshot = try XCTUnwrap(store.allFailedReportSaves.first(where: { $0.snapshot.contains("UNIQUE-FAILED-NOTE-1") }))

        // First snapshot remains directly copyable AND becomes visible via revealOlderFailedReportSaves()!
        var copied: String?
        XCTAssertTrue(store.copyFailedReportSnapshot(firstSnapshot.id, using: { txt in
            copied = txt
            return true
        }))
        XCTAssertTrue(copied?.contains("UNIQUE-FAILED-NOTE-1") == true)

        store.revealOlderFailedReportSaves()
        XCTAssertEqual(store.overflowFailedReportSaves.count, 0)
        XCTAssertTrue(store.failedReportSaves.contains(where: { $0.id == firstSnapshot.id }))

        // Only explicit dismissal removes it.
        store.dismissFailedReportSave(firstSnapshot.id)
        XCTAssertFalse(store.allFailedReportSaves.contains(where: { $0.id == firstSnapshot.id }))
    }

    // MARK: - H20-07: Obsolete manual Issue lookup is cancelled on invalid input or Stop Tracking

    @MainActor
    func testH20_07_ManualIssueLookupInvalidatedOnInvalidInputAndUntrack() throws {
        let incident1 = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let incident2 = ErrorIncident(kind: .renderer, source: .app, stage: "display")

        let req1Started = expectation(description: "req1 started")
        let req2Started = expectation(description: "req2 started")
        let release1 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        defer {
            release1.signal()
            release2.signal()
        }

        let issue41JSON = try JSONSerialization.data(withJSONObject: [
            "number": 41,
            "title": "Issue 41",
            "body": "Incident: \(incident1.id.uuidString)",
            "created_at": "2026-12-23T00:00:00Z",
            "html_url": "https://github.com/xykong/flux-markdown/issues/41",
            "user": ["login": "alice"]
        ])
        R20MockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues/41") {
                req1Started.fulfill()
                _ = release1.wait(timeout: .now() + 5.0)
                return (200, req.url, [:], issue41JSON)
            }
            if path.hasSuffix("/issues/42") {
                req2Started.fulfill()
                _ = release2.wait(timeout: .now() + 5.0)
                throw URLError(.timedOut)
            }
            return (404, req.url, [:], Data())
        }

        let ctrl = makeFollowUpController(fileName: "h20-07.json")
        ctrl.register(incident1)
        ctrl.register(incident2)

        // Case 1: Submit #41, then submit invalid URL before #41 returns -> #41 MUST NOT associate or overwrite validation error!
        ctrl.link("https://github.com/xykong/flux-markdown/issues/41", incident: incident1.id)
        wait(for: [req1Started], timeout: 5.0)
        ctrl.link("not-a-valid-url", incident: incident1.id)
        XCTAssertEqual(ctrl.scopedFailures[.manualLink(incident1.id)]?.incident.stage, "follow-up-manual-link-url")
        release1.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertNil(ctrl.state.reports.first(where: { $0.incident == incident1.id })?.issue,
                     "Stale lookup for #41 must not associate after invalid input superseded it")
        XCTAssertEqual(ctrl.scopedFailures[.manualLink(incident1.id)]?.incident.stage, "follow-up-manual-link-url")

        // Case 2: Submit #42 on incident2, untrack incident2 before #42 fails -> removed row MUST NOT emit verification failure/status!
        ctrl.link("https://github.com/xykong/flux-markdown/issues/42", incident: incident2.id)
        wait(for: [req2Started], timeout: 5.0)
        ctrl.untrack(incident2.id)
        release2.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertNil(ctrl.scopedFailures[.manualLink(incident2.id)],
                     "Stopped/untracked row must not receive late manual-link verification failure")
    }

    // MARK: - H20-08: Manual Issue verification binds response URL and number strictly to requested Issue

    @MainActor
    func testH20_08_ManualVerificationRejectsRedirectedOrMismatchedIssueNumber() throws {
        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let issue73JSON = try JSONSerialization.data(withJSONObject: [
            "number": 73,
            "title": "Transferred Issue 73",
            "body": "Incident: \(incident.id.uuidString)",
            "created_at": "2026-12-23T00:00:00Z",
            "html_url": "https://github.com/xykong/flux-markdown/issues/73",
            "user": ["login": "alice"]
        ])

        // Case A: Redirected final URL (/issues/73) when requesting /issues/41.
        R20MockURLProtocol.handler = { _ in
            let redirected = URL(string: "https://api.github.com/repos/xykong/flux-markdown/issues/73")!
            return (200, redirected, [:], issue73JSON)
        }
        let ctrlA = makeFollowUpController(fileName: "h20-08-a.json")
        ctrlA.register(incident)
        ctrlA.link("https://github.com/xykong/flux-markdown/issues/41", incident: incident.id)
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrlA.scopedFailures[.manualLink(incident.id)] != nil })
        XCTAssertNil(ctrlA.state.reports.first(where: { $0.incident == incident.id })?.issue,
                     "Redirected Issue #73 must not be silently linked when #41 was requested")

        // Case B: Same URL (/issues/41) returning mismatched payload number 73.
        R20MockURLProtocol.handler = { req in
            return (200, req.url, [:], issue73JSON)
        }
        let ctrlB = makeFollowUpController(fileName: "h20-08-b.json")
        ctrlB.register(incident)
        ctrlB.link("https://github.com/xykong/flux-markdown/issues/41", incident: incident.id)
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrlB.scopedFailures[.manualLink(incident.id)] != nil })
        XCTAssertNil(ctrlB.state.reports.first(where: { $0.incident == incident.id })?.issue,
                     "Payload with mismatched number 73 must not be linked when #41 was requested")
    }

    // MARK: - H20-09: Confirmed Unlink Issue frees a conflicting Issue durably across relaunch

    @MainActor
    func testH20_09_UnlinkIssueOnOwningReportAllowsReassigningConflictingIssueAfterRelaunch() throws {
        let now = Date()
        let fileURL = isolation.rootDirectory.appendingPathComponent("h20-09.json")
        let incidentA = UUID()
        let incidentB = UUID()
        let issue7 = FeedbackIssue(number: 7, title: "Issue 7", body: "", author: "a", createdAt: now)
        let issue9 = FeedbackIssue(number: 9, title: "Issue 9", body: "", author: "b", createdAt: now)

        // Persist report A linked to #7, and report B linked to #9 with conflicting candidate #7.
        var initialState = FeedbackFollowUpState()
        initialState.register(incident: incidentA, date: now)
        initialState.register(incident: incidentB, date: now)
        try initialState.associate(incident: incidentA, candidates: [issue7], manual: true, compact: false)
        try initialState.associate(incident: incidentB, candidates: [issue9], manual: true, compact: false)
        // Inject conflicting candidate #7 on B via recovered merge (session B=#7 merged against disk A=#7, B=#9).
        var sessionBConflict = FeedbackFollowUpState()
        sessionBConflict.register(incident: incidentB, date: now)
        try sessionBConflict.associate(incident: incidentB, candidates: [issue7], manual: true, compact: false)
        sessionBConflict.mergeRecoveredDiskHistory(initialState, compact: false)
        let encoded = try JSONEncoder().encode(sessionBConflict)
        try encoded.write(to: fileURL)

        // Relaunch controller from disk!
        let ctrl = makeFollowUpController(fileName: "h20-09.json")
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrl.state.reports.count == 2 })
        XCTAssertEqual(ctrl.state.reports.first(where: { $0.incident == incidentA })?.issue?.number, 7)
        XCTAssertEqual(ctrl.state.reports.first(where: { $0.incident == incidentB })?.issue?.number, 9)
        XCTAssertEqual(ctrl.state.reports.first(where: { $0.incident == incidentB })?.conflictingIssue?.number, 7)

        // Switching B to #7 initially fails because A owns #7.
        ctrl.resolveIssueConflict(incident: incidentB, adoptConflicting: true)
        XCTAssertNotNil(ctrl.scopedFailures[.conflictResolve(incidentB)])

        // Now unlink #7 from report A (confirmed) and wait for durable persistence!
        ctrl.confirmUnlinkIssueForTesting = { id, num in
            id == incidentA && num == 7
        }
        var unlinkedSaved = false
        ctrl.unlinkIssue(for: incidentA, expectedIssueNumber: 7) { saved in
            unlinkedSaved = saved
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { unlinkedSaved })
        XCTAssertNil(ctrl.state.reports.first(where: { $0.incident == incidentA })?.issue)
        XCTAssertNil(ctrl.scopedFailures[.conflictResolve(incidentB)])

        // Now switching B to #7 succeeds and persists durably across relaunch!
        ctrl.resolveIssueConflict(incident: incidentB, adoptConflicting: true)
        XCTAssertEqual(ctrl.state.reports.first(where: { $0.incident == incidentB })?.issue?.number, 7)
        XCTAssertNil(ctrl.state.reports.first(where: { $0.incident == incidentB })?.conflictingIssue)

        // Drain persistence and reload in fresh controller instance to verify durability.
        let persisted = expectation(description: "persist after reassign")
        Task { @MainActor in
            await ctrl.waitForPersistenceForTesting()
            persisted.fulfill()
        }
        wait(for: [persisted], timeout: 5.0)

        let relaunched = makeFollowUpController(fileName: "h20-09.json")
        XCTAssertTrue(waitUntil(timeout: 5.0) { relaunched.state.reports.count == 2 })
        XCTAssertNil(relaunched.state.reports.first(where: { $0.incident == incidentA })?.issue)
        XCTAssertEqual(relaunched.state.reports.first(where: { $0.incident == incidentB })?.issue?.number, 7)
    }

    // MARK: - H20-10: Issue open/copy recovery retires on Issue switch so displayed URL and copied URL always match

    @MainActor
    func testH20_10_SwitchingPrimaryIssueRetiresStaleIssueOpenAndCopyLinkRecovery() throws {
        let now = Date()
        let fileURL = isolation.rootDirectory.appendingPathComponent("h20-10.json")
        let incidentID = UUID()
        let issue7 = FeedbackIssue(number: 7, title: "Issue 7", body: "", author: "a", createdAt: now)
        let issue9 = FeedbackIssue(number: 9, title: "Issue 9", body: "", author: "b", createdAt: now)

        var state = FeedbackFollowUpState()
        state.register(incident: incidentID, date: now)
        try state.associate(incident: incidentID, candidates: [issue7], manual: true, compact: false)
        var conflict = FeedbackFollowUpState()
        conflict.register(incident: incidentID, date: now)
        try conflict.associate(incident: incidentID, candidates: [issue9], manual: true, compact: false)
        conflict.mergeRecoveredDiskHistory(state, compact: false)
        try JSONEncoder().encode(conflict).write(to: fileURL)

        let ctrl = makeFollowUpController(fileName: "h20-10.json", openURL: { _ in false })
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrl.state.reports.count == 1 })

        // Fail Open and then Copy Link for #7.
        XCTAssertFalse(ctrl.openIssueURL(issue7.url, forIncident: incidentID))
        let key7 = FeedbackFollowUpController.issueCopyKey(incident: incidentID, issueNumber: 7)
        XCTAssertFalse(ctrl.copyReplyLink(issue7.url, forItemID: key7, writer: { _ in false }))
        XCTAssertEqual(ctrl.failedCopyLinks[key7], issue7.url)
        XCTAssertEqual(ctrl.failedIssueOpenURLByIncident[incidentID], issue7.url)

        // Switch primary Issue from #7 to #9 -> stale #7 open/copy failure MUST retire!
        ctrl.resolveIssueConflict(incident: incidentID, adoptConflicting: true)
        XCTAssertEqual(ctrl.state.reports.first?.issue?.number, 9)
        XCTAssertNil(ctrl.failedCopyLinks[key7], "Stale #7 failedCopyLink must be retired on switching to #9")
        XCTAssertNil(ctrl.failedIssueOpenURLByIncident[incidentID])
        XCTAssertNil(ctrl.scopedFailures[.issueOpen(incidentID)])

        // Failing open & copy on #9 binds specifically to #9's URL.
        XCTAssertFalse(ctrl.openIssueURL(issue9.url, forIncident: incidentID))
        let key9 = FeedbackFollowUpController.issueCopyKey(incident: incidentID, issueNumber: 9)
        XCTAssertFalse(ctrl.copyReplyLink(issue9.url, forItemID: key9, writer: { _ in false }))
        let displayed = try XCTUnwrap(ctrl.failedCopyLinks[key9])
        var copied: String?
        XCTAssertTrue(ctrl.copyReplyLink(displayed, forItemID: key9, writer: { s in copied = s; return true }))
        XCTAssertEqual(copied, displayed.absoluteString)
        XCTAssertEqual(displayed, issue9.url)
    }

    // MARK: - H20-11: Post-hydration second metadata read I/O error returns .readFailed instead of .changedOrRemoved

    @MainActor
    func testH20_11_SecondAttachmentMetadataReadIOErrorReturnsReadFailedWithRetryIncident() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(incident)
        draft.notes = "Attachment notes"
        draft.materialContext = FeedbackMaterialContext(document: "# Hi\n", sample: nil, originalURL: nil, provenance: "test", displayName: "hi.md")
        let zipURL = try draft.prepareDocumentAttachment()
        let job = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: draft.attachmentZipSHA256)

        let ctrl = makeFollowUpController(fileName: "h20-11.json")
        var readCalls = 0
        ctrl.attachmentMetadataLoaderForTesting = { _ in
            readCalls += 1
            if readCalls == 1 { return job }
            throw CocoaError(.fileReadNoPermission)
        }

        var outcome: AttachmentReviewOutcome?
        ctrl.reviewAttachmentJobWithOutcome(job) { outcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { outcome != nil })
        XCTAssertEqual(outcome, .readFailed, "Transient I/O error on second metadata read must return .readFailed, NOT .changedOrRemoved")
        let failure = try XCTUnwrap(ctrl.scopedFailures[.attachmentReview(incident.id, job.key)])
        XCTAssertEqual(failure.recoveryTitle, "Retry Review")

        // Retry after read recovers opens the review cleanly!
        var openedDraft: IncidentDraft?
        ctrl.showReviewedDraftHandler = { openedDraft = $0 }
        ctrl.attachmentMetadataLoaderForTesting = { _ in job }
        var retryOutcome: AttachmentReviewOutcome?
        ctrl.reviewAttachmentJobWithOutcome(job) { retryOutcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { retryOutcome != nil })
        XCTAssertEqual(retryOutcome, .opened)
        XCTAssertNotNil(openedDraft)
    }

    // MARK: - H20-12: Truncated TSV completeness warning survives a full progress stderr pipe via bounded terminal output

    func testH20_12_TruncatedTSVCompletenessWarningDeliveredThroughBoundedTerminalPath() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-12", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inURL = dir.appendingPathComponent("big.tsv")
        let outURL = dir.appendingPathComponent("big.pdf")
        try "a\tb\n1\t2\n".write(to: inURL, atomically: true, encoding: .utf8)

        // Create a real POSIX stderr pipe and fill its kernel buffer so the initial progress write blocks!
        var stderrFds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stderrFds), 0)
        var stdoutFds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutFds), 0)
        defer {
            Darwin.close(stderrFds[0]); Darwin.close(stderrFds[1])
            Darwin.close(stdoutFds[0]); Darwin.close(stdoutFds[1])
        }
        // Temporarily make write end non-blocking to fill pipe buffer completely.
        let origFlags = Darwin.fcntl(stderrFds[1], F_GETFL)
        _ = Darwin.fcntl(stderrFds[1], F_SETFL, origFlags | O_NONBLOCK)
        let filler = Data(repeating: 0x20, count: 4096)
        var filledBytes = 0
        while true {
            let n = filler.withUnsafeBytes { raw in Darwin.write(stderrFds[1], raw.baseAddress!, raw.count) }
            if n > 0 { filledBytes += n } else { break }
        }
        _ = Darwin.fcntl(stderrFds[1], F_SETFL, origFlags)
        XCTAssertGreaterThan(filledBytes, 0)

        var exitCode: Int32?
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { code in
            exitCode = code
        })
        exporter.progressStderrFDForTesting = stderrFds[1]
        exporter.terminalStderrFDForTesting = stderrFds[1]
        exporter.terminalStdoutFDForTesting = stdoutFds[1]
        exporter.terminalOutputGraceSecondsForTesting = 2.0

        // 1. Start a routine progress write while pipe is full -> remains blocked in-flight!
        exporter.writeProgressToStderrBestEffort("Loading renderer from: flux-renderer://bundle/index.html\n")
        Thread.sleep(forTimeInterval: 0.05)

        // 2. While progress write is still pending, record truncated TSV status!
        exporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvTruncated": true],
            evaluationError: nil,
            byteTruncated: true,
            languagePreference: "en"
        )

        // 3. Drain the pipe on a background reader BEFORE terminal output finishes!
        var capturedStderr = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(stderrFds[0], &buf, buf.count)
                if n > 0 {
                    capturedStderr.append(contentsOf: buf[0..<n])
                } else {
                    break
                }
            }
            readDone.signal()
        }

        exporter.finishSuccessForTesting(message: "✅ PDF exported to: \(outURL.path)\n")
        exporter.drainProgressOutputForTesting()
        Darwin.close(stderrFds[1])
        stderrFds[1] = -1
        XCTAssertEqual(readDone.wait(timeout: .now() + 3.0), .success)

        XCTAssertEqual(exitCode, 0)
        let stderrText = String(decoding: capturedStderr, as: UTF8.self)
        let expectedWarningLine = "Warning: TSV PDF export is a limited preview (row, cell, or 500 KB limit reached); some rows or cells were omitted."
        let stderrLines = stderrText.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        // B21-31: Require the COMPLETE English warning sentence conveying the truncation consequence
        // (prefix-only `Warning:` or an unrelated warning must NOT satisfy the assertion!).
        XCTAssertTrue(
            stderrLines.contains(expectedWarningLine),
            "Truncated TSV completeness warning must emit the complete English warning line via terminal output; got: \(stderrText.suffix(300))"
        )
        XCTAssertFalse(["Warning:"].contains(expectedWarningLine), "Sanity: prefix-only string is rejected")
        XCTAssertFalse(["Warning: unrelated notice"].contains(expectedWarningLine), "Sanity: unrelated warning is rejected")

        // B21-31: Run the complete-TSV control through the EXACT SAME real-pipe harness and verify
        // zero warning bytes are emitted on stderr!
        var completeStderrFds: [Int32] = [-1, -1]
        var completeStdoutFds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&completeStderrFds), 0)
        XCTAssertEqual(Darwin.pipe(&completeStdoutFds), 0)
        defer {
            if completeStderrFds[0] >= 0 { Darwin.close(completeStderrFds[0]) }
            if completeStderrFds[1] >= 0 { Darwin.close(completeStderrFds[1]) }
            if completeStdoutFds[0] >= 0 { Darwin.close(completeStdoutFds[0]) }
            if completeStdoutFds[1] >= 0 { Darwin.close(completeStdoutFds[1]) }
        }
        var completeExitCode: Int32?
        let completeExporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { code in
            completeExitCode = code
        })
        completeExporter.progressStderrFDForTesting = completeStderrFds[1]
        completeExporter.terminalStderrFDForTesting = completeStderrFds[1]
        completeExporter.terminalStdoutFDForTesting = completeStdoutFds[1]
        completeExporter.terminalOutputGraceSecondsForTesting = 2.0
        completeExporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvTruncated": false, "tsvRenderedRows": 2, "tsvTotalRows": 2],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        var completeCapturedStderr = Data()
        let completeReadDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(completeStderrFds[0], &buf, buf.count)
                if n > 0 {
                    completeCapturedStderr.append(contentsOf: buf[0..<n])
                } else {
                    break
                }
            }
            completeReadDone.signal()
        }
        completeExporter.finishSuccessForTesting(message: "✅ PDF exported to: \(outURL.path)\n")
        completeExporter.drainProgressOutputForTesting()
        Darwin.close(completeStderrFds[1])
        completeStderrFds[1] = -1
        XCTAssertEqual(completeReadDone.wait(timeout: .now() + 3.0), .success)
        XCTAssertEqual(completeExitCode, 0)
        let completeStderrText = String(decoding: completeCapturedStderr, as: UTF8.self)
        XCTAssertTrue(completeStderrText.isEmpty, "Complete TSV must emit ZERO stderr warning bytes via real pipe; got: \(completeStderrText)")
    }

    // MARK: - H20-13: Quick Look recovery rejects unreadable or changed transaction ID before reporting success

    func testH20_13_QuickLookRecoveryFailsWhenFinalTransactionIDReadFailsOrChanges() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-13", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func makeActiveLedger(at url: URL, txID: String) throws {
            let payload: [String: Any] = [
                "schemaVersion": 2,
                "transactionID": txID,
                "transactionState": "active",
                "editorsRestored": true,
                "hasPreDisplayOrder": false,
                "hasPreUserHasOrdered": false,
                "wroteDisplayOrder": false,
                "displayOrderIntent": false,
                "wroteUserHasOrdered": false,
                "userHasOrderedIntent": false,
                "wrotePluginElection": false,
                "priorPluginElection": "enabled",
                "pluginElectionRollbackState": "not-needed"
            ]
            try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]).write(to: url)
        }

        // Case 1: Transaction ID reread fails with I/O error -> recovery MUST return false and NOT claim retirement!
        let ledger1 = dir.appendingPathComponent("ledger-io-fail.json")
        try makeActiveLedger(at: ledger1, txID: "tx-orig-1")
        var removeCalled1 = false
        let ok1 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger1,
            removeLedgerProvider: { _ in removeCalled1 = true },
            transactionIDReaderForTesting: { _ in throw CocoaError(.fileReadNoPermission) }
        )
        XCTAssertFalse(ok1, "Unreadable transaction ID reread must fail reconciliation instead of returning true")
        XCTAssertFalse(removeCalled1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger1.path))

        // Case 2: Transaction ID changed to a replacement transaction -> recovery MUST return false AND leave replacement untouched!
        let ledger2 = dir.appendingPathComponent("ledger-replaced.json")
        try makeActiveLedger(at: ledger2, txID: "tx-orig-2")
        let beforeBytes = try Data(contentsOf: ledger2)
        var removeCalled2 = false
        let ok2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledger2,
            removeLedgerProvider: { _ in removeCalled2 = true },
            transactionIDReaderForTesting: { _ in "tx-newer-replacement" }
        )
        XCTAssertFalse(ok2, "Changed transaction ID must fail reconciliation")
        XCTAssertFalse(removeCalled2)
        XCTAssertEqual(try Data(contentsOf: ledger2), beforeBytes, "Replacement ledger must be left untouched")

        // Control: Matching readable transaction ID succeeds and retires cleanly!
        let ledger3 = dir.appendingPathComponent("ledger-ok.json")
        try makeActiveLedger(at: ledger3, txID: "tx-ok-3")
        let ok3 = QuickLookRegistration.reconcileInterruptedGUILedger(at: ledger3)
        XCTAssertTrue(ok3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger3.path))
    }

    // MARK: - H20-14: Pending Find requests that expire with terminal false attach scoped .search recovery incident

    func testH20_14_PendingFindTerminalFalseSurfacesScopedSearchRecoveryNotice() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h20-14.md")
        try "# Heading\n".write(to: docURL, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.currentFileURL = docURL

        // Case A: showSearch -> false, waitForSearchAvailable -> false (overlay stayed open 60s).
        let reqA = DocumentPositionStore.searchRequests.set(.search, for: docURL, canonicalPath: docURL.path)
        coord.attemptPendingSearch(
            in: webView,
            for: docURL,
            requestID: reqA,
            canonicalPath: docURL.path,
            evaluator: { _, cb in cb(false, nil) },
            waitEvaluator: { _, cb in cb(.success(false)) }
        )
        let noticesA = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .search }
        XCTAssertEqual(noticesA.count, 1, "Terminal false from waitForSearchAvailable must attach one .search recovery notice")
        XCTAssertNil(DocumentPositionStore.searchRequests.peek(for: docURL, canonicalPath: docURL.path, allowBlockingResolve: false))
        for n in noticesA { n.removeFromSuperview() }

        // Case B: showSearch -> false, waitForSearchAvailable -> true, retry showSearch -> false (overlay reopened).
        let reqB = DocumentPositionStore.searchRequests.set(.search, for: docURL, canonicalPath: docURL.path)
        var showCalls = 0
        coord.attemptPendingSearch(
            in: webView,
            for: docURL,
            requestID: reqB,
            canonicalPath: docURL.path,
            evaluator: { _, cb in
                showCalls += 1
                cb(false, nil)
            },
            waitEvaluator: { _, cb in cb(.success(true)) }
        )
        XCTAssertEqual(showCalls, 2)
        let noticesB = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .search }
        XCTAssertEqual(noticesB.count, 1, "Terminal false on single retry after wait must attach one .search recovery notice")
    }

    // MARK: - H20-15: Late canonical file-path lookup or render completion cannot undo user's manual window placement

    func testH20_15_LateCanonicalLookupAndRenderCompletionPreserveUserDraggedFrame() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-15", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let realFile = dir.appendingPathComponent("real.md")
        let linkFile = dir.appendingPathComponent("alias.md")
        try "# Doc\n".write(to: realFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: realFile)

        let store = DocumentWindowPlacementStore()
        let screens = [SearchWindowPlacement.Screen(id: 1, visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000))]
        let oldRequestedFrame = CGRect(x: 50, y: 50, width: 640, height: 480)
        let oldPlacement = SearchWindowPlacement(frame: oldRequestedFrame, displayID: 1)!
        _ = store.set(oldPlacement, for: realFile, canonicalPath: realFile.resolvingSymlinksInPath().path)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 700, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        openedWindows.append(window)
        WindowAccessor.delayedFrameSchedulerForTesting = { _, _ in }
        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = linkFile

        // Delay canonical symlink resolution across a manual user drag!
        let lookupEntered = expectation(description: "canonical lookup entered")
        let releaseLookup = DispatchSemaphore(value: 0)
        defer { releaseLookup.signal() }
        WindowAccessor.canonicalPathResolverForTesting = { url in
            lookupEntered.fulfill()
            _ = releaseLookup.wait(timeout: .now() + 5.0)
            return url.standardizedFileURL.resolvingSymlinksInPath().path
        }

        var lookupDone = false
        var lookupAppliedFrame: CGRect? = .zero
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(
            for: window,
            url: linkFile,
            coordinator: coord,
            store: store,
            screensProvider: { screens }
        ) { applied in
            lookupAppliedFrame = applied
            lookupDone = true
        }
        wait(for: [lookupEntered], timeout: 5.0)

        // User drags window manually to a brand-new frame while lookup is in flight!
        let userDraggedFrame = NSRect(x: 420, y: 260, width: 820, height: 610)
        window.setFrame(userDraggedFrame, display: false)
        WindowAccessor.recordUserPlacementInteraction(for: window, stores: [store])

        // Release delayed lookup -> MUST NOT overwrite userDraggedFrame!
        releaseLookup.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { lookupDone })
        XCTAssertNil(lookupAppliedFrame)
        XCTAssertEqual(window.frame, userDraggedFrame, "Delayed symlink lookup must preserve user's manually dragged frame")

        // Render-completion consumer (`applyPendingSearchPlacement`) must ALSO NOT apply the stale pre-drag placement!
        let renderApplied = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: linkFile,
            canonicalPath: realFile.resolvingSymlinksInPath().path,
            store: store,
            screensProvider: { screens }
        )
        XCTAssertNil(renderApplied)
        XCTAssertEqual(window.frame, userDraggedFrame)

        // A LATER brand-new placement request queued AFTER the drag MUST still work!
        let newerFrame = CGRect(x: 200, y: 180, width: 900, height: 650)
        _ = store.set(SearchWindowPlacement(frame: newerFrame, displayID: 1)!, for: realFile, canonicalPath: realFile.resolvingSymlinksInPath().path)
        let appliedNew = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: linkFile,
            canonicalPath: realFile.resolvingSymlinksInPath().path,
            store: store,
            screensProvider: { screens }
        )
        XCTAssertEqual(appliedNew, newerFrame)
    }

    // MARK: - H20-16: Attachment failure retry dispatcher enforces attachmentRootUnavailable

    @MainActor
    func testH20_16_AttachmentFailureDispatcherEnforcesRootUnavailableAndOnlyRescans() throws {
        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: "# Sample\n", sample: nil, originalURL: nil, provenance: "test", displayName: "s.md")
        let zipURL = try draft.prepareDocumentAttachment()
        let job = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: draft.attachmentZipSHA256)

        var scanCalls = 0
        var failScan = false
        let ctrl = makeFollowUpController(fileName: "h20-16.json", attachmentScanProvider: {
            scanCalls += 1
            if failScan {
                return FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: [], rootError: CocoaError(.fileReadNoPermission))
            }
            return FeedbackAttachmentMetadataScanResult(jobs: [job], unreadableIncidentIDs: [], corruptIncidentIDs: [], rootError: nil)
        })

        // Initial healthy scan loads the row.
        let scan1 = expectation(description: "initial scan")
        ctrl.reloadAttachmentJobs { scan1.fulfill() }
        wait(for: [scan1], timeout: 5.0)
        XCTAssertEqual(ctrl.attachmentJobs.count, 1)

        // Now fail root scan -> sets attachmentRootUnavailable = true while keeping cached row!
        failScan = true
        let scan2 = expectation(description: "failed scan")
        ctrl.reloadAttachmentJobs { scan2.fulfill() }
        wait(for: [scan2], timeout: 5.0)
        XCTAssertTrue(ctrl.attachmentRootUnavailable)

        // Attempting banner retry delete, direct delete, or review while root unavailable MUST ONLY rescan (never revoke/open)!
        let scansBefore = scanCalls
        let deleteFailure = FollowUpFailure(
            key: .attachmentDelete(incident.id, job.key),
            incident: incident,
            messageKey: "Could not delete attachment. Keep this window and retry.",
            recoveryTitle: "Delete",
            primaryAction: .retryDeleteAttachment
        )
        var reviewOpened = false
        ctrl.showReviewedDraftHandler = { _ in reviewOpened = true }
        ctrl.performAttachmentDeleteFailureAction(deleteFailure, job: job)
        ctrl.deleteAttachmentJob(job)
        var reviewOutcome: AttachmentReviewOutcome?
        ctrl.reviewAttachmentJobWithOutcome(job) { reviewOutcome = $0 }

        XCTAssertTrue(waitUntil(timeout: 5.0) { scanCalls > scansBefore && reviewOutcome == .readFailed })
        XCTAssertFalse(reviewOpened, "Review must not open while attachment root is unavailable")
        XCTAssertNotNil(try? FeedbackAttachmentJob.loadMetadataIfPresent(incident.id),
                        "Local attachment job must NOT be revoked while attachment root is unavailable")
    }

    // MARK: - H20-17: Fallback paste recovery message matches rendered picker & restore button titles in all 6 locales

    func testH20_17_FallbackPasteRecoveryNamesExactPickerAndRestoreTitlesInAllSixLocales() throws {
        let priorDoc = isolation.rootDirectory.appendingPathComponent("prior-h20-17.md")
        try "# Prior Document\n".write(to: priorDoc, atomically: true, encoding: .utf8)
        let missing = isolation.rootDirectory.appendingPathComponent("missing-h20-17.md")
        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let win = FeedbackMaterialWindow(IncidentDraft(incident))
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        win.setEditorTextForTesting("# Existing Fragment\n")
        win.applyChosenDocument(priorDoc)
        win.applyChosenDocument(missing)
        win.setEditorTextForTesting("# Pasted Fallback\n")

        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            win.applyLocalization()
            let renderedPickerTitle = ErrorFeedback.text("Failed fragment")
            let renderedRestoreTitle = ErrorFeedback.text("Restore Previous Document")
            let status = win.statusTextForTesting

            XCTAssertTrue(status.contains(renderedPickerTitle),
                          "Locale \(lang) fallback status '\(status)' must contain exact picker title '\(renderedPickerTitle)'")
            XCTAssertTrue(status.contains(renderedRestoreTitle),
                          "Locale \(lang) fallback status '\(status)' must contain exact restore title '\(renderedRestoreTitle)'")

            // Verify picker title appears before restore title in logical reading order (including Arabic RTL!).
            let pickerRange = try XCTUnwrap(status.range(of: renderedPickerTitle))
            let restoreRange = try XCTUnwrap(status.range(of: renderedRestoreTitle))
            XCTAssertLessThan(pickerRange.lowerBound, restoreRange.lowerBound,
                              "Locale \(lang) must preserve logical reading order (picker before restore)")
        }
    }

    // MARK: - H20-18: Conflict banner accurately states disk count and unsaved local edits across all 6 locales

    func testH20_18_SpillConflictBannerAccuratelyReportsDiskCountAndUnsavedLocalEditsAcrossAllLocales() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h20-18", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 32768
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 65536

        // Case 1: 1 disk file + unsaved local edit during load -> MUST NOT claim "Two saved draft versions exist on disk"!
        let incident1 = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let winSeed = FeedbackMaterialWindow(IncidentDraft(incident1))
        openedWindows.append(winSeed.window!)
        XCTAssertTrue(waitUntil { winSeed.hasCompletedInitialSpillProbeForTesting })
        winSeed.setSourceTextForTesting("DISK-1-" + String(repeating: "a", count: 800))
        XCTAssertFalse(winSeed.windowShouldClose(winSeed.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !winSeed.isSpillSaveInFlightForTesting && winSeed.isClosedForTesting })

        let gate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "probe entered")
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            entered.fulfill()
            _ = gate.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        let win1FilePlusEdit = FeedbackMaterialWindow(IncidentDraft(incident1))
        openedWindows.append(win1FilePlusEdit.window!)
        wait(for: [entered], timeout: 5.0)
        win1FilePlusEdit.setSourceTextForTesting("LOCAL-UNSAVED-EDIT")
        gate.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { win1FilePlusEdit.hasCompletedInitialSpillProbeForTesting && win1FilePlusEdit.hasSpillConflictForTesting })
        FeedbackMaterialWindow.spillFileReaderForTesting = nil

        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            win1FilePlusEdit.applyLocalization()
            let text = win1FilePlusEdit.spillRecoveryLabelTextForTesting
            XCTAssertEqual(
                text,
                ErrorFeedback.text("A saved draft on disk differs from your unsaved edits in this window. Choose Resolve Drafts… to keep both or select a version."),
                "Locale \(lang) must accurately distinguish 1 disk file + unsaved edit"
            )
            XCTAssertFalse(text.contains("2 "), "1 disk file + local edit must not claim 2 files on disk in \(lang)")
        }

        // Case 2: 3 distinct disk spill files -> MUST accurately report 3 saved draft versions in all 6 locales!
        let spillDir3 = dir.appendingPathComponent("spills-3", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir3, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir3
        let incident3 = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let seedURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(incident1.id.uuidString) && $0.pathExtension == "json" })
        )
        let templateBytes = try Data(contentsOf: seedURL)
        for suffix in ["", ".new-draft", ".draft-2"] {
            let target = spillDir3.appendingPathComponent("\(incident3.id.uuidString)\(suffix).json")
            try templateBytes.write(to: target)
        }
        let win3Files = FeedbackMaterialWindow(IncidentDraft(incident3))
        openedWindows.append(win3Files.window!)
        XCTAssertTrue(waitUntil(timeout: 5.0) { win3Files.hasCompletedInitialSpillProbeForTesting && win3Files.hasSpillConflictForTesting })

        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            win3Files.applyLocalization()
            let text = win3Files.spillRecoveryLabelTextForTesting
            XCTAssertTrue(text.contains("3"), "3 disk spill files must report count 3 in \(lang), got: \(text)")
            XCTAssertEqual(
                text,
                String(format: ErrorFeedback.text("%d saved draft versions exist on disk. Choose Resolve Drafts… to keep both or select a version."), 3)
            )
        }
    }
}
