import AppKit
import Darwin
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

private final class R22MockURLProtocol: URLProtocol {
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

/// Regression tests for ALL 63 Round 22 Host App & CLI findings (`H22-01..H22-63`)
/// plus the unscored truncated-TSV serialization guard.
final class Round22HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round22-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R22MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R22MockURLProtocol.handler = nil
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
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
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
        QuickLookRegistration.defaultLedgerURLForTesting = nil
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        DocumentPositionStore.shared.resetHighWaterForTesting()
        DocumentPositionStore.searchRequests.resetHighWaterForTesting()
        DocumentWindowPlacementStore.shared.resetHighWaterForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.preferenceProvider = { AppearancePreference.shared }
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
        }
    }

    private func makeTestWindow(rect: NSRect = NSRect(x: 0, y: 0, width: 500, height: 400)) -> NSWindow {
        let win = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        openedWindows.append(win)
        return win
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R22MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func makeFakeApp(in dir: URL, name: String = "FluxMarkdown.app") throws -> (app: URL, ext: URL) {
        let app = dir.appendingPathComponent(name, isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return (app, ext)
    }

    private func waitUntil(timeout: TimeInterval = 4.0, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        return condition()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 4.0, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: - Unscored TSV dependency: Truncated preview must refuse serialization even with partial rawData

    func testUnscoredTSVTruncatedPreviewRefusesSerializationWithPartialOriginalData() throws {
        let doc = MarkdownDocument(
            text: "a\tb\n1\t2\n",
            isTruncated: true,
            originalData: Data("a\tb\n1\t2\n".utf8)
        )
        XCTAssertThrowsError(try doc.serializedData()) { err in
            let ns = err as NSError
            XCTAssertEqual(ns.domain, NSCocoaErrorDomain)
            XCTAssertEqual(ns.code, CocoaError.fileWriteNoPermission.rawValue)
        }
    }

    // MARK: - H22-01 (P1): Saving two slots to the same path or deleting a rescued file must NOT bypass quit protection

    func testH22_01_OverwritingSameRescueDestinationOrDeletingRescuedFileRequiresSpillOrQuitWarning() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h22-01", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 400
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 800
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 1600

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(inc)
        draft.includeDiagnostics = false
        draft.notes = ""
        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setIncludeDiagnosticsForTesting(false)

        let sampleA = "SAMPLE_A_" + String(repeating: "a", count: 900)
        let docB = "DOC_B_" + String(repeating: "b", count: 900)
        win.setEditorTextForTesting(sampleA)
        let docFile = dir.appendingPathComponent("docB.md")
        try docB.write(to: docFile, atomically: true, encoding: .utf8)
        win.applyChosenDocument(docFile)

        // Force spill failure on close and keep window open.
        var alerted = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in alerted = true; return .keepOpen }
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil { alerted && !win.isSpillSaveInFlightForTesting })
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures)

        // Save active document slot (docB) and sample slot (sampleA) to the SAME file path -> docB overwritten!
        let sharedPath = dir.appendingPathComponent("shared-rescue.md")
        win.savePlainTextDestinationProviderForTesting = { sharedPath }
        win.selectModeForTesting(0)
        let exp1 = expectation(description: "save doc slot")
        win.savePlainTextDraftForTesting { ok in XCTAssertTrue(ok); exp1.fulfill() }
        wait(for: [exp1], timeout: 4.0)

        win.selectModeForTesting(1)
        let exp2 = expectation(description: "save sample slot to SAME path")
        win.savePlainTextDraftForTesting { ok in XCTAssertTrue(ok); exp2.fulfill() }
        wait(for: [exp2], timeout: 4.0)

        // Overwriting the same destination MUST NOT satisfy quit protection!
        let batchSamePath = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchSamePath)
        var samePathQuitOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchSamePath, timeout: 4.0) { samePathQuitOK = $0 }
        XCTAssertTrue(waitUntil { samePathQuitOK != nil })
        XCTAssertEqual(samePathQuitOK, false, "H22-01: Two slots written to one path must still warn on quit")

        // Now save to TWO DISTINCT paths -> surviving files satisfy quit protection!
        let pathA = dir.appendingPathComponent("rescue-A.md")
        let pathB = dir.appendingPathComponent("rescue-B.md")
        win.savePlainTextDestinationProviderForTesting = { pathA }
        win.selectModeForTesting(0)
        let expA = expectation(description: "save distinct A")
        win.savePlainTextDraftForTesting { ok in XCTAssertTrue(ok); expA.fulfill() }
        wait(for: [expA], timeout: 4.0)

        win.savePlainTextDestinationProviderForTesting = { pathB }
        win.selectModeForTesting(1)
        let expB = expectation(description: "save distinct B")
        win.savePlainTextDraftForTesting { ok in XCTAssertTrue(ok); expB.fulfill() }
        wait(for: [expB], timeout: 4.0)

        let batchDistinct = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        var distinctQuitOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchDistinct, timeout: 4.0) { distinctQuitOK = $0 }
        XCTAssertTrue(waitUntil { distinctQuitOK != nil })
        XCTAssertEqual(distinctQuitOK, true, "Two distinct surviving rescued files should allow clean quit")

        // Delete one rescued file before quitting -> off-main survival check detects deletion and warns!
        try FileManager.default.removeItem(at: pathA)
        let batchDeleted = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchDeleted)
        var deletedQuitOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchDeleted, timeout: 4.0) { deletedQuitOK = $0 }
        XCTAssertTrue(waitUntil { deletedQuitOK != nil })
        XCTAssertEqual(deletedQuitOK, false, "H22-01: Deleting a rescued file before quit must trigger spill/quit warning")
    }

    // MARK: - H22-02 (P1): Oversized Keep Both adopts merged file so Discard Edits only drops unsaved edits

    func testH22_02_OversizedKeepBothAdoptsMergedBackingSoDiscardEditsPreservesBothSavedVersions() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h22-02", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 500
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 20_000
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 60_000

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(inc)
        draft.includeDiagnostics = false
        draft.notes = ""

        // Seed two distinct readable spill files on disk (v1 primary, v2 secondary).
        let textV1 = "MERGED_V1_" + String(repeating: "1", count: 700)
        let textV2 = "MERGED_V2_" + String(repeating: "2", count: 700)
        let winSeed1 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil { winSeed1.hasCompletedInitialSpillProbeForTesting })
        winSeed1.setEditorTextForTesting(textV1)
        XCTAssertFalse(winSeed1.windowShouldClose(winSeed1.window!))
        XCTAssertTrue(waitUntil { winSeed1.isClosedForTesting })

        // Stash v1 outside spillDir, spill v2 cleanly, then move v1 back as secondary to seed a 2-file conflict!
        let seededV1URL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(inc.id.uuidString) && $0.pathExtension == "json" })
        )
        let secondaryURL = spillDir.appendingPathComponent("\(inc.id.uuidString).new-draft.json")
        let stashURL = dir.appendingPathComponent("v1-stash.json")
        try FileManager.default.moveItem(at: seededV1URL, to: stashURL)
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

        let winSeed2 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil { winSeed2.hasCompletedInitialSpillProbeForTesting })
        winSeed2.setEditorTextForTesting(textV2)
        XCTAssertFalse(winSeed2.windowShouldClose(winSeed2.window!))
        XCTAssertTrue(waitUntil { winSeed2.isClosedForTesting })
        let primaryURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(inc.id.uuidString) && $0.pathExtension == "json" })
        )
        try FileManager.default.moveItem(at: stashURL, to: secondaryURL)
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        XCTAssertTrue(FileManager.default.fileExists(atPath: primaryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondaryURL.path))

        // Open conflict with 2 files -> Choose Keep Both (produces oversized merged spill).
        let winMerge = FeedbackMaterialWindow(draft)
        openedWindows.append(winMerge.window!)
        XCTAssertTrue(waitUntil { winMerge.hasCompletedInitialSpillProbeForTesting && winMerge.hasSpillConflictForTesting })
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        winMerge.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !winMerge.isSpillRestoreInFlightForTesting && !winMerge.isSpillSaveInFlightForTesting && winMerge.hasAlternateSnapshotForTesting })

        // Edit again with unsaved changes, force next close spill to fail, choose Discard Edits!
        winMerge.setEditorTextForTesting("UNSAVED_NEW_EDIT_" + String(repeating: "u", count: 800))
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .discardAndClose }
        XCTAssertFalse(winMerge.windowShouldClose(winMerge.window!))
        XCTAssertTrue(waitUntil { winMerge.isClosedForTesting })
        FeedbackMaterialWindow.spillFileWriterForTesting = nil

        // Reopen -> BOTH saved versions (textV1 and textV2) must remain byte-for-byte, with UNSAVED_NEW_EDIT gone!
        let winVerify = FeedbackMaterialWindow(draft)
        openedWindows.append(winVerify.window!)
        XCTAssertTrue(waitUntil { winVerify.hasCompletedInitialSpillProbeForTesting })
        let activeText = winVerify.sampleTextForTesting
        XCTAssertFalse(activeText.contains("UNSAVED_NEW_EDIT"))
        XCTAssertTrue(winVerify.hasAlternateSnapshotForTesting)
        winVerify.switchToAlternateSnapshotForTesting()
        let altText = winVerify.sampleTextForTesting
        let recovered = Set([activeText, altText])
        XCTAssertEqual(recovered, Set([textV1, textV2]), "H22-02: Both Keep Both merged versions must survive Discard Edits")
    }

    // MARK: - H22-03 (P1): Failed directory scan protects unseen secondary draft via exclusive fresh versioned write

    func testH22_03_FailedDirectoryScanPreservesUnseenSecondaryDraftOnNextWrite() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h22-03", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 400
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 20_000
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 60_000

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(inc)
        draft.includeDiagnostics = false
        draft.notes = ""

        // Seed a unique `.new-draft.json` file on disk.
        let winSeed = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil { winSeed.hasCompletedInitialSpillProbeForTesting })
        let originalSecondaryText = "ORIGINAL_SECONDARY_UNIQUE_" + String(repeating: "s", count: 700)
        winSeed.setEditorTextForTesting(originalSecondaryText)
        XCTAssertFalse(winSeed.windowShouldClose(winSeed.window!))
        XCTAssertTrue(waitUntil { winSeed.isClosedForTesting })
        let seededPrimaryURL = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(inc.id.uuidString) && $0.pathExtension == "json" })
        )
        let secondaryURL = spillDir.appendingPathComponent("\(inc.id.uuidString).new-draft.json")
        try FileManager.default.moveItem(at: seededPrimaryURL, to: secondaryURL)
        let originalSecondaryBytes = try Data(contentsOf: secondaryURL)

        // Fail ONLY the first directory enumeration transiently, then let subsequent listings succeed!
        var enumCalls = 0
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { d in
            enumCalls += 1
            if enumCalls == 1 {
                throw CocoaError(.fileReadNoPermission)
            }
            let files = try FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
            return try files.map { u in
                let vals = try u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                return (u, vals.contentModificationDate ?? Date(), vals.fileSize ?? 0)
            }
        }

        let win2 = FeedbackMaterialWindow(draft)
        openedWindows.append(win2.window!)
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting && win2.hasProtectedUnreadableSpillForTesting })
        let newEditText = "NEW_OVERSIZED_FALLBACK_" + String(repeating: "n", count: 700)
        win2.setEditorTextForTesting(newEditText)
        XCTAssertFalse(win2.windowShouldClose(win2.window!))
        XCTAssertTrue(waitUntil { win2.isClosedForTesting })

        // Verify original `.new-draft.json` bytes are UNTOUCHED AND new edits exist in a separate versioned file!
        XCTAssertEqual(try Data(contentsOf: secondaryURL), originalSecondaryBytes,
                       "H22-03: Unseen secondary draft must NEVER be overwritten after failed directory scan")
        let allFiles = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(allFiles.count, 2, "Original secondary + exclusive fresh versioned draft must both survive")
        let newFile = try XCTUnwrap(allFiles.first { $0.lastPathComponent != secondaryURL.lastPathComponent })
        XCTAssertTrue(String(decoding: try Data(contentsOf: newFile), as: UTF8.self).contains("NEW_OVERSIZED_FALLBACK_"))
    }

    // MARK: - H22-04 (P1): Closing restored draft adopts new filename & summary so parent sees newly added alternatives

    func testH22_04_ClosingRestoredDraftPreservesNewlySavedAlternatesAndResourcesSummary() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h22-04", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 500
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 20_000
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 60_000

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(inc)
        draft.includeDiagnostics = false
        draft.notes = ""

        // Step 1: Create single unprotected spill WITHOUT alternates or resources.
        let win1 = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting })
        win1.setEditorTextForTesting("BASE_SPILL_" + String(repeating: "x", count: 700))
        XCTAssertFalse(win1.windowShouldClose(win1.window!))
        XCTAssertTrue(waitUntil { win1.isClosedForTesting })
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedAlternateOrProtectedMaterials(for: inc.id))

        // Step 2: Reopen adopted spill, choose 3 distinct documents (creating an alternate!), attach a resource, and close!
        let doc1 = dir.appendingPathComponent("d1.md")
        let doc2 = dir.appendingPathComponent("d2.md")
        let doc3 = dir.appendingPathComponent("d3.md")
        let img = dir.appendingPathComponent("pic.png")
        try "![p](pic.png)\nDOC1".write(to: doc1, atomically: true, encoding: .utf8)
        try "![p](pic.png)\nDOC2".write(to: doc2, atomically: true, encoding: .utf8)
        try "![p](pic.png)\nDOC3".write(to: doc3, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)

        let win2 = FeedbackMaterialWindow(draft)
        openedWindows.append(win2.window!)
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting })
        win2.applyChosenDocument(doc1)
        win2.applyChosenDocument(doc2)
        win2.applyChosenDocument(doc3)
        XCTAssertTrue(win2.hasAlternateSnapshotForTesting)
        let resExp = expectation(description: "resource attached")
        win2.applyResourceSelectionAsync([img], validator: { _, _, _, _ in true }) { ok in
            XCTAssertTrue(ok)
            resExp.fulfill()
        }
        wait(for: [resExp], timeout: 3.0)

        XCTAssertFalse(win2.windowShouldClose(win2.window!))
        XCTAssertTrue(waitUntil { win2.isClosedForTesting })

        // Query parent WITHOUT reopening -> BOTH alternates & resources flags MUST be true!
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedAlternateOrProtectedMaterials(for: inc.id),
                      "H22-04: Parent must see newly saved alternates after closing a restored draft")
        XCTAssertTrue(FeedbackMaterialWindow.hasSelectedResources(for: inc.id),
                      "H22-04: Parent must see newly attached resources after closing a restored draft")
    }

    // MARK: - H22-05 (P1): Delayed editor self-takeover restores A/B or retains active ledger and preserves third-party C

    func testH22_05_DelayedEditorTakeoverRestoresOrRetainsActiveLedgerWithoutOverwritingThirdPartyC() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledger1 = isolation.rootDirectory.appendingPathComponent("h22-05-restore.json")
        let enabledPK = RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
        let ok = RegistrationCommandResult(status: 0, output: "")

        // Case 1: Delayed self-takeover AFTER pluginkit (roles return A/B on first post-lsregister pass,
        // then FluxMarkdown on final pass!) while viewer was concurrently changed to C -> restores editor B, preserves C!
        var liveRoles = QuickLookRegistration.EditorRoleHandlers(all: "com.example.EditorA", viewer: "com.example.ViewerB", editor: "com.example.EditorA")
        var orderSnap = QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent)
        var setCalls: [(LSRolesMask, String)] = []
        let res1 = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { ["public.markdown": "com.example.EditorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? liveRoles.all : nil },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec == "/usr/bin/pluginkit" && args.first == "-e" {
                    // Delayed self-takeover of `.editor`, while user switched `.viewer` to third-party C!
                    liveRoles = .init(all: "com.example.EditorA", viewer: "com.example.ThirdPartyC", editor: "com.xykong.Markdown")
                }
                if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderSnap.displayOrder = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { orderSnap.userHasOrdered = .valid(args[4] == "true") }
                }
                return ok
            },
            roleHandlersProvider: { type in
                type == "public.markdown" ? liveRoles : .init(all: nil, viewer: nil, editor: nil)
            },
            setRoleHandlerProvider: { _, role, target in
                setCalls.append((role, target))
                if role == .editor { liveRoles.editor = target }
                if role == .viewer { liveRoles.viewer = target }
                if role == .all { liveRoles.all = target }
                return noErr
            },
            ledgerURL: ledger1
        )
        XCTAssertTrue(res1.succeeded)
        XCTAssertEqual(liveRoles.editor, "com.example.EditorA", "H22-05: Delayed self-takeover of editor must be restored")
        XCTAssertEqual(liveRoles.viewer, "com.example.ThirdPartyC", "H22-05: Newly chosen third-party viewer C must NEVER be overwritten")
        XCTAssertFalse(setCalls.contains { $0.0 == .viewer }, "Must not overwrite third-party C")

        // Case 2: Downstream failure (pluginkit fails) AND delayed self-takeover cannot be restored -> retains active ledger with editorsRestored=false!
        let ledger2 = isolation.rootDirectory.appendingPathComponent("h22-05-fail.json")
        var liveRoles2 = QuickLookRegistration.EditorRoleHandlers(all: "com.example.EditorA", viewer: "com.example.ViewerB", editor: "com.example.EditorA")
        let res2 = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { ["public.markdown": "com.example.EditorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? liveRoles2.all : nil },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-a" {
                    liveRoles2.editor = "com.xykong.Markdown"
                    return RegistrationCommandResult(status: 1, output: "add failed")
                }
                return ok
            },
            roleHandlersProvider: { type in
                type == "public.markdown" ? liveRoles2 : .init(all: nil, viewer: nil, editor: nil)
            },
            setRoleHandlerProvider: { _, _, _ in -50 },
            ledgerURL: ledger2
        )
        XCTAssertFalse(res2.succeeded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger2.path), "H22-05: Active ledger must be retained when delayed takeover cannot be restored")
        let savedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: ledger2)) as? [String: Any])
        XCTAssertEqual(QuickLookRegistration.strictBool(savedJSON["editorsRestored"]), false)
    }

    // MARK: - H22-06..H22-18: Document windows, renderer, exports & handoffs

    func testH22_06_ArrivalSequencePreventsLateAliasResolutionOvertakingNewerHandoff() throws {
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placeStore = DocumentWindowPlacementStore()
        let docA = isolation.rootDirectory.appendingPathComponent("a.md")
        let docAAlias = isolation.rootDirectory.appendingPathComponent("a-link.md")
        let docB = isolation.rootDirectory.appendingPathComponent("b.md")
        try "# A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: docB, atomically: true, encoding: .utf8)
        let canonA = docA.resolvingSymlinksInPath().path
        let canonB = docB.resolvingSymlinksInPath().path

        let delegate = AppDelegate()
        var pendingAliasCompletion: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var openedURLs: [URL] = []
        var supersededCount = 0

        let reqSlow = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docAAlias.path)&line=10&find=1&frame=10,10,500,400&screen=1")!))
        let reqFast = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docA.path)&line=80&find=1&frame=80,80,600,500&screen=1")!))
        let reqOther = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docB.path)&line=5")!))

        // Dispatch slow alias first (arrivalSeq 1), then fast canonical path (arrivalSeq 2), then unrelated B (arrivalSeq 3).
        delegate.handleDocumentOpenRequest(
            reqSlow,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { _, cb in pendingAliasCompletion = cb },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        delegate.handleDocumentOpenRequest(
            reqFast,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { url, cb in cb(.success((url, canonA))) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        delegate.handleDocumentOpenRequest(
            reqOther,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { url, cb in cb(.success((url, canonB))) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )

        // Consume newer request (line 80 + placement 80,80) BEFORE slow alias resolves!
        XCTAssertEqual(posStore.consume(for: docA, canonicalPath: canonA), .line(80))
        let fastPlace = placeStore.consume(for: docA, canonicalPath: canonA)
        XCTAssertEqual(fastPlace?.frame.origin.x, 80)

        // Now complete the slow alias (line 10): MUST be rejected as superseded even after consumption!
        pendingAliasCompletion?(.success((docA, canonA)))
        XCTAssertEqual(supersededCount, 1, "H22-06: Late-resolving older alias must be superseded")
        XCTAssertNil(posStore.peek(for: docA, canonicalPath: canonA), "Late alias must not re-queue line 10")
        XCTAssertNil(placeStore.consume(for: docA, canonicalPath: canonA), "Late alias must not overwrite placement")
        XCTAssertEqual(posStore.consume(for: docB, canonicalPath: canonB), .line(5), "Independent document B stays unaffected")
    }

    func testH22_07_H22_08_H22_14_StrictRendererStatusDOMLossInvalidationAndSupersededRecovery() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("render.md")
        try "# Hello\n".write(to: docURL, atomically: true, encoding: .utf8)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.isWebViewLoaded = true

        // H22-07: Empty/missing/pending/unknown render status must NOT advance committed state!
        for badResult in [[:] as [String: Any], ["status": "pending"], ["status": "unknown"], ["status": ""]] {
            coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(badResult)) }
            coord.render(webView: webView, content: "# Test \(UUID().uuidString)", fileURL: docURL, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296)
            XCTAssertTrue(waitUntil { !coord.isRenderingPositionContentForTesting })
            XCTAssertFalse(coord.canExportCommittedRenderForTesting, "H22-07: Invalid reply \(badResult) must not commit render")
        }

        // Valid `completed` advances committed state cleanly!
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.render(webView: webView, content: "# Valid", fileURL: docURL, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296)
        XCTAssertTrue(waitUntil { coord.canExportCommittedRenderForTesting })

        // H22-08: WebContent termination invalidates mounted DOM identity and diagram/reading currentness!
        XCTAssertTrue(coord.isDOMMountedForCurrentURLForTesting)
        coord.webViewWebContentProcessDidTerminate(webView)
        XCTAssertFalse(coord.isDOMMountedForCurrentURLForTesting, "H22-08: Process termination must invalidate mounted DOM")
        XCTAssertNil(coord.committedDOMGenerationForTesting)

        // H22-14: Current-generation `superseded` invalidates cache and runs ONE bounded retry (or shows reload failure on repeat).
        coord.isWebViewLoaded = true
        var callCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            callCount += 1
            if callCount == 1 {
                cb(.success(["status": "superseded"]))
            } else {
                cb(.success(["status": "completed"]))
            }
        }
        coord.render(webView: webView, content: "# Superseded Recovery", fileURL: docURL, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296)
        XCTAssertTrue(waitUntil { callCount == 2 && coord.canExportCommittedRenderForTesting },
                      "H22-14: Current-generation superseded must run bounded retry and commit cleanly")
        coord.teardown(webView: webView)
    }

    func testH22_09_H22_10_WindowAccessorDetachmentEpochAndReattachment() throws {
        let doc1 = isolation.rootDirectory.appendingPathComponent("win1.md")
        let doc2 = isolation.rootDirectory.appendingPathComponent("win2.md")
        try "# 1\n".write(to: doc1, atomically: true, encoding: .utf8)
        try "# 2\n".write(to: doc2, atomically: true, encoding: .utf8)
        let canon1 = doc1.resolvingSymlinksInPath().path
        let store = DocumentWindowPlacementStore()
        let placement = try XCTUnwrap(SearchWindowPlacement(frame: NSRect(x: 100, y: 100, width: 640, height: 480), displayID: 1))
        store.set(placement, for: doc1, canonicalPath: canon1)

        // H22-09: Hold async canonical lookup, stopMonitoring(), release -> MUST NOT consume placement!
        let winA = makeTestWindow(rect: NSRect(x: 0, y: 0, width: 500, height: 400))
        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = doc1
        let resolveEntered = DispatchSemaphore(value: 0)
        let resolveRelease = DispatchSemaphore(value: 0)
        defer { resolveRelease.signal() }
        WindowAccessor.canonicalPathResolverForTesting = { _ in
            resolveEntered.signal()
            _ = resolveRelease.wait(timeout: .now() + 5.0)
            return canon1
        }
        coord.monitor(window: winA, startupPhase: .settled)
        var lookupFinished = false
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: winA, url: doc1, coordinator: coord, store: store, completion: { _ in
            lookupFinished = true
        })
        XCTAssertEqual(resolveEntered.wait(timeout: .now() + 2.0), .success)
        coord.stopMonitoring()
        resolveRelease.signal()
        XCTAssertTrue(waitUntil { lookupFinished })
        XCTAssertNotNil(store.consume(for: doc1, canonicalPath: canon1), "H22-09: Detached lookup must NOT consume placement")
        WindowAccessor.canonicalPathResolverForTesting = nil

        // H22-10: Reattaching observing view from winA -> nil -> winB rebinds to winB with latest URL!
        let winB = makeTestWindow(rect: NSRect(x: 0, y: 0, width: 520, height: 420))
        var attachedEvents: [(NSWindow, URL?)] = []
        let observing = WindowAccessor.WindowObservingView()
        observing.onWindowAttach = { w in attachedEvents.append((w, coord.currentFileURL)) }
        observing.onWindowDetach = { coord.stopMonitoring() }
        winA.contentView?.addSubview(observing)
        XCTAssertEqual(attachedEvents.count, 1)
        XCTAssertTrue(attachedEvents[0].0 === winA)
        observing.removeFromSuperview()
        coord.currentFileURL = doc2
        winB.contentView?.addSubview(observing)
        XCTAssertEqual(attachedEvents.count, 2, "H22-10: Reattaching to window B must rebind")
        XCTAssertTrue(attachedEvents[1].0 === winB)
        XCTAssertEqual(attachedEvents[1].1, doc2)
    }

    func testH22_11_H22_12_H22_13_H22_15_H22_16_H22_17_H22_18_CommandsTimeoutPDFAndExternalEditor() throws {
        // H22-11: DocumentPathSelection selects at most ONE concrete window and never matches nil == nil.
        let sel = DocumentPathSelection()
        XCTAssertFalse(sel.hasActiveDocumentWindow)
        XCTAssertNil(sel.resolveUniqueCommandTargetWindow(keyWindow: nil, mainWindow: nil, currentDocument: nil))
        let w1 = makeTestWindow(rect: .zero)
        let w2 = makeTestWindow(rect: .zero)
        let u1 = isolation.rootDirectory.appendingPathComponent("t1.md")
        try "# Pending".write(to: u1, atomically: true, encoding: .utf8)
        sel.register(u1, for: w1)
        sel.register(u1, for: w2)
        sel.select(w2)
        XCTAssertTrue(sel.hasActiveDocumentWindow)
        XCTAssertTrue(sel.resolveUniqueCommandTargetWindow(keyWindow: w2, mainWindow: w1, currentDocument: nil) === w2)
        w1.close()
        w2.close()
        XCTAssertTrue(waitUntil { !sel.hasActiveDocumentWindow })

        // H22-12: WelcomeView drop timeout settles BEFORE blocking Progress.cancel() returns!
        let cancelLatch = DispatchSemaphore(value: 0)
        defer { cancelLatch.signal() }
        let slowProgress = Progress(totalUnitCount: 1)
        slowProgress.cancellationHandler = {
            _ = cancelLatch.wait(timeout: .now() + 5.0)
        }
        let slowProv = NSItemProvider()
        let fastProv = NSItemProvider()
        let fastDone = expectation(description: "drop settles while cancel latch closed")
        var observedFailuresCount = 0
        WelcomeView.resolveDroppedProviders(
            [slowProv, fastProv],
            timeout: 0.08,
            loader: { provider, cb in
                if provider === slowProv { return slowProgress }
                cb(u1 as NSURL, nil)
                return nil
            }
        ) { urls, failures in
            XCTAssertEqual(urls, [u1])
            observedFailuresCount = failures.count
            fastDone.fulfill()
        }
        wait(for: [fastDone], timeout: 1.5)
        XCTAssertEqual(observedFailuresCount, 1, "H22-12: Batch must settle promptly without waiting on slow Progress.cancel()")

        // H22-15 & H22-16 & H22-17 & H22-18 on Coordinator:
        let w3 = makeTestWindow(rect: NSRect(x: 0, y: 0, width: 600, height: 400))
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        w3.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.isWebViewLoaded = true

        // H22-16: Export as PDF while render is in flight MUST NOT present save panel until render commits!
        var renderCB: ((Result<Any, Error>) -> Void)?
        var panelOpens = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in renderCB = cb }
        coord.pdfSavePanelProviderForTesting = { _, _, cb in panelOpens += 1; cb(nil, 14) }
        coord.render(webView: webView, content: "# Pending", fileURL: u1, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296)
        XCTAssertTrue(waitUntil { renderCB != nil }, "H22-16: Render JS call should start")
        coord.triggerExportPDFForTesting()
        XCTAssertEqual(panelOpens, 0, "H22-16: Save panel must not open while render is uncommitted")
        renderCB?(.success(["status": "completed"]))
        XCTAssertTrue(waitUntil { panelOpens == 1 }, "H22-16: Deferred PDF save panel opens once same document commits")

        // H22-18: External editor stale-attempt suppression & timeout recovery!
        coord.externalEditorTimeoutForTesting = 0.08
        var launchCallbacks: [(Int32, Error?) -> Void] = []
        coord.externalEditorRunnerForTesting = { _, cb in
            launchCallbacks.append(cb)
            return {}
        }
        coord.handleOpenInExternalEditor()
        coord.handleOpenInExternalEditor()
        XCTAssertEqual(launchCallbacks.count, 2)
        // Second succeeds, then first fails late -> must NOT present obsolete failure!
        launchCallbacks[1](0, nil)
        launchCallbacks[0](1, nil)
        XCTAssertFalse(webView.subviews.contains(where: { $0 is IncidentNotice }), "H22-18: Late failure of superseded launch must stay silent")
        // Independently stalled launch times out with contextual notice!
        coord.handleOpenInExternalEditor()
        XCTAssertTrue(waitUntil(timeout: 1.5) { webView.subviews.contains(where: { $0 is IncidentNotice }) },
                      "H22-18: Stalled external editor launch must surface recoverable timeout notice")
        coord.teardown(webView: webView)
    }

    // MARK: - H22-19..H22-32 & H22-60: Quick Look recovery, bounded ledgers & CLI

    func testH22_19_MixedReadbackRetiresReadableDivergedFieldIndependently() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledger = isolation.rootDirectory.appendingPathComponent("h22-19.json")
        let enabledPK = RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
        let orderA = ["com.other.A"]
        let targetT = [QuickLookRegistration.identifier, "com.other.A"]
        let userB = ["com.user.B"]
        var snapReads = 0
        var orderRestoreWrites: [[String]] = []
        let res = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: {
                snapReads += 1
                switch snapReads {
                case 1: return .init(displayOrder: .valid(orderA), userHasOrdered: .valid(false))
                case 2: return .init(displayOrder: .valid(targetT), userHasOrdered: .valid(false))
                case 3:
                    // Verification snapshot: displayOrder diverged to userB, flag unreadable!
                    return .init(displayOrder: .valid(userB), userHasOrdered: .unreadable)
                default:
                    // Subsequent rollback snapshot: user returned to targetT! Must NOT roll back orderA!
                    return .init(displayOrder: .valid(targetT), userHasOrdered: .valid(false))
                }
            },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec == "/usr/bin/defaults" && args.first == "write" && args.contains("displayOrder"),
                   let idx = args.firstIndex(of: "-array") {
                    orderRestoreWrites.append(Array(args[(idx + 1)...]))
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            ledgerURL: ledger
        )
        XCTAssertFalse(res.succeeded)
        XCTAssertFalse(orderRestoreWrites.contains(orderA), "H22-19: Already-relinquished displayOrder must NOT be rolled back to A")
    }

    func testH22_20_H22_21_H22_22_H22_25_H22_26_H22_27_H22_28_H22_32_QuickLookHardening() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)

        // H22-20: Missing ANY mandatory v2 field leaves active v2 ledger intact & returns false.
        let validV2: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-v2",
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
            "pluginElectionRollbackState": "not-needed",
        ]
        for requiredKey in ["transactionID", "transactionState", "editorsRestored", "hasPreDisplayOrder", "hasPreUserHasOrdered", "wroteDisplayOrder", "displayOrderIntent", "wroteUserHasOrdered", "userHasOrderedIntent", "wrotePluginElection", "pluginElectionRollbackState"] {
            var bad = validV2
            bad.removeValue(forKey: requiredKey)
            let u = isolation.rootDirectory.appendingPathComponent("h22-20-missing-\(requiredKey).json")
            try JSONSerialization.data(withJSONObject: bad).write(to: u)
            XCTAssertFalse(QuickLookRegistration.reconcileInterruptedGUILedger(at: u), "H22-20: Missing \(requiredKey) must stay unresolved")
            XCTAssertTrue(FileManager.default.fileExists(atPath: u.path))
        }

        // H22-21: Truncated zero-exit child output MUST NOT authorize repair or positive diagnostics!
        let truncatedRes = QuickLookRegistration.run("/bin/sh", ["-c", "printf '+    com.xykong.Markdown.QuickLook(1)\\t/a\\n-    com.xykong.Markdown.QuickLook(1)\\t/a\\n'"], timeout: 5, maxOutputBytes: 42)
        XCTAssertEqual(truncatedRes.status, 0)
        XCTAssertTrue(truncatedRes.outputTruncated, "H22-21: Overflow past maxOutputBytes must set outputTruncated=true")
        XCTAssertFalse(truncatedRes.isOutputComplete)
        let diagTruncated = QuickLookRegistration.diagnosticSummary(appURL: app, runner: { exec, _ in
            exec.hasSuffix("pluginkit") ? truncatedRes : RegistrationCommandResult(status: 0, output: "")
        })
        XCTAssertTrue(diagTruncated.contains("- registrationQuery: incomplete"))
        XCTAssertTrue(diagTruncated.contains("- installedCopyEnabled: unknown"))

        // H22-22: repair-commit-ledger-failed returns actual `"pending"` election state + CLI guidance mentions pending reversal!
        var mockResult = QuickLookRepairResult()
        mockResult.errors = ["repair-commit-ledger-failed"]
        let cliCommitMsg = CLIErrorGuidance.formatQuickLookRepairFailure(result: mockResult, languagePreference: "en")
        XCTAssertTrue(cliCommitMsg.contains("disk space and permissions"))
        XCTAssertTrue(cliCommitMsg.contains("not reverted on next launch"))

        // H22-25: Numeric 0/1 NSNumber rejected as Bool in TSV warning AND Quick Look preferences!
        let tsvNumericZero = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: ["tsvLimited": NSNumber(value: 0), "tsvTruncated": kCFBooleanFalse!],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertTrue(tsvNumericZero?.contains("could not be verified") == true, "H22-25: Numeric 0 must surface unknown-completeness warning")
        let tsvTruePreserved = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: ["tsvLimited": kCFBooleanTrue!, "tsvTruncated": NSNumber(value: 0)],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertTrue(tsvTruePreserved?.contains("limited preview") == true)
        let prefSnap = QuickLookRegistration.currentOrderPreferencesSnapshot(domainProvider: {
            ["displayOrder": [QuickLookRegistration.identifier], "userHasOrdered": NSNumber(value: 0)]
        })
        XCTAssertEqual(prefSnap.userHasOrdered, .unreadable, "H22-25: Integer 0 preference must be .unreadable")

        // H22-26: External `FLUX_QL_CHANGE_LEDGER` repair still reconciles/blocks on unresolved default app ledger!
        let defaultLedger = isolation.rootDirectory.appendingPathComponent("h22-26-default.json")
        let installerLedger = isolation.rootDirectory.appendingPathComponent("h22-26-installer.json")
        try Data("{corrupt".utf8).write(to: defaultLedger)
        QuickLookRegistration.defaultLedgerURLForTesting = defaultLedger
        setenv("FLUX_QL_CHANGE_LEDGER", installerLedger.path, 1)
        let blockedExternal = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") }
        )
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        XCTAssertTrue(blockedExternal.errors.contains("repair-startup-recovery-unresolved"),
                      "H22-26: Unresolved default app ledger must block external installer repair")

        // H22-27: Oversized or stalled ledger read fails boundedly without stalling or deleting ledger!
        let oversizedLedger = isolation.rootDirectory.appendingPathComponent("h22-27-huge.json")
        try Data(repeating: 0x20, count: QuickLookRegistration.maxLedgerBytes + 64).write(to: oversizedLedger)
        XCTAssertEqual(QuickLookRegistration.readBoundedLedgerFile(at: oversizedLedger), .unreadable)
        XCTAssertFalse(QuickLookRegistration.reconcileInterruptedGUILedger(at: oversizedLedger))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oversizedLedger.path))

        let hangSem = DispatchSemaphore(value: 0)
        defer { hangSem.signal() }
        QuickLookRegistration.ledgerReadTimeoutForTesting = 0.08
        QuickLookRegistration.ledgerFileReaderForTesting = { _, _ in
            _ = hangSem.wait(timeout: .now() + 5.0)
            return .missing
        }
        let start = Date()
        XCTAssertEqual(QuickLookRegistration.readBoundedLedgerFile(at: oversizedLedger), .unreadable)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "H22-27: Stalled ledger reader must time out cleanly")
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil

        // H22-28: Mixed single-line LaunchServices error with -10822 + (-50) MUST NOT be benign!
        XCTAssertTrue(QuickLookRegistration.isBenignSpotlightScanWarning(RegistrationCommandResult(status: 1, output: "Spotlight scan failed (-10822)")))
        XCTAssertFalse(QuickLookRegistration.isBenignSpotlightScanWarning(RegistrationCommandResult(status: 1, output: "Spotlight scan throttled (-10822); registration failed (-50)")))
        XCTAssertFalse(QuickLookRegistration.isBenignSpotlightScanWarning(RegistrationCommandResult(status: 1, output: "Spotlight scan failed (-10822)", outputTruncated: true)))

        // H22-32: Suffix-matching identifier (`other.com.xykong.Markdown.QuickLook(1)`) MUST NOT match!
        let mixedPK = "+    other.\(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        XCTAssertEqual(QuickLookRegistration.classifyPluginElection(mixedPK, expectedExtension: ext), "absent")
        let summary = QuickLookRegistration.registrationSummary(mixedPK, expectedExtension: ext)
        XCTAssertEqual(summary["registeredCopies"], "0")
    }

    func testH22_23_H22_24_H22_29_H22_30_H22_31_H22_60_SelfTestCLITerminalAndLocalization() throws {
        // H22-23 & H22-31: Self-test records setup-failed separately from lastVerified AND cancels scheduled log query!
        let defaults = isolation.defaults
        defaults.set("rendered", forKey: "quickLookLastProbeResult")
        defaults.set("rendered", forKey: "quickLookLastVerifiedProbeResult")
        let st = QuickLookSelfTest()
        st.defaultsStoreForTesting = defaults
        st.extensionInfoProviderForTesting = { nil }
        let setupExp = expectation(description: "setupFailed")
        st.startWithOutcome { outcome in
            XCTAssertEqual(outcome, .setupFailed)
            setupExp.fulfill()
        }
        wait(for: [setupExp], timeout: 3.0)
        XCTAssertEqual(defaults.string(forKey: "quickLookLastProbeResult"), "setup-failed")
        XCTAssertEqual(defaults.string(forKey: "quickLookLastVerifiedProbeResult"), "rendered")
        let diag = QuickLookRegistration.diagnosticSummary(
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            defaultsStore: defaults
        )
        XCTAssertTrue(diag.contains("- lastExplicitPreviewTest: setup-failed"))
        XCTAssertTrue(diag.contains("- lastVerifiedPreviewTest: rendered"))

        // H22-31: Cancel before poll delay -> ZERO queryRunner invocations!
        var queryCalls = 0
        let stCancel = QuickLookSelfTest()
        stCancel.defaultsStoreForTesting = defaults
        stCancel.extensionInfoProviderForTesting = { (URL(fileURLWithPath: "/usr/bin/true"), "1.0", "1") }
        stCancel.pollDelayForTesting = 0.25
        stCancel.logQueryRunnerForTesting = { _ in
            queryCalls += 1
            return RegistrationCommandResult(status: 0, output: "[]")
        }
        let cancelExp = expectation(description: "cancelled")
        stCancel.startWithOutcome { outcome in
            XCTAssertEqual(outcome, .cancelled)
            cancelExp.fulfill()
        }
        stCancel.simulateUserWindowCloseForTesting()
        wait(for: [cancelExp], timeout: 1.0)
        _ = waitUntil(timeout: 0.4) { false }
        XCTAssertEqual(queryCalls, 0, "H22-31: Cancelling self-test must cancel scheduled log query before invocation")

        // H22-24: Closed pipe returns false cleanly without SIGPIPE termination!
        var pipeFDs: [Int32] = [0, 0]
        XCTAssertEqual(Darwin.pipe(&pipeFDs), 0)
        Darwin.close(pipeFDs[0]) // close reader immediately
        defer { Darwin.close(pipeFDs[1]) }
        XCTAssertFalse(CLITerminalIO.emitRegisterOnlyAcknowledgment(token: "tok-123", to: pipeFDs[1], budgetSeconds: 0.2),
                       "H22-24: Closed stdout pipe must return false cleanly without SIGPIPE crash")

        // H22-29 & H22-30: Contiguous stderr order (headline -> TSV warning -> report) + commit timeout preserves TSV warning!
        let mdURL = isolation.rootDirectory.appendingPathComponent("t.tsv")
        let pdfURL = isolation.rootDirectory.appendingPathComponent("t.pdf")
        try "a\tb\n1\t2\n".write(to: mdURL, atomically: true, encoding: .utf8)
        var stderrChunks: [String] = []
        var exitCodeObserved: Int32?
        let exporter = CLIExporter(
            rawInputPath: mdURL.path,
            rawOutputPath: pdfURL.path,
            currentDirectory: isolation.rootDirectory.path,
            timeoutSeconds: 0.05,
            exitHandler: { code in exitCodeObserved = code }
        )
        exporter.terminalOutputWriterForTesting = { text, toStdout in
            if !toStdout { stderrChunks.append(text) }
        }
        exporter.recordTSVCompletenessStatusForTesting(statusValue: ["tsvLimited": kCFBooleanTrue!], evaluationError: nil, byteTruncated: false, languagePreference: "en")
        let arbiter = PDFPublicationArbiter()
        XCTAssertTrue(arbiter.tryBeginCommit())
        exporter.attachPrintArbiterForTesting(arbiter, cancelCleanup: {})
        exporter.triggerTimeoutForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { exitCodeObserved != nil })
        XCTAssertEqual(exitCodeObserved, 1)
        XCTAssertEqual(stderrChunks.count, 1, "H22-29: Mandatory stderr output must be emitted as ONE contiguous write")
        let combinedStderr = stderrChunks.joined()
        XCTAssertTrue(combinedStderr.contains("limited preview"), "H22-30: Stalled commit timeout must include captured TSV completeness warning")
        XCTAssertTrue(combinedStderr.contains("Stage: timeout"))

        // H22-60: Localized success / progress / related earlier errors across non-English locale!
        var multiErr = QuickLookRepairResult()
        multiErr.errors = ["preview-order:1", "repair-commit-ledger-failed"]
        let zhRepair = CLIErrorGuidance.formatQuickLookRepairFailure(result: multiErr, languagePreference: "zh-Hans")
        XCTAssertTrue(zhRepair.contains("相关的先前错误：preview-order:1"), "H22-60: Related earlier errors must localize while keeping error codes")
        XCTAssertTrue(CLIErrorGuidance.localized("✅ PDF exported to: %@", languagePreference: "de").contains("exportiert"))
        XCTAssertTrue(CLIErrorGuidance.localized("Loading renderer…", languagePreference: "ar").contains("تحميل"))
    }

    // MARK: - H22-33..H22-47: Drafts, materials, persistence & FeedbackView

    @MainActor
    func testH22_33_H22_34_H22_36_H22_37_H22_41_H22_42_H22_44_MaterialPersistenceAndControls() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h22-mat", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 400
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 5_000
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 5_000

        // H22-36 & H22-37: Three distinct documents reveal Switch Saved Draft immediately AND NFC vs NFD at same URL stays distinct!
        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(inc)
        draft.includeDiagnostics = false
        let win = FeedbackMaterialWindow(draft)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        let sameURL = dir.appendingPathComponent("accent.md")
        try nfc.write(to: sameURL, atomically: true, encoding: .utf8)
        win.applyChosenDocument(sameURL)
        try nfd.write(to: sameURL, atomically: true, encoding: .utf8)
        win.applyChosenDocument(sameURL)
        XCTAssertEqual(win.previousDocumentTextForTesting?.utf8.elementsEqual(nfc.utf8), true, "H22-37: NFC/NFD at same URL must preserve displaced version")
        let doc3 = dir.appendingPathComponent("third.md")
        try "THIRD".write(to: doc3, atomically: true, encoding: .utf8)
        win.applyChosenDocument(doc3)
        XCTAssertTrue(win.isSwitchAlternateSnapshotVisibleForTesting, "H22-36: Switch Saved Draft must become visible immediately after 3rd replacement")

        // H22-42: Deferred close during slow document read cancelled when user resumes typing!
        let slowDoc = dir.appendingPathComponent("slow.md")
        try "SLOW".write(to: slowDoc, atomically: true, encoding: .utf8)
        let readLatch = DispatchSemaphore(value: 0)
        defer { readLatch.signal() }
        win.documentReaderForTesting = { _ in
            _ = readLatch.wait(timeout: .now() + 5.0)
            return FeedbackReproduction.Snapshot(source: "SLOW_LOADED")
        }
        win.beginChooseDocumentForTesting(slowDoc)
        XCTAssertFalse(win.windowShouldClose(win.window!))
        // User resumes editing -> cancels deferred close!
        win.setEditorTextForTesting("RESUMED_USER_EDIT")
        readLatch.signal()
        _ = waitUntil(timeout: 0.25) { false }
        XCTAssertFalse(win.isClosedForTesting, "H22-42: Resumed editing must cancel deferred close")
        XCTAssertEqual(win.editorTextForTesting, "RESUMED_USER_EDIT")

        // H22-41: Stalled document read times out boundedly instead of leaving window unclosable!
        let stallLatch = DispatchSemaphore(value: 0)
        defer { stallLatch.signal() }
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08
        win.documentReaderForTesting = { _ in
            _ = stallLatch.wait(timeout: .now() + 5.0)
            return FeedbackReproduction.Snapshot(source: "LATE")
        }
        win.beginChooseDocumentForTesting(slowDoc)
        XCTAssertTrue(waitUntil(timeout: 1.5) { !win.isChoosingDocumentForTesting && win.isReportFailureVisibleForTesting },
                      "H22-41: Stalled document read must time out boundedly and remain recoverable")
        win.window?.close()
    }

    @MainActor
    func testH22_35_H22_38_H22_39_H22_40_H22_43_H22_45_H22_46_H22_47_FeedbackViewHardening() throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })

        // H22-38: Auto-enrichment between beginClearSettingsHistoryRequest and completion must NOT block regenerate!
        let baseTok = store.applyGeneratedDiagnostics("OLD_HISTORY")
        let clearReq = store.beginClearSettingsHistoryRequest()
        store.appendAsyncDiagnosticsIfUnedited("\n## Quick Look diagnostics\n- ok: true", expectingBase: "OLD_HISTORY", incidentID: baseTok.incidentID, generation: baseTok.generation)
        XCTAssertFalse(store.diagnostics.contains("Quick Look diagnostics"), "H22-38: Pre-clear enrichment invalidated by clear start")
        var regenerated = false
        store.applyClearSettingsHistoryResult(
            cleared: true,
            expectingIncidentID: baseTok.incidentID,
            requestID: clearReq,
            expectingUserDiagnosticsEditRevision: store.userDiagnosticsEditRevision,
            regenerate: {
                regenerated = true
                store.applyGeneratedDiagnostics("CLEARED_HISTORY")
            }
        )
        XCTAssertTrue(regenerated)
        XCTAssertEqual(store.diagnostics, "CLEARED_HISTORY")

        // H22-37 (FeedbackView notes NFC vs NFD):
        store.notes = "caf\u{00E9}"
        let revNFC = store.notesEditRevision
        store.notes = "cafe\u{0301}"
        XCTAssertGreaterThan(store.notesEditRevision, revNFC, "H22-37: NFC -> NFD note edit must bump notesEditRevision")

        // H22-39: Older Save-and-New request returns draftUnchanged == false after A -> B -> A switch!
        let saveLatch = DispatchSemaphore(value: 0)
        defer { saveLatch.signal() }
        let dest1 = isolation.rootDirectory.appendingPathComponent("save1.md")
        var save1Result: (Bool, Bool)?
        store.saveReportAsyncDetailed(to: dest1, writer: { content, url in
            _ = saveLatch.wait(timeout: .now() + 5.0)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }) { ok, unchanged in
            save1Result = (ok, unchanged)
        }
        let origID = store.trackingIncident.id
        store.startNewReport(preserveCurrent: true)
        XCTAssertTrue(store.restorePreviousDraft(origID))
        saveLatch.signal()
        XCTAssertTrue(waitUntil { save1Result != nil })
        XCTAssertEqual(save1Result?.0, true)
        XCTAssertEqual(save1Result?.1, false, "H22-39: Returning to draft A after A->B->A must NOT mark old save unchanged")

        // H22-45: Copy & browser failures capture contextual OperationActionFailure with frozen incident!
        XCTAssertFalse(store.copyReport(using: { _ in false }))
        XCTAssertEqual(store.operationActionFailure?.stage, "report-copy")
        let followUp = FeedbackFollowUpController(file: isolation.rootDirectory.appendingPathComponent("h22-45-fu.json"), openURL: { _ in false }, defaults: isolation.defaults)
        XCTAssertFalse(store.openGitHubReport(followUp: followUp, using: { _ in false }))
        XCTAssertEqual(store.operationActionFailure?.stage, "report-browser")
        var reportedStage: String?
        store.discardFailureReportHandlerForTesting = { d, _ in reportedStage = d.incident.stage }
        store.reportOperationActionFailure(review: false)
        XCTAssertEqual(reportedStage, "report-browser")

        // H22-46: Repeated failed saves deduplicate identical payloads, bound RAM via private spill, and page reveal!
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 2000
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = isolation.rootDirectory.appendingPathComponent("failed-save-spill", isDirectory: true)
        store.notes = String(repeating: "Z", count: 1200)
        for i in 0..<3 {
            let exp = expectation(description: "dup fail \(i)")
            store.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("dup-\(i).md"), writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }) { _ in exp.fulfill() }
            wait(for: [exp], timeout: 3.0)
        }
        XCTAssertEqual(store.allFailedReportSaves.count, 1, "H22-46: Identical failed snapshots for same incident must deduplicate")
        for i in 0..<10 {
            store.notes = "DISTINCT_\(i)_" + String(repeating: "Q", count: 1000)
            let exp = expectation(description: "distinct fail \(i)")
            store.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("dist-\(i).md"), writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }) { _ in exp.fulfill() }
            wait(for: [exp], timeout: 3.0)
        }
        XCTAssertLessThanOrEqual(store.totalFailedReportSaveInMemoryBytes, 2000, "H22-46: In-memory failed save bytes must stay bounded via spill")
        let beforeRevealOverflow = store.overflowFailedReportSaves.count
        XCTAssertGreaterThan(beforeRevealOverflow, 0)
        store.revealOlderFailedReportSaves(pageSize: 2)
        XCTAssertEqual(store.overflowFailedReportSaves.count, max(0, beforeRevealOverflow - 2), "H22-46: Reveal must page instead of dumping all overflow at once")

        // H22-40: Dismissing a failed save invalidates pending clipboard copy!
        let targetEntry = try XCTUnwrap(store.failedReportSaves.first)
        store.dismissFailedReportSave(targetEntry.id)
        XCTAssertFalse(store.copyFailedReportSnapshot(targetEntry.id, using: { _ in XCTFail("Dismissed snapshot must never write clipboard"); return true }))

        // H22-43 & H22-47: Evicted cleanup dismissal acknowledges cleanup-only quit without clearing dirty spill, and retry preserves opt-out!
        let evictedID = UUID()
        let spillDir = isolation.rootDirectory.appendingPathComponent("h22-43-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        try Data("{\"placeholder\":true}".utf8).write(to: spillDir.appendingPathComponent("\(evictedID.uuidString).json"))
        let removeLatch = DispatchSemaphore(value: 0)
        defer { removeLatch.signal() }
        let failRemove = true
        var blockRemove = false
        FeedbackMaterialWindow.spillFileRemoverForTesting = { _ in
            if blockRemove { _ = removeLatch.wait(timeout: .now() + 5.0) }
            if failRemove { throw CocoaError(.fileWriteNoPermission) }
        }
        let discardDone = expectation(description: "evicted discard fails")
        FeedbackMaterialWindow.discardArchivedMaterials(for: evictedID, isEvictedCleanup: true) { ok, _ in
            XCTAssertFalse(ok)
            discardDone.fulfill()
        }
        wait(for: [discardDone], timeout: 3.0)
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures)
        FeedbackMaterialWindow.acknowledgeCleanupFailureDismissed(for: evictedID)
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures, "H22-43: Acknowledging dismissed cleanup-only failure clears quit blocker")

        // H22-47: Seed cleanup row, start retry while blocked, toggle opt-out OFF during retry -> failure preserves opt-out!
        let cleanupInc = ErrorIncident(kind: .fileRead, source: .app, stage: "material-evict-cleanup")
        let rowDraft = IncidentDraft(cleanupInc)
        store.archivedMaterialCleanupFailures = [
            GeneralFeedbackDraftStore.PendingArchivedCleanupFailure(id: evictedID, label: "evicted", failureDraft: rowDraft, includeDiagnostics: true)
        ]
        blockRemove = true
        let retryDone = expectation(description: "retry fails")
        store.retryArchivedMaterialCleanup(evictedID) { ok in
            XCTAssertFalse(ok)
            retryDone.fulfill()
        }
        store.archivedMaterialCleanupFailures[0].includeDiagnostics = false
        removeLatch.signal()
        wait(for: [retryDone], timeout: 3.0)
        XCTAssertEqual(store.archivedMaterialCleanupFailures.first?.includeDiagnostics, false, "H22-47: Retry failure must preserve user's opt-out made while retry ran")
        XCTAssertEqual(store.archivedMaterialCleanupFailures.first?.failureDraft.includeDiagnostics, false)
    }

    // MARK: - H22-48..H22-59: Reply tracking, unread state & attachments

    @MainActor
    func testH22_48_H22_49_H22_50_H22_51_H22_52_H22_53_H22_54_H22_55_H22_56_H22_57_H22_58_H22_59_FollowUpHardening() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h22-fu", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // H22-49: History recovery after unreadable load preserves session's pending untrack marker!
        let fuFile49 = dir.appendingPathComponent("h22-49.json")
        let inc49 = UUID()
        var diskState49 = FeedbackFollowUpState()
        diskState49.register(incident: inc49, date: Date(timeIntervalSince1970: 1000))
        try diskState49.save(to: fuFile49)
        let badFile49 = dir.appendingPathComponent("h22-49-bad.json")
        try Data("{broken".utf8).write(to: badFile49)
        let ctrl49 = FeedbackFollowUpController(file: badFile49, openURL: { _ in true }, defaults: isolation.defaults)
        XCTAssertTrue(ctrl49.historyUnavailable)
        ctrl49.untrack(inc49)
        // Swap good disk file into place and recover -> inc49 MUST stay untracked!
        try Data(contentsOf: fuFile49).write(to: badFile49, options: .atomic)
        let rec49 = await withCheckedContinuation { cont in
            ctrl49.retryLoadHistoryAndMergeAsync { cont.resume(returning: $0) }
        }
        XCTAssertTrue(rec49)
        XCTAssertFalse(ctrl49.state.reports.contains(where: { $0.incident == inc49 }), "H22-49: Pending untrack must survive history recovery")

        // H22-51: Discovery rejects non-string/non-null Issue body as malformed & refuses automatic link!
        let fuFile51 = dir.appendingPathComponent("h22-51.json")
        let inc51 = UUID()
        var st51 = FeedbackFollowUpState()
        st51.register(incident: inc51, date: Date(timeIntervalSince1970: 1_700_000_000))
        try st51.save(to: fuFile51)
        R22MockURLProtocol.handler = { _ in
            let rows: [[String: Any]] = [
                ["number": 51, "title": "Match", "body": "Incident: \(inc51.uuidString)", "user": ["login": "u"], "created_at": "2023-11-15T00:00:00Z"],
                ["number": 52, "title": "MalformedBody", "body": ["nested": "object"], "user": ["login": "u"], "created_at": "2023-11-15T00:01:00Z"]
            ]
            return (200, nil, ["Content-Type": "application/json"], try JSONSerialization.data(withJSONObject: rows))
        }
        let ctrl51 = FeedbackFollowUpController(file: fuFile51, session: makeMockSession(), openURL: { _ in true }, now: { Date(timeIntervalSince1970: 1_700_000_500) }, defaults: isolation.defaults)
        ctrl51.refresh(force: true)
        let done51 = await waitUntilAsync { !ctrl51.isRefreshingForTesting }
        XCTAssertTrue(done51)
        XCTAssertNil(ctrl51.state.reports.first(where: { $0.incident == inc51 })?.issue,
                     "H22-51: Malformed object body must mark discovery inconclusive and prevent auto-link")

        // H22-52: Obsolete in-flight link A completing while frozen must NOT replace newer correction B queued during quit!
        let fuFile52 = dir.appendingPathComponent("h22-52.json")
        let inc52 = UUID()
        var st52 = FeedbackFollowUpState()
        st52.register(incident: inc52, date: Date(timeIntervalSince1970: 1000))
        try st52.save(to: fuFile52)
        let linkALatch = DispatchSemaphore(value: 0)
        defer { linkALatch.signal() }
        R22MockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues/10") {
                _ = linkALatch.wait(timeout: .now() + 5.0)
                return (200, nil, [:], Data(#"{"number":10,"title":"Wrong A","body":"","created_at":"2023-11-15T00:00:00Z","html_url":"https://github.com/xykong/flux-markdown/issues/10"}"#.utf8))
            }
            if path.hasSuffix("/issues/20") {
                return (200, nil, [:], Data(#"{"number":20,"title":"Right B","body":"","created_at":"2023-11-15T00:00:00Z","html_url":"https://github.com/xykong/flux-markdown/issues/20"}"#.utf8))
            }
            return (200, nil, [:], Data("[]".utf8))
        }
        let ctrl52 = FeedbackFollowUpController(file: fuFile52, session: makeMockSession(), openURL: { _ in true }, defaults: isolation.defaults)
        ctrl52.link("https://github.com/xykong/flux-markdown/issues/10", incident: inc52)
        ctrl52.freezeForTermination()
        ctrl52.link("https://github.com/xykong/flux-markdown/issues/20", incident: inc52)
        linkALatch.signal()
        try? await Task.sleep(nanoseconds: 80_000_000)
        ctrl52.thawAfterCancelledTermination()
        let linked20 = await waitUntilAsync { ctrl52.state.reports.first(where: { $0.incident == inc52 })?.issue?.number == 20 }
        XCTAssertTrue(linked20, "H22-52: Thaw must verify and associate corrected Issue #20, not obsolete #10")

        // H22-53, H22-54, H22-55, H22-59: Attachment deletion history, unrelated-delete review isolation, coalesced terminal delete, rescan clear!
        let fuFileAtt = dir.appendingPathComponent("h22-att.json")
        let ctrlAtt = FeedbackFollowUpController(file: fuFileAtt, openURL: { _ in true }, defaults: isolation.defaults)
        let incAtt = ErrorIncident(kind: .general, source: .app, stage: "att")
        let jobA = FeedbackAttachmentJob(incident: incAtt, notes: "a", includeDiagnostics: false, document: "A", displayName: "a.md", fingerprint: String(repeating: "1", count: 64), key: String(repeating: "a", count: 64), receipt: nil, sharePublic: false)
        let jobB = FeedbackAttachmentJob(incident: incAtt, notes: "b", includeDiagnostics: false, document: "B", displayName: "b.md", fingerprint: String(repeating: "2", count: 64), key: String(repeating: "b", count: 64), receipt: nil, sharePublic: false)
        let jobOther = FeedbackAttachmentJob(incident: ErrorIncident(kind: .general, source: .app, stage: "other"), notes: "o", includeDiagnostics: false, document: "O", displayName: "o.md", fingerprint: String(repeating: "3", count: 64), key: String(repeating: "c", count: 64), receipt: nil, sharePublic: false)

        // H22-54: Block review of jobOther, delete jobA -> jobOther MUST STILL OPEN!
        let reviewGate = DispatchSemaphore(value: 0)
        defer { reviewGate.signal() }
        ctrlAtt.attachmentMetadataLoaderForTesting = { id in
            id == jobOther.incident.id ? jobOther : nil
        }
        ctrlAtt.attachmentDraftHydrator = { job in
            _ = reviewGate.wait(timeout: .now() + 5.0)
            return IncidentDraft(job.incident)
        }
        var reviewedOutcome: AttachmentReviewOutcome?
        ctrlAtt.showReviewedDraftHandler = { _ in }
        ctrlAtt.reviewAttachmentJobWithOutcome(jobOther) { reviewedOutcome = $0 }
        // H22-53 & H22-55: Delete jobA (coalescing repeated click!), then delete jobB -> BOTH A and B invalidated!
        var revokeCalls = 0
        ctrlAtt.revokeAttachmentProviderForTesting = { _, key, _ in
            revokeCalls += 1
            try? await Task.sleep(nanoseconds: 40_000_000)
            return .serverRevoked
        }
        ctrlAtt.deleteAttachmentJob(jobA)
        ctrlAtt.deleteAttachmentJob(jobA) // duplicate click while pending -> coalesced!
        let delADone = await waitUntilAsync { !ctrlAtt.isDeletingAttachment(jobA) }
        XCTAssertTrue(delADone)
        XCTAssertEqual(revokeCalls, 1, "H22-55: Duplicate Delete clicks while pending must coalesce to 1 revoke")
        ctrlAtt.deleteAttachmentJob(jobA) // post-confirmation click -> ignored!
        XCTAssertEqual(revokeCalls, 1, "H22-55: Confirmed deletion must remain terminal")
        ctrlAtt.deleteAttachmentJob(jobB)
        let delBDone = await waitUntilAsync { !ctrlAtt.isDeletingAttachment(jobB) }
        XCTAssertTrue(delBDone)
        XCTAssertFalse(ctrlAtt.isAttachmentKeyStillValid(incidentID: incAtt.id, key: jobA.key), "H22-53: First deleted key A must stay invalid after deleting B")
        XCTAssertFalse(ctrlAtt.isAttachmentKeyStillValid(incidentID: incAtt.id, key: jobB.key))
        XCTAssertTrue(ctrlAtt.isAttachmentKeyStillValid(incidentID: incAtt.id, key: String(repeating: "z", count: 64)))

        reviewGate.signal()
        let reviewDone = await waitUntilAsync { reviewedOutcome != nil }
        XCTAssertTrue(reviewDone)
        XCTAssertEqual(reviewedOutcome, .opened, "H22-54: Deleting unrelated jobA must NOT cancel jobOther review")

        // H22-56: Rate-limited multi-page report A checkpoints verified prefix & rotates to 1-page report B!
        let fuFile56 = dir.appendingPathComponent("h22-56.json")
        let incA = UUID(), incB = UUID()
        var st56 = FeedbackFollowUpState()
        st56.register(incident: incA, date: Date(timeIntervalSince1970: 1000))
        st56.register(incident: incB, date: Date(timeIntervalSince1970: 1010))
        try st56.associate(incident: incA, candidates: [FeedbackIssue(number: 201, title: "A", body: "", author: "u", createdAt: Date(timeIntervalSince1970: 1000))], manual: true)
        try st56.associate(incident: incB, candidates: [FeedbackIssue(number: 202, title: "B", body: "", author: "u", createdAt: Date(timeIntervalSince1970: 1010))], manual: true)
        try st56.save(to: fuFile56)
        let bLock = NSLock()
        var budget56 = 1
        let setBudget56: (Int) -> Void = { newVal in
            bLock.withLock { budget56 = newVal }
        }
        var checkedB = false
        R22MockURLProtocol.handler = { req in
            let ok = bLock.withLock { () -> Bool in
                guard budget56 > 0 else { return false }
                budget56 -= 1
                return true
            }
            if !ok {
                return (429, nil, ["Retry-After": "0"], Data("{}".utf8))
            }
            let urlStr = req.url?.absoluteString ?? ""
            if urlStr.contains("/issues/201/comments") {
                if urlStr.contains("page=1") {
                    return (200, nil, ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues/201/comments?page=2>; rel=\"next\""],
                            Data(#"[{"id":5001,"user":{"login":"m"},"body":"p1","created_at":"2026-01-01T00:00:00Z"}]"#.utf8))
                }
                return (200, nil, [:], Data(#"[{"id":5002,"user":{"login":"m"},"body":"p2","created_at":"2026-01-01T00:01:00Z"}]"#.utf8))
            }
            if urlStr.contains("/issues/202/comments") {
                checkedB = true
                return (200, nil, [:], Data(#"[{"id":6001,"user":{"login":"m"},"body":"b1","created_at":"2026-01-01T00:02:00Z"}]"#.utf8))
            }
            return (200, nil, [:], Data("[]".utf8))
        }
        var now56 = Date(timeIntervalSince1970: 10_000)
        let ctrl56 = FeedbackFollowUpController(file: fuFile56, session: makeMockSession(), openURL: { _ in true }, now: { now56 }, defaults: isolation.defaults)
        ctrl56.refresh(force: true)
        let done56a = await waitUntilAsync { !ctrl56.isRefreshingForTesting }
        XCTAssertTrue(done56a)
        // Run 1 fetched verified page 1 of A, hit 429 on page 2 -> saved cursor nextPage==2 AND rotated to B!
        XCTAssertEqual(ctrl56.state.reports.first(where: { $0.incident == incA })?.commentCursor?.nextPage, 2,
                       "H22-56: Verified page 1 prefix of A must checkpoint before throttling")
        now56 = now56.addingTimeInterval(3600)
        setBudget56(1)
        ctrl56.refresh(force: true)
        let done56b = await waitUntilAsync { !ctrl56.isRefreshingForTesting }
        XCTAssertTrue(done56b)
        XCTAssertTrue(checkedB, "H22-56: Next reset window must rotate to B instead of starving it behind A")

        // H22-57: Unlinking retires pending/delivered notification & suppresses stale acceptance from notifiedLog!
        let fuFile57 = dir.appendingPathComponent("h22-57.json")
        let inc57 = UUID()
        var st57 = FeedbackFollowUpState()
        st57.register(incident: inc57, date: Date(timeIntervalSince1970: 1000))
        try st57.associate(incident: inc57, candidates: [FeedbackIssue(number: 301, title: "N", body: "", author: "u", createdAt: Date(timeIntervalSince1970: 1000))], manual: true)
        st57.merge(number: 301, replies: [FeedbackReply(id: 7001, author: "m", body: "hi", createdAt: Date(timeIntervalSince1970: 2000), updatedAt: nil)], compact: false)
        try st57.save(to: fuFile57)
        let ctrl57 = FeedbackFollowUpController(file: fuFile57, openURL: { _ in true }, defaults: isolation.defaults)
        var heldNotifCB: ((Error?) -> Void)?
        var removedNotifIDs: [String] = []
        ctrl57.notificationAdder = { _, cb in heldNotifCB = cb }
        ctrl57.notificationRemover = { ids in removedNotifIDs.append(contentsOf: ids) }
        ctrl57.confirmUnlinkIssueForTesting = { _, _ in true }
        ctrl57.notifyNewReplies()
        XCTAssertNotNil(heldNotifCB)
        let unlinkExp = expectation(description: "unlinked")
        ctrl57.unlinkIssue(for: inc57, expectedIssueNumber: 301) { _ in unlinkExp.fulfill() }
        await fulfillment(of: [unlinkExp], timeout: 3.0)
        XCTAssertTrue(removedNotifIDs.contains("issue-301"), "H22-57: Unlinking must retire issue-301 notification")
        heldNotifCB?(nil)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertFalse((isolation.defaults.stringArray(forKey: "feedback.notifiedReplies") ?? []).contains("301-7001"),
                       "H22-57: Stale notification acceptance after unlink must not pollute notifiedLog")
        XCTAssertEqual(ctrl57.presentationOptionsForNotificationForTesting(replyID: "301-7001", issueNumber: 301), [])

        // H22-58: Blocked attachment scan does NOT delay follow-up history writes or quit flush!
        let scanBlock = DispatchSemaphore(value: 0)
        defer { scanBlock.signal() }
        let fuFile58 = dir.appendingPathComponent("h22-58.json")
        let ctrl58 = FeedbackFollowUpController(
            file: fuFile58,
            openURL: { _ in true },
            defaults: isolation.defaults,
            attachmentScanProvider: {
                _ = scanBlock.wait(timeout: .now() + 5.0)
                return FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: [])
            },
            deferInitialLoad: true
        )
        ctrl58.reloadAttachmentJobs()
        ctrl58.register(ErrorIncident(kind: .general, source: .app, stage: "h22-58"))
        let flushExp = expectation(description: "quit flush completes while scan blocked")
        var flushOK = false
        ctrl58.flushPendingPersistenceForTermination(timeout: 1.5) { ok in
            flushOK = ok
            flushExp.fulfill()
        }
        await fulfillment(of: [flushExp], timeout: 1.5)
        XCTAssertTrue(flushOK, "H22-58: Blocked attachment scan must NOT delay follow-up history writes or quit")
    }

    // MARK: - H22-61, H22-62, H22-63: Restart warning, usage telemetry & Sparkle recovery panel

    @MainActor
    func testH22_61_H22_62_H22_63_RestartWarningTelemetryVersioningAndUpdatePanelBounds() async {
        // H22-61: Cancelled restart warning continuation cannot reactivate termination!
        var capturedProceed: (() -> Void)?
        let coord = AppRelaunchCoordinator(
            flushPreferencesDetailed: { cb in
                cb(.init(preferencesSaved: true, historySaved: false, historyUnreadableOnDisk: true))
            },
            launchReplacement: { _, cb in cb(true, nil) },
            terminateApp: { XCTFail("H22-61: Cancelled restart continuation must NEVER terminate") },
            presentHistoryWarning: { _, _, proceed in capturedProceed = proceed },
            deferLaunchUntilTerminationConfirmed: true
        )
        coord.requestRelaunch()
        let gotProceed = await waitUntilAsync { capturedProceed != nil }
        XCTAssertTrue(gotProceed)
        coord.cancelPendingRelaunch()
        capturedProceed?()
        capturedProceed?()
        XCTAssertFalse(coord.hasPendingConfirmedRelaunch, "H22-61: Stale continuation must remain inert after cancel")

        // H22-62: UsageTelemetrySettingController ignores stale pre-write reads and preserves unavailable draft!
        var readCallbacks: [(UsageTelemetry.AvailabilityState) -> Void] = []
        var writeCallbacks: [(Bool) -> Void] = []
        let ctrl = UsageTelemetrySettingController(
            readAvailability: { cb in readCallbacks.append(cb) },
            writeEnabled: { _, cb in writeCallbacks.append(cb) }
        )
        ctrl.refreshAvailability() // read #1 (stale enabled)
        XCTAssertEqual(readCallbacks.count, 1)
        ctrl.applyEnabled(false) // write -> invalidates read #1!
        XCTAssertTrue(ctrl.isUpdating)
        // Second write while busy is rejected!
        ctrl.applyEnabled(true)
        XCTAssertEqual(writeCallbacks.count, 1, "H22-62: Control must stay busy until confirming readback finishes")
        writeCallbacks[0](true) // write succeeded -> starts confirming read #2 while still isUpdating!
        let gotSecondRead = await waitUntilAsync { readCallbacks.count == 2 }
        XCTAssertTrue(gotSecondRead)
        XCTAssertTrue(ctrl.isUpdating)
        readCallbacks[1](.disabled) // confirming read #2 settles disabled
        let settledDisabled = await waitUntilAsync { !ctrl.isUpdating && ctrl.loadState == .resolved(.disabled) }
        XCTAssertTrue(settledDisabled)
        readCallbacks[0](.enabled(installationID: "r22-id", disclosed: true)) // stale read #1 finishes late -> MUST NOT revert enabled to true!
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(ctrl.loadState, .resolved(.disabled), "H22-62: Stale read #1 must not overwrite confirmed disabled state")

        // H22-63: UpdateRecoveryPanel applies RTL direction for Arabic & clamps height inside compact screen frame!
        let incident = ErrorFeedback.capture(.update, stage: "update-check")
        let draft = IncidentDraft(incident)
        let compactScreen = CGRect(x: 0, y: 0, width: 600, height: 340)
        let panel = UpdateRecoveryPanel(
            draft: draft,
            languagePreference: "ar",
            visibleScreenFrameProvider: { compactScreen }
        )
        XCTAssertEqual(panel.contentLayoutDirectionForTesting, .rightToLeft, "H22-63: Arabic preference must apply RTL layout direction")
        panel.toggleDetailsForTesting()
        XCTAssertLessThanOrEqual(panel.panelFrameForTesting.height, compactScreen.height, "H22-63: Expanded panel must stay within compact visible screen height")
        XCTAssertLessThanOrEqual(panel.panelFrameForTesting.width, compactScreen.width, "H22-63: Panel must stay within compact visible screen width")
        XCTAssertFalse(panel.detailsScrollViewForTesting.isHidden)
        XCTAssertFalse(panel.details.isHidden)
    }
}
