import AppKit
import Darwin
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

private final class R23MockURLProtocol: URLProtocol {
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

/// Regression tests for ALL 23 Round 23 Host App & CLI findings (`H23-01..H23-23`).
final class Round23HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round23-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R23MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R23MockURLProtocol.handler = nil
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
        FeedbackMaterialWindow.clearPreservedStatesForTesting()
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
        CLITerminalIO.pollReadinessForTesting = nil
        CLITerminalIO.writeChunkForTesting = nil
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

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R23MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 4.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        return predicate()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return predicate()
    }

    private func makeTestWindow(rect: NSRect = NSRect(x: 0, y: 0, width: 500, height: 400)) -> NSWindow {
        let win = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        openedWindows.append(win)
        return win
    }

    @discardableResult
    private func writeSpillJSON(
        in spillDir: URL,
        filename: String,
        sampleText: String,
        documentText: String? = nil,
        includeDiagnostics: Bool = false,
        customDiagnostics: String? = nil
    ) throws -> URL {
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        var payload: [String: Any] = [
            "stateVersion": UUID().uuidString,
            "activeSnapshotID": UUID().uuidString,
            "sampleSlot": [
                "text": sampleText,
                "provenance": "user-edited-sample",
                "displayName": "sample.md",
                "resources": [],
            ],
            "activeModeIndex": documentText != nil ? 1 : 0,
            "includeDiagnostics": includeDiagnostics,
            "diagnosticsEditRevision": 1,
            "diagnosticsContentRevision": 1,
            "explicitDiagnosticsChoice": true,
            "notes": "",
            "textEditRevision": 1,
            "additionalAlternates": [],
        ]
        if let documentText {
            payload["documentSlot"] = [
                "text": documentText,
                "provenance": "selected-at-report-time",
                "displayName": "doc.md",
                "resources": [],
            ]
        }
        if let customDiagnostics {
            payload["customDiagnostics"] = customDiagnostics
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let url = spillDir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func makeFakeAppBundle(name: String = "FluxMarkdown.app") throws -> URL {
        let app = isolation.rootDirectory.appendingPathComponent(name)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return app
    }

    // MARK: - H23-01 (P1): Timed-out materials save must never overwrite newer save or recreate discarded draft

    @MainActor
    func testH23_01_TimedOutSpillWorkerNeverOverwritesNewerSaveOrRecreatedAfterDiscard() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h23-01-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h23-01")
        let draft = IncidentDraft(inc)
        let textA = "DRAFT_A_" + String(repeating: "A", count: 300)
        let textB = "DRAFT_B_" + String(repeating: "B", count: 300)

        let firstEntered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let firstDone = DispatchSemaphore(value: 0)
        defer { releaseFirst.signal() }
        let writeCountLock = NSLock()
        var writeAttempts = 0
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            let attempt = writeCountLock.withLock { () -> Int in
                writeAttempts += 1
                return writeAttempts
            }
            if attempt == 1 {
                firstEntered.signal()
                _ = releaseFirst.wait(timeout: .now() + 5.0)
                try data.write(to: url, options: .atomic)
                firstDone.signal()
                return
            }
            try data.write(to: url, options: .atomic)
        }
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .keepOpen }

        let win = FeedbackMaterialWindow(draft)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting(textA)
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 2.0), .success)
        // Wait for watchdog timeout to release the window cleanly.
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillSaveInFlightForTesting })
        XCTAssertFalse(win.isClosedForTesting)

        // Edit A -> B and close cleanly on the rotated queue.
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 2.0
        win.setSourceTextForTesting(textB)
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { win.isClosedForTesting && !win.isSpillSaveInFlightForTesting })

        // Now release the stalled first worker (writing A); it must NOT overwrite B or leave A behind!
        releaseFirst.signal()
        XCTAssertEqual(firstDone.wait(timeout: .now() + 3.0), .success)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        let reopened = FeedbackMaterialWindow(draft)
        openedWindows.append(reopened.window!)
        XCTAssertTrue(waitUntil { reopened.hasCompletedInitialSpillProbeForTesting && !reopened.isSpillRestoreInFlightForTesting })
        XCTAssertEqual(reopened.editorTextForTesting, textB, "H23-01: Reopening after late timed-out worker must recover B, not stale A")
        XCTAssertFalse(reopened.hasSpillConflictForTesting, "H23-01: Late timed-out worker's exclusive file must be cleaned up")

        // Repeat with explicit discard: stalled worker completing after Discard Edits must not recreate file!
        let inc2 = ErrorIncident(kind: .renderer, source: .app, stage: "h23-01-discard")
        let draft2 = IncidentDraft(inc2)
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08
        let dEntered = DispatchSemaphore(value: 0)
        let dRelease = DispatchSemaphore(value: 0)
        let dDone = DispatchSemaphore(value: 0)
        defer { dRelease.signal() }
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            dEntered.signal()
            _ = dRelease.wait(timeout: .now() + 5.0)
            try data.write(to: url, options: .atomic)
            dDone.signal()
        }
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .discardAndClose }
        let win2 = FeedbackMaterialWindow(draft2)
        openedWindows.append(win2.window!)
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting })
        win2.setSourceTextForTesting(textA)
        XCTAssertFalse(win2.windowShouldClose(win2.window!))
        XCTAssertEqual(dEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win2.isClosedForTesting })
        dRelease.signal()
        XCTAssertEqual(dDone.wait(timeout: .now() + 3.0), .success)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let remainingForInc2 = (try? FileManager.default.contentsOfDirectory(atPath: spillDir.path))?
            .filter { $0.hasPrefix(inc2.id.uuidString) } ?? []
        XCTAssertTrue(remainingForInc2.isEmpty, "H23-01: Discarded incident must not have stale file recreated; found \(remainingForInc2)")
    }

    // MARK: - H23-02 (P1): Keep Both preserves document edits & displaced alternates made while merge I/O runs

    @MainActor
    func testH23_02_KeepBothPreservesMidMergeDocumentEditsAndDisplacedAlternates() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h23-02-spills", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h23-02")
        let draft = IncidentDraft(inc)
        let diskOld = "DISK_OLD_" + String(repeating: "D", count: 220)
        _ = try writeSpillJSON(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: diskOld)

        // Simulate transient read failure on open so the window opens with `docA` AND protects
        // `diskOld` on disk, then restore readability to run Keep Both!
        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in throw CocoaError(.fileReadUnknown) }
        let docA = "DOC_A_INITIAL_" + String(repeating: "A", count: 160)
        draft.materialContext = FeedbackMaterialContext(document: docA, sample: "s", originalURL: nil, provenance: "captured", mode: "document")
        let win = FeedbackMaterialWindow(draft)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        win.setSourceTextForTesting(docA)

        // Prepare files B and C on disk to pick while Keep Both write is blocked.
        let fileB = isolation.rootDirectory.appendingPathComponent("docB.md")
        let fileC = isolation.rootDirectory.appendingPathComponent("docC.md")
        let textB = "DOC_B_" + String(repeating: "B", count: 180)
        let textC = "DOC_C_" + String(repeating: "C", count: 180)
        try textB.write(to: fileB, atomically: true, encoding: .utf8)
        try textC.write(to: fileC, atomically: true, encoding: .utf8)

        let mergeLock = NSLock()
        var mergeDidEnter = false
        let releaseMerge = DispatchSemaphore(value: 0)
        defer { releaseMerge.signal() }
        var firstMergeWrite = true
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            let shouldHold = mergeLock.withLock { () -> Bool in
                if firstMergeWrite {
                    firstMergeWrite = false
                    mergeDidEnter = true
                    return true
                }
                return false
            }
            if shouldHold {
                _ = releaseMerge.wait(timeout: .now() + 5.0)
            }
            try data.write(to: url, options: .atomic)
        }
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }

        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { mergeLock.withLock { mergeDidEnter } })

        // While Keep Both combined write is running: edit A -> A', then choose B, then choose C!
        let editedAPrime = "DOC_A_PRIME_EDITED_" + String(repeating: "P", count: 180)
        win.setSourceTextForTesting(editedAPrime)
        win.applyChosenDocument(fileB)
        win.applyChosenDocument(fileC)
        XCTAssertEqual(win.documentTextForTesting, textC)
        XCTAssertEqual(win.previousDocumentTextForTesting, textB)

        // Now release Keep Both merge write.
        releaseMerge.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isSpillSaveInFlightForTesting })

        // Verify A', B, C, AND diskOld all remain reachable via Switch Saved Draft AND survive close & reopen!
        var seenTexts: Set<String> = []
        func collectVisible(_ w: FeedbackMaterialWindow) {
            if let d = w.documentTextForTesting { seenTexts.insert(d) }
            if let p = w.previousDocumentTextForTesting { seenTexts.insert(p) }
            seenTexts.insert(w.sampleTextForTesting)
        }
        collectVisible(win)
        for _ in 0..<(win.allRetainedAlternatesForTesting.count + 1) {
            win.switchToAlternateSnapshotForTesting()
            collectVisible(win)
        }
        XCTAssertTrue(seenTexts.contains(editedAPrime), "H23-02: Edited A' displaced during Keep Both must survive adoption")
        XCTAssertTrue(seenTexts.contains(textB))
        XCTAssertTrue(seenTexts.contains(textC))
        XCTAssertTrue(seenTexts.contains(diskOld))

        // Close and reopen -> verify A' and diskOld are persisted to disk!
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { win.isClosedForTesting && !win.isSpillSaveInFlightForTesting })
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        let reopened = FeedbackMaterialWindow(draft)
        openedWindows.append(reopened.window!)
        XCTAssertTrue(waitUntil { reopened.hasCompletedInitialSpillProbeForTesting })
        var reopenedTexts: Set<String> = []
        func collectReopened(_ w: FeedbackMaterialWindow) {
            if let d = w.documentTextForTesting { reopenedTexts.insert(d) }
            if let p = w.previousDocumentTextForTesting { reopenedTexts.insert(p) }
            reopenedTexts.insert(w.sampleTextForTesting)
        }
        collectReopened(reopened)
        for _ in 0..<(reopened.allRetainedAlternatesForTesting.count + 1) {
            reopened.switchToAlternateSnapshotForTesting()
            collectReopened(reopened)
        }
        XCTAssertTrue(reopenedTexts.contains(editedAPrime), "H23-02: Edited A' must survive close and reopen")
        XCTAssertTrue(reopenedTexts.contains(diskOld))
    }

    // MARK: - H23-03 (P1): Restoring one of several large drafts keeps its backing file intact on Discard Edits

    @MainActor
    func testH23_03_RestoringOneOfMultipleOversizedDraftsPreservesItsBackingOnDiscardEdits() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h23-03-spills", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h23-03")
        let draft = IncidentDraft(inc)
        let versionA = "OVERSIZED_VERSION_A_" + String(repeating: "A", count: 300)
        let versionB = "OVERSIZED_VERSION_B_" + String(repeating: "B", count: 240)
        let fileA = try writeSpillJSON(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: versionA)
        let fileB = try writeSpillJSON(in: spillDir, filename: "\(inc.id.uuidString).new-draft.json", sampleText: versionB)

        let win = FeedbackMaterialWindow(draft)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasSpillConflictForTesting })

        // Resolve Drafts -> Use Restored Copy -> pick oversized version A!
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = { _, choices in
            choices.firstIndex(where: { $0.sampleText == versionA })
        }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && win.editorTextForTesting == versionA })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path), "H23-03: Representative backing file for oversized A must survive selection")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path), "H23-03: Unchosen version B must stay protected on disk")

        // Edit A -> fail save on close -> Discard Edits -> BOTH A and B must remain recoverable!
        win.setSourceTextForTesting("UNSAVED_EDIT_" + String(repeating: "E", count: 300))
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .discardAndClose }
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { win.isClosedForTesting && !win.isSpillSaveInFlightForTesting })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path), "H23-03: Discarding unsaved edit must keep previously saved oversized A")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path), "H23-03: Discarding unsaved edit must keep unchosen B")
        let rawA = String(decoding: try Data(contentsOf: fileA), as: UTF8.self)
        let rawB = String(decoding: try Data(contentsOf: fileB), as: UTF8.self)
        XCTAssertTrue(rawA.contains(versionA))
        XCTAssertTrue(rawB.contains(versionB))
    }

    // MARK: - H23-04 (P1): Replaced ZIP destination after queue release cannot count as saved copy at quit

    @MainActor
    func testH23_04_ReplacedZIPDestinationAfterQueueReleaseNeverCountsAsRescuedCopy() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h23-04-spills", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h23-04")
        let draft = IncidentDraft(inc)
        let sharedText = "SHARED_PAYLOAD_" + String(repeating: "X", count: 350)
        draft.includeDiagnostics = false
        draft.materialContext = FeedbackMaterialContext(document: sharedText, sample: sharedText, originalURL: nil, provenance: "captured", mode: "sample")

        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setIncludeDiagnosticsForTesting(false)
        win.setSourceTextForTesting(sharedText)

        // Write ZIP A, then replace the destination path with unrelated bytes B RIGHT AFTER
        // DestinationPublicationQueue releases and BEFORE main delivery runs!
        let zipDest = isolation.rootDirectory.appendingPathComponent("h23-04.zip")
        let pkg = try FeedbackReproduction.prepare(source: sharedText, mode: "sample", diagnostics: "", incident: inc.id)
        let fakeZIPBytesA = Data("PK\u{03}\u{04}GENUINE_ARCHIVE_A".utf8)
        let fakeReplacementB = Data("UNRELATED_FILE_B_BYTES".utf8)
        win.zipWriterWithDigestForTesting = { _, dest, _, beforeCommit in
            XCTAssertTrue(beforeCommit())
            try fakeZIPBytesA.write(to: dest, options: .atomic)
            return FeedbackAttachmentClient.digest(fakeZIPBytesA)
        }
        win.afterZIPPublicationReleaseForTesting = { dest in
            try? fakeReplacementB.write(to: dest, options: .atomic)
        }

        var zipResult: Result<URL, Error>?
        win.writePackageAsync(to: zipDest, package: pkg) { zipResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { zipResult != nil })

        // Now force spill failure at quit: because B replaced A, quit MUST NOT skip spill persistence!
        var spillAttempted = false
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in
            spillAttempted = true
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchID)
        var quitOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 3.0) { quitOK = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { quitOK != nil })
        XCTAssertTrue(spillAttempted, "H23-04: Replaced ZIP at destination must NOT bypass quit spill persistence")
        XCTAssertEqual(quitOK, false, "H23-04: Failing spill after replaced ZIP must surface quit failure")
    }

    // MARK: - H23-05 (P1): Save Oldest Draft preserves sole alternate diagnostic edit when parent diagnostics cleared

    @MainActor
    func testH23_05_SaveOldestDraftWithClearedIncludedParentDiagnosticsPreservesAlternateDiagnosticEdit() throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        // Create oldest draft with included diagnostics cleared to empty string ("") and an
        // alternate saved draft containing a unique edited diagnostic string.
        store.notes = "Oldest draft notes"
        store.includeDiagnostics = true
        store.diagnostics = ""
        let oldestID = store.trackingIncident.id

        let spillDir = isolation.rootDirectory.appendingPathComponent("h23-05-spills", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        _ = try writeSpillJSON(
            in: spillDir,
            filename: "\(oldestID.uuidString).json",
            sampleText: "sample body",
            includeDiagnostics: true,
            customDiagnostics: "UNIQUE_ALTERNATE_DIAGNOSTIC_EDIT_H23_05"
        )
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(oldestID)

        // Push oldest into archive and fill all 10 archive slots so starting a new report triggers Save Oldest Draft.
        for i in 0..<GeneralFeedbackDraftStore.maxPreviousDraftCount {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "Draft \(i)"
        }
        XCTAssertEqual(store.oldestEvictableDraftIfStartingNewReport?.id, oldestID)

        let exportDest = isolation.rootDirectory.appendingPathComponent("oldest-export.md")
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportDest }
        store.archivedDraftWriterForTesting = { body, dest in
            try body.write(to: dest, atomically: true, encoding: .utf8)
        }

        var evicted: Bool?
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { evicted = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { evicted != nil })
        XCTAssertEqual(evicted, false, "H23-05: Alternate diagnostic edit with empty included parent must prevent eviction")
        XCTAssertEqual(
            store.statusKey,
            "Saved text-only copy of the oldest draft. Alternate diagnostic edits were retained until you review or explicitly discard the draft."
        )
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == oldestID }), "H23-05: Oldest draft must remain in archive")
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillDir.appendingPathComponent("\(oldestID.uuidString).json").path))
    }

    // MARK: - H23-06 (P2): Renderer recovery preserves PDF-deferred newest disk revision & Source mode

    func testH23_06_WebContentTerminationPreservesPDFDeferredDiskRevisionAndSourceMode() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h23-06.md")
        try "# Version A\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = makeTestWindow()
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Version A\n", fileURL: docURL, appearanceMode: .light, resolvedTheme: "light")

        // Start PDF export and hold `pdfPrepareEvaluatorForTesting`.
        var settlePrepare: ((Result<Any, Error>) -> Void)?
        coord.pdfPrepareEvaluatorForTesting = { cb in settlePrepare = cb }
        let pdfOut = isolation.rootDirectory.appendingPathComponent("h23-06.pdf")
        coord.pdfSavePanelProviderForTesting = { _, fontSize, cb in cb(pdfOut, fontSize) }
        coord.handleExportPDF()
        XCTAssertTrue(waitUntil { settlePrepare != nil })

        // While PDF capture owns WebView, inject disk read of Version B AND a queued Source mode switch!
        try "# Version B\n".write(to: docURL, atomically: true, encoding: .utf8)
        var reloadOutcomes: [Bool?] = []
        coord.triggerReloadFromDiskForTesting(url: docURL, force: true) { reloadOutcomes.append($0) }
        XCTAssertTrue(waitUntil { coord.hasDeferredRenderAfterPDFExportForTesting })
        coord.render(
            webView: webView,
            content: "# Version B\n",
            fileURL: docURL,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )

        // Deliver WebContent termination BEFORE held PDF prepare finishes!
        coord.webViewWebContentProcessDidTerminate(webView)
        // Settle held prepare with failure -> releases PDF capture ownership.
        settlePrepare?(.failure(NSError(domain: "WKErrorDomain", code: 1)))

        // Simulate next renderer handshake and observe the sole recovered render payload!
        var renderedScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            renderedScripts.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()
        XCTAssertTrue(waitUntil { !renderedScripts.isEmpty && !reloadOutcomes.isEmpty })

        XCTAssertEqual(renderedScripts.count, 1, "H23-06: Exactly one recovered render must run")
        XCTAssertTrue(renderedScripts[0].contains("window.renderSource"), "H23-06: Queued Source mode must be preserved across recovery")
        XCTAssertTrue(renderedScripts[0].contains("Version B"), "H23-06: Newest disk revision B must win over stale lastRenderedContent A")
        XCTAssertEqual(reloadOutcomes.count, 1)
        XCTAssertEqual(reloadOutcomes.first ?? nil, true, "H23-06: Reload callback must complete once with true")
    }

    // MARK: - H23-07 (P2): Failed reload clears deferred PDF save panel

    func testH23_07_FailedDiskReadRetiresPendingDeferredPDFExport() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h23-07.md")
        try "# Initial\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = makeTestWindow()
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Initial\n", fileURL: docURL, appearanceMode: .light, resolvedTheme: "light")

        var panelCalls = 0
        coord.pdfSavePanelProviderForTesting = { _, _, cb in
            panelCalls += 1
            cb(nil, 14)
        }

        // Hold a disk read, request PDF export while reading, then fail the disk read definitively!
        let readEntered = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        coord.fileReadProviderForTesting = { _ in
            readEntered.signal()
            _ = releaseRead.wait(timeout: .now() + 5.0)
            throw CocoaError(.fileReadNoPermission)
        }
        var readOutcome: Bool?
        coord.triggerReloadFromDiskForTesting(url: docURL, force: true) { readOutcome = $0 }
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)

        coord.handleExportPDF()
        XCTAssertTrue(coord.hasPendingDeferredPDFExportForTesting)

        releaseRead.signal()
        XCTAssertTrue(waitUntil { readOutcome == false })
        XCTAssertFalse(coord.hasPendingDeferredPDFExportForTesting, "H23-07: Definitive disk read error must clear deferred PDF export")

        // A later independent render (e.g. switching to Source) must NOT unexpectedly open the old save panel!
        coord.fileReadProviderForTesting = nil
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.render(
            webView: webView,
            content: "# Initial\n",
            fileURL: docURL,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil { !coord.isRenderingPositionContentForTesting })
        XCTAssertEqual(panelCalls, 0, "H23-07: Later independent render must never trigger retired deferred PDF save panel")

        // Control: when a held disk read SUCCEEDS, the deferred PDF save panel opens once!
        let okEntered = DispatchSemaphore(value: 0)
        let releaseOK = DispatchSemaphore(value: 0)
        defer { releaseOK.signal() }
        coord.fileReadProviderForTesting = { _ in
            okEntered.signal()
            _ = releaseOK.wait(timeout: .now() + 5.0)
            return ("# Updated\n", nil, false, false, nil)
        }
        var okOutcome: Bool?
        coord.triggerReloadFromDiskForTesting(url: docURL, force: true) { okOutcome = $0 }
        XCTAssertEqual(okEntered.wait(timeout: .now() + 2.0), .success)
        coord.handleExportPDF()
        XCTAssertTrue(coord.hasPendingDeferredPDFExportForTesting)
        releaseOK.signal()
        XCTAssertTrue(waitUntil { okOutcome == true && panelCalls == 1 })
        XCTAssertEqual(panelCalls, 1)
    }

    // MARK: - H23-08 (P2): Position notification waits until DOM is mounted after first-render timeout

    func testH23_08_ExplicitPositionWaitsUntilDocumentDOMCommitsAfterFirstRenderTimeout() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h23-08.md")
        try "# Intro\n\n## Target Heading\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = makeTestWindow()
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.isWebViewLoaded = true
        coord.renderTimeoutForTesting = 0.08

        // Stall first render so analysis/render times out with NO DOM mounted!
        coord.renderJavaScriptEvaluatorForTesting = { _, _ in
            // Intentionally never settle so render timeout fires.
        }
        coord.render(
            webView: webView,
            content: "# Intro\n\n## Target Heading\n",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { !coord.isRenderingPositionContentForTesting })

        var navCalls: [DocumentPosition] = []
        coord.positionNavigatorForTesting = { pos, cb in
            navCalls.append(pos)
            cb(.success(coord.isDOMMountedForCurrentURLForTesting))
        }

        // Deliver explicit position notification after timeout (empty DOM): MUST NOT navigate early!
        DocumentPositionStore.shared.set(.anchor("target-heading"), for: docURL)
        NotificationCenter.default.post(name: DocumentPositionStore.notification, object: docURL)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(navCalls.isEmpty, "H23-08: Position request must wait while no document DOM is mounted")
        XCTAssertNotNil(DocumentPositionStore.shared.peek(for: docURL, allowBlockingResolve: false), "H23-08: Pending position must remain queued until commit")

        // Now let preview reload succeed -> navigates ONCE to the intended heading!
        coord.renderTimeoutForTesting = 5.0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.render(
            webView: webView,
            content: "# Intro\n\n## Target Heading\n",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil { navCalls.count == 1 })
        XCTAssertEqual(navCalls, [.anchor("target-heading")])
    }

    // MARK: - H23-09 (P2): Switching System Default <-> explicit language preserves SwiftUI representable identity

    @MainActor
    func testH23_09_InterfaceLayoutDirectionPreservesRepresentableIdentityAcrossLanguageBoundary() {
        final class HostCounter {
            var makeCount = 0
            var dismantleCount = 0
            var observedDirections: [LayoutDirection] = []
        }

        struct CountingRepresentable: NSViewRepresentable {
            let counter: HostCounter
            @Environment(\.layoutDirection) private var direction

            func makeNSView(context: Context) -> NSView {
                counter.makeCount += 1
                counter.observedDirections.append(direction)
                return NSView()
            }

            func updateNSView(_ nsView: NSView, context: Context) {
                counter.observedDirections.append(direction)
            }

            static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
                // Track dismantle through view wrapper reference if needed; verified via makeCount too.
            }
        }

        final class DismantleTrackerView: NSView {
            let onDismantle: () -> Void
            init(onDismantle: @escaping () -> Void) {
                self.onDismantle = onDismantle
                super.init(frame: .zero)
            }
            required init?(coder: NSCoder) { fatalError() }
        }

        struct TrackedRepresentable: NSViewRepresentable {
            let counter: HostCounter
            @Environment(\.layoutDirection) private var direction

            func makeNSView(context: Context) -> DismantleTrackerView {
                counter.makeCount += 1
                counter.observedDirections.append(direction)
                return DismantleTrackerView { counter.dismantleCount += 1 }
            }

            func updateNSView(_ nsView: DismantleTrackerView, context: Context) {
                counter.observedDirections.append(direction)
            }

            static func dismantleNSView(_ nsView: DismantleTrackerView, coordinator: ()) {
                nsView.onDismantle()
            }
        }

        final class Model: ObservableObject {
            @Published var language: String = "system"
        }

        struct Container: View {
            @ObservedObject var model: Model
            let counter: HostCounter

            var body: some View {
                TrackedRepresentable(counter: counter)
                    .interfaceLayoutDirection(for: model.language)
            }
        }

        let counter = HostCounter()
        let model = Model()
        let hosting = NSHostingView(rootView: Container(model: model, counter: counter))
        let win = makeTestWindow()
        win.contentView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        for nextLang in ["en", "ar", "system", "en"] {
            model.language = nextLang
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        XCTAssertEqual(counter.makeCount, 1, "H23-09: Crossing system <-> explicit language boundary must NEVER recreate representable")
        XCTAssertEqual(counter.dismantleCount, 0, "H23-09: Crossing system <-> explicit language boundary must NEVER dismantle representable")
        XCTAssertTrue(counter.observedDirections.contains(.rightToLeft), "H23-09: Arabic override must apply RTL direction")
        XCTAssertTrue(counter.observedDirections.contains(.leftToRight), "H23-09: English override must apply LTR direction")
    }

    // MARK: - H23-10 (P2): Settings change during telemetry confirming read triggers coalesced reread

    @MainActor
    func testH23_10_TelemetrySettingChangeDuringConfirmingReadTriggersCoalescedReread() async {
        var backendEnabled = true
        var readCallCount = 0
        var heldReadCompletion: ((UsageTelemetry.AvailabilityState) -> Void)?

        let controller = UsageTelemetrySettingController(
            readAvailability: { completion in
                readCallCount += 1
                let snapshot = backendEnabled
                let state: UsageTelemetry.AvailabilityState = snapshot
                    ? .enabled(installationID: "test-install", disclosed: true)
                    : .disabled
                if readCallCount == 1 {
                    // Hold confirming read after it observed `false`!
                    heldReadCompletion = { _ in completion(state) }
                } else {
                    completion(state)
                }
            },
            writeEnabled: { newValue, completion in
                backendEnabled = newValue
                completion(true)
            },
            presentFailure: { _, _ in }
        )

        // Toggle Off: write succeeds -> starts confirming read #1 observing `false`.
        controller.applyEnabled(false)
        let read1Started = await waitUntilAsync { heldReadCompletion != nil }
        XCTAssertTrue(read1Started)
        XCTAssertTrue(controller.isUpdating)

        // While confirming read #1 is still in flight, external change flips backend to `true` and triggers refresh!
        backendEnabled = true
        controller.refreshAvailability()
        controller.refreshAvailability() // duplicate notifications coalesce into one reread!

        // Release stale read #1 (`false`) -> controller must coalesce ONE fresh read observing `true`!
        heldReadCompletion?(.disabled)
        let settled = await waitUntilAsync { !controller.isUpdating }
        XCTAssertTrue(settled)
        XCTAssertEqual(readCallCount, 2, "H23-10: Concurrent refresh during confirming read must trigger exactly one coalesced reread")
        XCTAssertEqual(
            controller.loadState,
            UsageTelemetrySetting.LoadState.resolved(.enabled(installationID: "test-install", disclosed: true)),
            "H23-10: Final displayed switch must reflect the second value (On)"
        )
    }

    // MARK: - H23-11 (P2): CLI deadline covers a blocking terminal write

    func testH23_11_CLITerminalWriteDeadlineCoversBlockingWriteWithoutMutatingFDFlags() {
        let blockSem = DispatchSemaphore(value: 0)
        defer { blockSem.signal() }
        var pollCalls = 0
        var writeCalls = 0
        CLITerminalIO.pollReadinessForTesting = { _, _ in
            pollCalls += 1
            return Int32(POLLOUT)
        }
        CLITerminalIO.writeChunkForTesting = { _, _, _ in
            writeCalls += 1
            _ = blockSem.wait(timeout: .now() + 5.0)
            return -1
        }

        let start = Date()
        let ok = CLITerminalIO.writeBounded(Data("{\"state\":1}\n".utf8), to: STDOUT_FILENO, budgetSeconds: 0.1)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(ok, "H23-11: Blocking write after POLLOUT must return false on deadline")
        XCTAssertLessThan(elapsed, 0.8, "H23-11: Blocking write must terminate within monotonic deadline")
        XCTAssertEqual(pollCalls, 1)
        XCTAssertEqual(writeCalls, 1)

        // Also cover mandatory `--register-only` acknowledgment path.
        let ackStart = Date()
        let ackOK = CLITerminalIO.emitRegisterOnlyAcknowledgment(token: "tok-h23-11", to: STDOUT_FILENO, budgetSeconds: 0.1)
        XCTAssertFalse(ackOK)
        XCTAssertLessThan(Date().timeIntervalSince(ackStart), 0.8)
    }

    // MARK: - H23-12 (P2): Repair & self-test fail nonzero when mandatory stdout is lost

    func testH23_12_MandatoryStdoutLossReturnsNonzeroAndExplainsOnStderr() throws {
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            for fd in stdoutPipe + stderrPipe where fd >= 0 { Darwin.close(fd) }
        }
        // Close stdout reader so stdout write fails with EPIPE!
        Darwin.close(stdoutPipe[0])
        stdoutPipe[0] = -1

        let repairExit = CLITerminalIO.deliverMandatoryStdoutResult(
            operationExitCode: 0,
            stdout: Data("editor_verification=preserved\n".utf8),
            stderr: nil,
            stdoutDeliveryFailureNotice: "Quick Look repair completed, but its stdout result could not be written.",
            stdoutFD: stdoutPipe[1],
            stderrFD: stderrPipe[1],
            budgetSeconds: 0.3
        )
        XCTAssertEqual(repairExit, 1, "H23-12: Lost mandatory stdout on repair must exit nonzero")

        let selfTestExit = CLITerminalIO.deliverMandatoryStdoutResult(
            operationExitCode: 0,
            stdout: Data("quicklook_preview=rendered\n".utf8),
            stderr: nil,
            stdoutDeliveryFailureNotice: "Quick Look self-test finished, but its stdout result could not be written.",
            stdoutFD: stdoutPipe[1],
            stderrFD: stderrPipe[1],
            budgetSeconds: 0.3
        )
        XCTAssertEqual(selfTestExit, 1, "H23-12: Lost mandatory stdout on self-test must exit nonzero")

        Darwin.close(stderrPipe[1])
        stderrPipe[1] = -1
        var errBytes = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            let n = Darwin.read(stderrPipe[0], &buf, buf.count)
            if n > 0 { errBytes.append(contentsOf: buf[0..<n]) } else { break }
        }
        let errText = String(decoding: errBytes, as: UTF8.self)
        XCTAssertTrue(errText.contains("Quick Look repair completed"))
        XCTAssertTrue(errText.contains("Quick Look self-test finished"))

        // Also verify blocked stdout worker never reports `stdoutOK == true`!
        let holdSem = DispatchSemaphore(value: 0)
        defer { holdSem.signal() }
        CLITerminalIO.pollReadinessForTesting = { _, _ in Int32(POLLOUT) }
        CLITerminalIO.writeChunkForTesting = { _, _, _ in
            _ = holdSem.wait(timeout: .now() + 5.0)
            return -1
        }
        let timedIO = CLITerminalIO.writeOutputs(
            stdout: Data("editor_verification=preserved\n".utf8),
            stderr: nil,
            budgetSeconds: 0.08
        )
        XCTAssertFalse(timedIO.stdoutOK, "H23-12: Unfinished stdout worker must report stdoutOK == false")
        XCTAssertTrue(timedIO.stderrOK)
    }

    // MARK: - H23-13 (P2): Limited TSV export with closed stderr carries completeness warning & nonzero delivery failure

    func testH23_13_LimitedTSVExportWithClosedStderrCarriesCompletenessAndSignalsDeliveryFailure() throws {
        let inURL = isolation.rootDirectory.appendingPathComponent("h23-13.tsv")
        let outURL = isolation.rootDirectory.appendingPathComponent("h23-13.pdf")
        try "a\tb\n1\t2\n".write(to: inURL, atomically: true, encoding: .utf8)

        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            for fd in stdoutPipe + stderrPipe where fd >= 0 { Darwin.close(fd) }
        }
        // Close stderr reader while draining stdout!
        Darwin.close(stderrPipe[0])
        stderrPipe[0] = -1

        var stdoutData = Data()
        let outDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(stdoutPipe[0], &buf, buf.count)
                if n > 0 { stdoutData.append(contentsOf: buf[0..<n]) } else { break }
            }
            outDone.signal()
        }

        var observedExit: Int32?
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { observedExit = $0 })
        exporter.terminalStdoutFDForTesting = stdoutPipe[1]
        exporter.terminalStderrFDForTesting = stderrPipe[1]
        exporter.terminalOutputGraceSecondsForTesting = 0.25
        exporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvTruncated": true],
            evaluationError: nil,
            byteTruncated: true,
            languagePreference: "en"
        )
        exporter.finishSuccessForTesting(message: "✅ PDF exported to: \(outURL.path)\n")
        Darwin.close(stdoutPipe[1])
        stdoutPipe[1] = -1
        XCTAssertEqual(outDone.wait(timeout: .now() + 2.0), .success)

        let outText = String(decoding: stdoutData, as: UTF8.self)
        XCTAssertTrue(outText.contains("limited preview"), "H23-13: Stdout must carry the limited-preview completeness warning")
        XCTAssertEqual(observedExit, 74, "H23-13: Lost mandatory stderr completeness warning must exit with EX_IOERR (74)")

        // Control: unlimited TSV export with closed stderr stays exit 0 and ordinary stdout!
        var okStdoutPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&okStdoutPipe), 0)
        defer { for fd in okStdoutPipe where fd >= 0 { Darwin.close(fd) } }
        var okOutData = Data()
        let okDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(okStdoutPipe[0], &buf, buf.count)
                if n > 0 { okOutData.append(contentsOf: buf[0..<n]) } else { break }
            }
            okDone.signal()
        }
        var okExit: Int32?
        let okExporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { okExit = $0 })
        okExporter.terminalStdoutFDForTesting = okStdoutPipe[1]
        okExporter.terminalStderrFDForTesting = stderrPipe[1]
        okExporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvTruncated": false, "tsvLimited": false],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        okExporter.finishSuccessForTesting(message: "✅ PDF exported to: \(outURL.path)\n")
        Darwin.close(okStdoutPipe[1])
        okStdoutPipe[1] = -1
        XCTAssertEqual(okDone.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(okExit, 0)
        XCTAssertFalse(String(decoding: okOutData, as: UTF8.self).contains("limited preview"))
    }

    // MARK: - H23-14 (P2): Late editor failure immediately rolls back Quick Look ordering while preserving concurrent edits

    func testH23_14_LateEditorFailureRollsBackQuickLookOrderingAndPreservesInterveningEdits() throws {
        let app = try makeFakeAppBundle(name: "H23_14.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let ledger1 = isolation.rootDirectory.appendingPathComponent("h23-14-ledger1.json")
        let ok = RegistrationCommandResult(status: 0, output: "")
        let enabledLine = "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"

        var currentOrder: [String] = ["com.other.Preview"]
        var currentFlag: Bool = false
        var liveRoles = QuickLookRegistration.EditorRoleHandlers(all: "com.example.EditorA", viewer: "com.example.EditorA", editor: "com.example.EditorA")

        let res1 = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { ["public.markdown": "com.example.EditorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? liveRoles.all : nil },
            orderSnapshotProvider: { .init(displayOrder: .valid(currentOrder), userHasOrdered: .valid(currentFlag)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledLine)
                }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if args.contains("displayOrder"), let idx = args.firstIndex(of: "-array") {
                        currentOrder = Array(args[(idx + 1)...])
                    } else if args.contains("userHasOrdered") {
                        currentFlag = (args.last == "true")
                    }
                    return ok
                }
                if exec == "/usr/bin/qlmanage" {
                    // Late LaunchServices takeover during cache reset!
                    liveRoles = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                    return ok
                }
                return ok
            },
            roleHandlersProvider: { $0 == "public.markdown" ? liveRoles : .init(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { _, _, _ in -50 },
            ledgerURL: ledger1
        )
        XCTAssertFalse(res1.succeeded)
        XCTAssertEqual(currentOrder, ["com.other.Preview"], "H23-14: Late editor failure must immediately roll back displayOrder")
        XCTAssertEqual(currentFlag, false, "H23-14: Late editor failure must immediately roll back userHasOrdered")
        let json1 = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: ledger1)) as? [String: Any])
        XCTAssertEqual(QuickLookRegistration.strictBool(json1["wroteDisplayOrder"]), false)
        XCTAssertEqual(QuickLookRegistration.strictBool(json1["wroteUserHasOrdered"]), false)
        XCTAssertEqual(QuickLookRegistration.strictBool(json1["editorsRestored"]), false)

        // Repeat with concurrent independent user order change before late rollback: preserve user's change!
        let ledger2 = isolation.rootDirectory.appendingPathComponent("h23-14-ledger2.json")
        currentOrder = ["com.other.Preview"]
        currentFlag = false
        liveRoles = .init(all: "com.example.EditorA", viewer: "com.example.EditorA", editor: "com.example.EditorA")
        let res2 = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { ["public.markdown": "com.example.EditorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? liveRoles.all : nil },
            orderSnapshotProvider: { .init(displayOrder: .valid(currentOrder), userHasOrdered: .valid(currentFlag)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledLine)
                }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if args.contains("displayOrder"), let idx = args.firstIndex(of: "-array") {
                        currentOrder = Array(args[(idx + 1)...])
                    } else if args.contains("userHasOrdered") {
                        currentFlag = (args.last == "true")
                    }
                    return ok
                }
                if exec == "/usr/bin/qlmanage" {
                    // User concurrently reordered displayOrder AND LaunchServices took over editor!
                    currentOrder = ["com.user.CustomFirst", "com.other.Preview"]
                    liveRoles = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                    return ok
                }
                return ok
            },
            roleHandlersProvider: { $0 == "public.markdown" ? liveRoles : .init(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { _, _, _ in -50 },
            ledgerURL: ledger2
        )
        XCTAssertFalse(res2.succeeded)
        XCTAssertEqual(currentOrder, ["com.user.CustomFirst", "com.other.Preview"], "H23-14: Concurrent user order change must be preserved")
    }

    // MARK: - H23-15 (P2): Repairing one late UTI keeps frozen verification targets for all other UTIs

    func testH23_15_LateRepairForOneUTIPreservesFrozenTargetsForOtherUTIs() throws {
        let app = try makeFakeAppBundle(name: "H23_15.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let enabledLine = "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        let ok = RegistrationCommandResult(status: 0, output: "")

        // Scenario 1: Both UTIs restored -> must verify `.preserved` (not false `.thirdPartyChanged`)!
        let ledger1 = isolation.rootDirectory.appendingPathComponent("h23-15-ok.json")
        var roles1: [String: QuickLookRegistration.EditorRoleHandlers] = [
            "public.markdown": .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown"),
            "net.ia.markdown": .init(all: "com.example.EditorB", viewer: "com.example.EditorB", editor: "com.example.EditorB"),
        ]
        var order1: [String] = []
        var flag1 = true
        let res1 = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: ["public.markdown": "com.example.EditorA", "net.ia.markdown": "com.example.EditorB"],
            captureEditors: { ["public.markdown": "com.xykong.Markdown", "net.ia.markdown": "com.example.EditorB"] },
            currentEditorProvider: { roles1[$0]?.all },
            orderSnapshotProvider: { .init(displayOrder: .valid(order1), userHasOrdered: .valid(flag1)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return RegistrationCommandResult(status: 0, output: enabledLine) }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if let idx = args.firstIndex(of: "-array") { order1 = Array(args[(idx + 1)...]) }
                    if args.contains("userHasOrdered") { flag1 = (args.last == "true") }
                    return ok
                }
                if exec == "/usr/bin/qlmanage" {
                    // Only net.ia.markdown flips back to FluxMarkdown!
                    roles1["net.ia.markdown"] = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                }
                return ok
            },
            roleHandlersProvider: { roles1[$0] ?? .init(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { uti, role, handler in
                var cur = roles1[uti] ?? .init(all: nil, viewer: nil, editor: nil)
                if role == .all { cur = .init(all: handler, viewer: handler, editor: handler) }
                else if role == .viewer { cur.viewer = handler }
                else if role == .editor { cur.editor = handler }
                roles1[uti] = cur
                return noErr
            },
            ledgerURL: ledger1
        )
        XCTAssertTrue(res1.succeeded)
        XCTAssertEqual(res1.editorVerificationStatus, .preserved, "H23-15: Late repair on net.ia.markdown must NOT reset expected target for public.markdown")

        // Scenario 2: public.markdown reverts back to FluxMarkdown between late probe and final readback -> MUST fail with active ledger!
        let ledger2 = isolation.rootDirectory.appendingPathComponent("h23-15-revert.json")
        var roles2: [String: QuickLookRegistration.EditorRoleHandlers] = [
            "public.markdown": .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown"),
            "net.ia.markdown": .init(all: "com.example.EditorB", viewer: "com.example.EditorB", editor: "com.example.EditorB"),
        ]
        var order2: [String] = []
        var flag2 = true
        let res2 = QuickLookRegistration.repair(
            appURL: app,
            explicitEditors: ["public.markdown": "com.example.EditorA", "net.ia.markdown": "com.example.EditorB"],
            captureEditors: { ["public.markdown": "com.xykong.Markdown", "net.ia.markdown": "com.example.EditorB"] },
            currentEditorProvider: { roles2[$0]?.all },
            orderSnapshotProvider: { .init(displayOrder: .valid(order2), userHasOrdered: .valid(flag2)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return RegistrationCommandResult(status: 0, output: enabledLine) }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if let idx = args.firstIndex(of: "-array") { order2 = Array(args[(idx + 1)...]) }
                    if args.contains("userHasOrdered") { flag2 = (args.last == "true") }
                    return ok
                }
                if exec == "/usr/bin/qlmanage" {
                    roles2["net.ia.markdown"] = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                }
                return ok
            },
            roleHandlersProvider: { roles2[$0] ?? .init(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { uti, role, handler in
                var cur = roles2[uti] ?? .init(all: nil, viewer: nil, editor: nil)
                if role == .all { cur = .init(all: handler, viewer: handler, editor: handler) }
                else if role == .viewer { cur.viewer = handler }
                else if role == .editor { cur.editor = handler }
                roles2[uti] = cur
                if uti == "net.ia.markdown" && handler == "com.example.EditorB" {
                    // Right as late net.ia.markdown repair runs, public.markdown reverts to self!
                    roles2["public.markdown"] = .init(all: "com.xykong.Markdown", viewer: "com.xykong.Markdown", editor: "com.xykong.Markdown")
                }
                return noErr
            },
            ledgerURL: ledger2
        )
        XCTAssertFalse(res2.succeeded, "H23-15: Reverted self handler on public.markdown must fail verification")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger2.path), "H23-15: Active ledger must be kept on remaining self takeover")
    }

    // MARK: - H23-16 (P2): Oversized Quick Look ledger is rejected before publish and never wedges subsequent recovery

    func testH23_16_OversizedQuickLookLedgerIsPreflightedAndNeverBlocksLaterRepairs() throws {
        let app = try makeFakeAppBundle(name: "H23_16.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h23-16-ledger.json")
        let enabledLine = "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        let ok = RegistrationCommandResult(status: 0, output: "")

        // ~150 KiB saved displayOrder -> doubling into priorOrder + targetOrder exceeds 256 KiB!
        let hugeOrder = (0..<1500).map { String(format: "com.example.very.long.quicklook.provider.%04d.%@", $0, String(repeating: "x", count: 60)) }
        var defaultsWriteCalls = 0

        let resHuge = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: { .init(displayOrder: .valid(hugeOrder), userHasOrdered: .valid(false)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return RegistrationCommandResult(status: 0, output: enabledLine) }
                if exec == "/usr/bin/defaults" && args.first == "write" { defaultsWriteCalls += 1 }
                return ok
            },
            ledgerURL: ledgerURL
        )
        XCTAssertFalse(resHuge.succeeded)
        XCTAssertTrue(resHuge.errors.contains("preview-order-ledger-failed"), "H23-16: Preflight must fail closed before mutating order")
        XCTAssertEqual(defaultsWriteCalls, 0, "H23-16: Oversized ledger preflight must not mutate defaults")
        // Either ledger was cleanly retired (no system changes) OR remains readable <= maxLedgerBytes!
        if FileManager.default.fileExists(atPath: ledgerURL.path) {
            if case .data(let bytes) = QuickLookRegistration.readBoundedLedgerFile(at: ledgerURL) {
                XCTAssertLessThanOrEqual(bytes.count, QuickLookRegistration.maxLedgerBytes)
            } else {
                XCTFail("H23-16: On-disk ledger must never be left unreadable/oversized")
            }
        }

        // A second ordinary repair MUST succeed immediately without being wedged!
        var normalOrder = ["com.other.Preview"]
        var normalFlag = false
        let resNormal = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: { .init(displayOrder: .valid(normalOrder), userHasOrdered: .valid(normalFlag)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return RegistrationCommandResult(status: 0, output: enabledLine) }
                if exec == "/usr/bin/defaults" && args.first == "write" {
                    if let idx = args.firstIndex(of: "-array") { normalOrder = Array(args[(idx + 1)...]) }
                    if args.contains("userHasOrdered") { normalFlag = (args.last == "true") }
                }
                return ok
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(resNormal.succeeded, "H23-16: Subsequent ordinary repair must proceed cleanly; errors=\(resNormal.errors)")
        XCTAssertEqual(normalOrder.first, QuickLookRegistration.identifier)
    }

    // MARK: - H23-17 (P2): Recovery banner is scoped to active draft/revision and saves captured snapshot

    @MainActor
    func testH23_17_OperationActionFailureScopesLinkCopyAndSavesFrozenSnapshot() throws {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let followUp = FeedbackFollowUpController(
            file: isolation.rootDirectory.appendingPathComponent("h23-17-fu.json"),
            openURL: { _ in false },
            defaults: isolation.defaults
        )

        // 1. Force browser failure on report A containing sensitive diagnostics, then redact diagnostics!
        store.notes = "Report A private notes"
        store.includeDiagnostics = true
        store.diagnostics = "SECRET_DIAGNOSTIC_A"
        XCTAssertFalse(store.openGitHubReport(followUp: followUp, using: { _ in false }))
        XCTAssertNotNil(store.visibleOperationActionFailure)

        // Redacting diagnostics MUST retire stale prefilled GitHub URL!
        store.includeDiagnostics = false
        XCTAssertNil(store.visibleOperationActionFailure, "H23-17: Redacting diagnostics must retire stale browser link failure")
        var copiedStrings: [String] = []
        XCTAssertFalse(store.copyOperationActionFailureLink(using: { copiedStrings.append($0); return true }))
        XCTAssertTrue(copiedStrings.isEmpty)

        // Re-trigger browser failure on A, then switch to new report B -> no visible banner or link copy for A!
        XCTAssertFalse(store.openGitHubReport(followUp: followUp, using: { _ in false }))
        XCTAssertNotNil(store.visibleOperationActionFailure)
        store.startNewReport(preserveCurrent: true)
        store.notes = "Report B notes"
        XCTAssertNil(store.visibleOperationActionFailure, "H23-17: Switching to report B must not expose report A's banner")
        XCTAssertFalse(store.copyOperationActionFailureLink(using: { copiedStrings.append($0); return true }))
        XCTAssertTrue(copiedStrings.isEmpty)

        // Check clipboard failure visibility on Copy Link for active report B!
        XCTAssertFalse(store.openGitHubReport(followUp: followUp, using: { _ in false }))
        XCTAssertFalse(store.copyOperationActionFailureLink(using: { _ in false }))
        XCTAssertEqual(store.statusKey, "Could not copy the GitHub link. Copy or save the full report instead.")

        // 2. Force copy failure on snapshot X, edit live draft to Y, then invoke recovery Save -> MUST write frozen X!
        store.notes = "SNAPSHOT_X_EXACT_BYTES"
        let expectedFrozenX = store.fullReport
        XCTAssertFalse(store.copyReport(using: { _ in false }))
        XCTAssertEqual(store.visibleOperationActionFailure?.kind, .copy)

        store.notes = "LIVE_EDITED_Y_DIFFERENT"
        var writtenBytes: String?
        let saveDone = expectation(description: "frozen snapshot saved")
        store.saveOperationActionFailureSnapshot(
            to: isolation.rootDirectory.appendingPathComponent("h23-17-recovery.md"),
            writer: { content, _ in writtenBytes = content },
            completion: { ok in
                XCTAssertTrue(ok)
                saveDone.fulfill()
            }
        )
        wait(for: [saveDone], timeout: 3.0)
        XCTAssertEqual(writtenBytes, expectedFrozenX, "H23-17: Recovery Save Report must write the exact frozen snapshot, not live edited draft Y")
    }

    // MARK: - H23-18 (P2): Failed-save reader supports >32 MiB self-written snapshots, validates digest, avoids circular error

    @MainActor
    func testH23_18_FailedSaveReaderRecoversOver32MiBSnapshotAndRejectsTruncatedSpillWithoutCircularAdvice() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h23-18-spill", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1024

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        // Build a report strictly over 32 MiB (32 MiB + 4 KiB) with NO custom reader hook!
        let largeBody = String(repeating: "M", count: (32 * 1024 * 1024) + 4096)
        store.notes = largeBody
        let expectedFull = store.fullReport
        let failDest = isolation.rootDirectory.appendingPathComponent("unwritable-dest.md")

        let failExp = expectation(description: "large save fails and spills")
        store.saveReportAsync(
            to: failDest,
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { ok in
                XCTAssertFalse(ok)
                failExp.fulfill()
            }
        )
        wait(for: [failExp], timeout: 5.0)
        let entry = try XCTUnwrap(store.failedReportSaves.first)
        XCTAssertNotNil(entry.spilledSnapshotURL, "Snapshot > 1 KiB must spill to disk")
        XCTAssertEqual(entry.inMemorySnapshotBytes, 0)

        // Mutate live draft, then recover via Save Elsewhere with NO custom reader!
        store.notes = "small live edit"
        var recoveredBytesCount = 0
        var recoveredMatchesDigest = false
        let expectedDigest = FeedbackAttachmentClient.digest(Data(expectedFull.utf8))
        let retryExp = expectation(description: "save elsewhere >32 MiB succeeds")
        store.retrySaveFailedReportSnapshot(
            entry.id,
            to: isolation.rootDirectory.appendingPathComponent("recovered-large.md"),
            writer: { content, _ in
                let data = Data(content.utf8)
                recoveredBytesCount = data.count
                recoveredMatchesDigest = (FeedbackAttachmentClient.digest(data) == expectedDigest)
            },
            completion: { ok in
                XCTAssertTrue(ok)
                retryExp.fulfill()
            }
        )
        wait(for: [retryExp], timeout: 10.0)
        XCTAssertEqual(recoveredBytesCount, expectedFull.utf8.count, "H23-18: Reader must recover >32 MiB snapshots written by the app itself")
        XCTAssertTrue(recoveredMatchesDigest)

        // Truncated UTF-8-valid spill file MUST be rejected by length/digest validation with non-circular error!
        store.notes = String(repeating: "T", count: 2048)
        let failExp2 = expectation(description: "second save fails and spills")
        store.saveReportAsync(
            to: failDest,
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _ in failExp2.fulfill() }
        )
        wait(for: [failExp2], timeout: 3.0)
        let entry2 = try XCTUnwrap(store.failedReportSaves.first)
        let spillURL2 = try XCTUnwrap(entry2.spilledSnapshotURL)
        try Data("TRUNCATED_VALID_UTF8".utf8).write(to: spillURL2, options: .atomic)

        let retryTruncExp = expectation(description: "truncated retry rejected")
        var truncOK: Bool?
        store.retrySaveFailedReportSnapshot(
            entry2.id,
            to: isolation.rootDirectory.appendingPathComponent("should-not-write.md"),
            writer: { _, _ in XCTFail("Truncated spill must never be written as exact snapshot") },
            completion: { ok in
                truncOK = ok
                retryTruncExp.fulfill()
            }
        )
        wait(for: [retryTruncExp], timeout: 3.0)
        XCTAssertEqual(truncOK, false)
        let updatedEntry2 = try XCTUnwrap(store.failedReportSaves.first(where: { $0.id == entry2.id }))
        XCTAssertEqual(updatedEntry2.lastRetryErrorKey, "Could not read the saved report snapshot from local storage.",
                       "H23-18: Failed local spill read must not show circular copy/save advice")
        let copyTruncExp = expectation(description: "truncated copy rejected asynchronously off-main")
        var copyTruncOK: Bool?
        _ = store.copyFailedReportSnapshot(
            entry2.id,
            using: { _ in XCTFail("Truncated spill must not copy"); return true },
            completion: { ok in
                copyTruncOK = ok
                copyTruncExp.fulfill()
            }
        )
        wait(for: [copyTruncExp], timeout: 3.0)
        XCTAssertEqual(copyTruncOK, false)
        let updatedAfterCopy = try XCTUnwrap(store.failedReportSaves.first(where: { $0.id == entry2.id }))
        XCTAssertEqual(updatedAfterCopy.lastRetryErrorKey, "Could not read the saved report snapshot from local storage.")
    }

    // MARK: - H23-19 (P2): Cancelling quit after stalled termination materials save unlocks editor

    @MainActor
    func testH23_19_CancellingQuitAfterStalledTerminationSpillSaveUnlocksEditorAndFencesLateWorker() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h23-19-spills", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h23-19")
        let draft = IncidentDraft(inc)
        let textA = "QUIT_STALLED_" + String(repeating: "Q", count: 300)
        let textB = "POST_CANCEL_EDIT_" + String(repeating: "N", count: 300)

        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting(textA)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let oldDone = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var first = true
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, url in
            if first {
                first = false
                entered.signal()
                _ = release.wait(timeout: .now() + 5.0)
                try data.write(to: url, options: .atomic)
                oldDone.signal()
                return
            }
            try data.write(to: url, options: .atomic)
        }

        // Start termination spill save (stalls) and let quit budget expire -> user chooses Cancel!
        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchID)
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(win.isSpillSaveInFlightForTesting)
        XCTAssertFalse(win.isSaveEnabledForTesting)

        var waitOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 0.08) { waitOK = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { waitOK == false })

        // Simulate user cancelling termination -> thawAfterCancelledTermination unlocks editor!
        FeedbackMaterialWindow.thawAfterCancelledTermination()
        XCTAssertFalse(win.isSpillSaveInFlightForTesting, "H23-19: Editor must unlock immediately on cancelled quit")
        XCTAssertTrue(win.isSaveEnabledForTesting, "H23-19: Manual Save ZIP rescue must be re-enabled")
        XCTAssertTrue(win.isOpenPageEnabledForTesting, "H23-19: Open Feedback Page must be re-enabled")
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures, "H23-19: Dirty state must remain tracked after thaw")

        // User edits to textB and closes cleanly; then release old stalled worker!
        win.setSourceTextForTesting(textB)
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { win.isClosedForTesting && !win.isSpillSaveInFlightForTesting })

        release.signal()
        XCTAssertEqual(oldDone.wait(timeout: .now() + 3.0), .success)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        let reopened = FeedbackMaterialWindow(draft)
        openedWindows.append(reopened.window!)
        XCTAssertTrue(waitUntil { reopened.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(reopened.editorTextForTesting, textB, "H23-19: Releasing old stalled quit worker must never overwrite newer work B")
    }

    // MARK: - H23-20 (P2): Rate-limited resumed comment scan verifies deferred boundary so shifted reply 101 is never skipped

    @MainActor
    func testH23_20_RateLimitedResumedCommentScanVerifiesDeferredBoundaryAndNeverSkipsShiftedReply() async throws {
        let fuFile = isolation.rootDirectory.appendingPathComponent("h23-20.json")
        let inc = UUID()
        var st = FeedbackFollowUpState()
        st.register(incident: inc, date: Date(timeIntervalSince1970: 1_700_000_000))
        try st.associate(
            incident: inc,
            candidates: [FeedbackIssue(number: 320, title: "Comments", body: "", author: "u", createdAt: Date(timeIntervalSince1970: 1_700_000_000))],
            manual: true
        )
        // Seed resumed page-2 cursor (per_page = 2, page 1 previously ended at ID 100).
        st.updateCommentCursor(
            incident: inc,
            issueNumber: 320,
            cursor: FeedbackCommentCursor(
                sinceISO: "2023-11-14T22:13:19Z",
                nextPage: 2,
                maxScannedDate: Date(timeIntervalSince1970: 1_700_000_010),
                maxScannedID: 100,
                lastPageLastCommentID: 100,
                scanGeneration: 1,
                overLimit: false,
                perPage: 2
            )
        )
        try st.save(to: fuFile)

        let lock = NSLock()
        var phase = 1 // phase 1: precheck p1=[99,100], then delete shifts 101 onto p1, p2=[102,103], p3=429!
        var p1CallCount = 0
        var clockNow = Date(timeIntervalSince1970: 1_700_000_500)

        R23MockURLProtocol.handler = { req in
            let pageNum = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value }.flatMap(Int.init) ?? 1
            let isPage1 = (pageNum == 1)
            let isPage2 = (pageNum == 2)
            let isPage3 = (pageNum == 3)
            let (curPhase, p1Calls) = lock.withLock { () -> (Int, Int) in
                if isPage1 { p1CallCount += 1 }
                return (phase, p1CallCount)
            }
            let nextLinkP2 = ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues/320/comments?per_page=2&page=2>; rel=\"next\""]
            let nextLinkP3 = ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues/320/comments?per_page=2&page=3>; rel=\"next\""]
            if curPhase == 1 {
                if isPage1 && p1Calls == 1 {
                    // Precheck sees original page 1 ending at 100.
                    let rows = #"[{"id":99,"user":{"login":"m"},"body":"c99","created_at":"2023-11-14T22:13:20Z"},{"id":100,"user":{"login":"m"},"body":"c100","created_at":"2023-11-14T22:13:21Z"}]"#
                    return (200, nil, nextLinkP2, Data(rows.utf8))
                }
                if isPage2 {
                    // Deletion occurred after precheck! 101 shifted onto page 1, so page 2 now holds 102 & 103.
                    let rows = #"[{"id":102,"user":{"login":"m"},"body":"c102","created_at":"2023-11-14T22:13:23Z"},{"id":103,"user":{"login":"m"},"body":"c103","created_at":"2023-11-14T22:13:24Z"}]"#
                    return (200, nil, nextLinkP3, Data(rows.utf8))
                }
                if isPage3 {
                    // Rate limited before page 3 (bypassing immediate post-check of page 1)!
                    return (429, nil, ["Retry-After": "10"], Data("{}".utf8))
                }
            }
            // Phase 2 (after cooldown): stable shifted pages p1=[100,101], p2=[102,103] (final)!
            if isPage1 {
                let rows = #"[{"id":100,"user":{"login":"m"},"body":"c100","created_at":"2023-11-14T22:13:21Z"},{"id":101,"user":{"login":"m"},"body":"c101_SHIFTED","created_at":"2023-11-14T22:13:22Z"}]"#
                return (200, nil, nextLinkP2, Data(rows.utf8))
            }
            if isPage2 {
                let rows = #"[{"id":102,"user":{"login":"m"},"body":"c102","created_at":"2023-11-14T22:13:23Z"},{"id":103,"user":{"login":"m"},"body":"c103","created_at":"2023-11-14T22:13:24Z"}]"#
                return (200, nil, [:], Data(rows.utf8))
            }
            return (200, nil, [:], Data("[]".utf8))
        }

        let ctrl = FeedbackFollowUpController(
            file: fuFile,
            session: makeMockSession(),
            openURL: { _ in true },
            now: { lock.withLock { clockNow } },
            defaults: isolation.defaults
        )
        ctrl.commentMaxPagesPerBatchForTesting = 5
        ctrl.refresh(force: true)
        let done1 = await waitUntilAsync { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done1)

        // Verify pending boundary check was persisted across cooldown!
        let midCursor = ctrl.state.reports.first(where: { $0.incident == inc })?.commentCursor
        XCTAssertEqual(midCursor?.pendingBoundaryCheckPage, 1, "H23-20: Interrupted resumed scan must persist deferred boundary check")
        XCTAssertEqual(midCursor?.pendingBoundaryCheckExpectedID, 100)

        // Advance past cooldown and run rescan passes (adaptive cap = 1 page after rate limit ->
        // pass 2 rescans page 1 discovering shifted 101, pass 3 completes page 2 and advances watermark)!
        lock.withLock {
            phase = 2
            clockNow = clockNow.addingTimeInterval(30)
        }
        ctrl.refresh(force: true)
        let done2 = await waitUntilAsync { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done2)
        lock.withLock {
            clockNow = clockNow.addingTimeInterval(30)
        }
        ctrl.refresh(force: true)
        let done3 = await waitUntilAsync { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done3)

        let report = try XCTUnwrap(ctrl.state.reports.first(where: { $0.incident == inc }))
        let replyIDs = report.replies.map(\.id)
        XCTAssertEqual(replyIDs.filter { $0 == 101 }.count, 1, "H23-20: Shifted reply 101 must be discovered exactly once before completing scan; got \(replyIDs)")
        XCTAssertNil(report.commentCursor, "Scan should complete cleanly once rescan finishes")
    }

    // MARK: - H23-21 (P2): Throttled resumed Issue search persists progress across cooldown and rejects boundary drift

    @MainActor
    func testH23_21_ThrottledResumedDiscoveryCheckpointsProgressAndRejectsDriftedBoundary() async throws {
        let fuFile = isolation.rootDirectory.appendingPathComponent("h23-21.json")
        let inc = UUID()
        var st = FeedbackFollowUpState()
        st.register(incident: inc, date: Date(timeIntervalSince1970: 1_700_000_000))
        // Seed stored discovery cursor at page 2 (page 1 had issue #10).
        st.updateDiscoveryProgress(
            incident: inc,
            progress: FeedbackDiscoveryProgress(
                sinceISO: "2023-11-14T22:13:19Z",
                nextPage: 2,
                matchedIssues: [],
                ambiguous: false,
                overLimit: false,
                firstIssueNumber: 10,
                firstIssueUpdatedAt: "2023-11-15T00:00:10Z",
                lastPageLastIssueNumber: 10,
                lastPageLastIssueUpdatedAt: "2023-11-15T00:00:10Z",
                scanGeneration: 1,
                perPage: 1
            )
        )
        try st.save(to: fuFile)

        let lock = NSLock()
        var clockNow = Date(timeIntervalSince1970: 1_700_001_000)
        var quotaRemaining = 2 // Window 1: page 1 probe (1) + page 2 fetch (1) -> page 3 hits 429!
        var driftPage1InWindow2 = false

        R23MockURLProtocol.handler = { req in
            let pageNum = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value }.flatMap(Int.init) ?? 1
            let (allowed, drifted) = lock.withLock { () -> (Bool, Bool) in
                guard quotaRemaining > 0 else { return (false, driftPage1InWindow2) }
                quotaRemaining -= 1
                return (true, driftPage1InWindow2)
            }
            if !allowed {
                return (429, nil, ["Retry-After": "10"], Data("{}".utf8))
            }
            if pageNum == 1 {
                let num = drifted ? 99 : 10
                let upd = drifted ? "2023-11-15T00:00:99Z" : "2023-11-15T00:00:10Z"
                let rows = #"[{"number":\#(num),"title":"P1","body":"unrelated","user":{"login":"u"},"created_at":"2023-11-15T00:00:00Z","updated_at":"\#(upd)"}]"#
                return (200, nil, ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?per_page=1&page=2>; rel=\"next\""], Data(rows.utf8))
            }
            if pageNum == 2 {
                let rows = #"[{"number":11,"title":"P2","body":"unrelated2","user":{"login":"u"},"created_at":"2023-11-15T00:00:00Z","updated_at":"2023-11-15T00:00:09Z"}]"#
                return (200, nil, ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?per_page=1&page=3>; rel=\"next\""], Data(rows.utf8))
            }
            if pageNum == 3 {
                let rows = #"[{"number":12,"title":"Match","body":"Incident: \#(inc.uuidString)","user":{"login":"u"},"created_at":"2023-11-15T00:00:00Z","updated_at":"2023-11-15T00:00:08Z"}]"#
                return (200, nil, [:], Data(rows.utf8))
            }
            return (200, nil, [:], Data("[]".utf8))
        }

        let ctrl = FeedbackFollowUpController(
            file: fuFile,
            session: makeMockSession(),
            openURL: { _ in true },
            now: { lock.withLock { clockNow } },
            defaults: isolation.defaults
        )
        ctrl.discoveryMaxPagesPerBatchForTesting = 5
        ctrl.refresh(force: true)
        let done1 = await waitUntilAsync { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done1)

        // Window 1 MUST have checkpointed page 2 -> nextPage == 3 with deferred pendingBoundaryPage == 1!
        let pAfter1 = try XCTUnwrap(ctrl.state.reports.first(where: { $0.incident == inc })?.discoveryProgress)
        XCTAssertEqual(pAfter1.nextPage, 3, "H23-21: Throttled resumed discovery must checkpoint page 2 instead of discarding progress")
        XCTAssertEqual(pAfter1.pendingBoundaryPage, 1)

        // Window 2: stable boundary -> advances to page 3 and links Issue #12!
        lock.withLock {
            clockNow = clockNow.addingTimeInterval(30)
            quotaRemaining = 10
        }
        ctrl.refresh(force: true)
        let done2 = await waitUntilAsync { !ctrl.isRefreshingForTesting }
        XCTAssertTrue(done2)
        XCTAssertEqual(ctrl.state.reports.first(where: { $0.incident == inc })?.issue?.number, 12, "H23-21: Second quota window must advance from page 3 and link Issue #12")

        // Verify drifted pendingBoundaryPage on resume resets scanGeneration and restarts from page 1!
        let fuFileDrift = isolation.rootDirectory.appendingPathComponent("h23-21-drift.json")
        let incDrift = UUID()
        var stDrift = FeedbackFollowUpState()
        stDrift.register(incident: incDrift, date: Date(timeIntervalSince1970: 1_700_000_000))
        stDrift.updateDiscoveryProgress(
            incident: incDrift,
            progress: FeedbackDiscoveryProgress(
                sinceISO: "2023-11-14T22:13:19Z",
                nextPage: 3,
                matchedIssues: [],
                ambiguous: false,
                overLimit: false,
                firstIssueNumber: 10,
                firstIssueUpdatedAt: "2023-11-15T00:00:10Z",
                lastPageLastIssueNumber: 11,
                lastPageLastIssueUpdatedAt: "2023-11-15T00:00:09Z",
                scanGeneration: 1,
                perPage: 1,
                pendingBoundaryPage: 1,
                pendingBoundaryLastIssueNumber: 10,
                pendingBoundaryLastIssueUpdatedAt: "2023-11-15T00:00:10Z"
            )
        )
        try stDrift.save(to: fuFileDrift)
        lock.withLock {
            clockNow = clockNow.addingTimeInterval(60)
            quotaRemaining = 10
            driftPage1InWindow2 = true
        }
        let ctrlDrift = FeedbackFollowUpController(
            file: fuFileDrift,
            session: makeMockSession(),
            openURL: { _ in true },
            now: { lock.withLock { clockNow } },
            defaults: isolation.defaults
        )
        ctrlDrift.discoveryMaxPagesPerBatchForTesting = 1
        ctrlDrift.refresh(force: true)
        let doneDrift = await waitUntilAsync { !ctrlDrift.isRefreshingForTesting }
        XCTAssertTrue(doneDrift)
        let pDrift = try XCTUnwrap(ctrlDrift.state.reports.first(where: { $0.incident == incDrift })?.discoveryProgress)
        XCTAssertEqual(pDrift.effectiveScanGeneration, 2, "H23-21: Drifted boundary on resume must restart from page 1 with bumped scanGeneration")
        XCTAssertEqual(pDrift.firstIssueNumber, 99)
    }

    // MARK: - H23-22 (P2): Older notification callback & foreground suppression never remove newer alert for same Issue

    @MainActor
    func testH23_22_OlderNotificationCallbackAndWillPresentNeverRemoveNewerAlertForSameIssue() async throws {
        let fuFile = isolation.rootDirectory.appendingPathComponent("h23-22.json")
        let inc = UUID()
        var st = FeedbackFollowUpState()
        st.register(incident: inc, date: Date(timeIntervalSince1970: 1_700_000_000))
        let issue = FeedbackIssue(number: 422, title: "Two replies", body: "", author: "u", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        try st.associate(incident: inc, candidates: [issue], manual: true)
        let replyB = FeedbackReply(id: 1001, author: "m", body: "Earlier B", createdAt: Date(timeIntervalSince1970: 1_700_000_010))
        let replyA = FeedbackReply(id: 1002, author: "m", body: "Newest A", createdAt: Date(timeIntervalSince1970: 1_700_000_020))
        st.merge(number: 422, replies: [replyB, replyA], compact: false)
        try st.save(to: fuFile)

        let ctrl = FeedbackFollowUpController(file: fuFile, openURL: { _ in true }, defaults: isolation.defaults)

        var pendingCallbacks: [(replyID: String, cb: (Error?) -> Void)] = []
        var removedIDs: [[String]] = []
        ctrl.notificationAdder = { req, cb in
            let rid = req.content.userInfo["reply"] as? String ?? ""
            pendingCallbacks.append((rid, cb))
        }
        ctrl.notificationRemover = { ids in
            removedIDs.append(ids)
        }

        // Queue notification for newest unread A (1002) and hold its completion!
        ctrl.notifyNewReplies()
        XCTAssertEqual(pendingCallbacks.count, 1)
        let targetA = pendingCallbacks[0]
        XCTAssertEqual(targetA.replyID, "422:1002")

        // User opens A in My Feedback -> B (1001) remains unread, so `open(A)` queues notification for B!
        let unreadA = try XCTUnwrap(ctrl.state.unread.first(where: { $0.reply.id == 1002 }))
        XCTAssertTrue(ctrl.open(unreadA))
        XCTAssertEqual(pendingCallbacks.count, 2)
        let targetB = pendingCallbacks[1]
        XCTAssertEqual(targetB.replyID, "422:1001")

        // Deliver B's acceptance FIRST!
        targetB.cb(nil)
        let bAccepted = await waitUntilAsync {
            (self.isolation.defaults.stringArray(forKey: "feedback.notifiedReplies") ?? []).contains(targetB.replyID)
        }
        XCTAssertTrue(bAccepted)
        removedIDs.removeAll()

        // Now deliver A's LATE acceptance -> MUST NOT remove B's `issue-422` notification!
        targetA.cb(nil)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(removedIDs.isEmpty, "H23-22: Late callback for read reply A must NOT remove newer alert B for Issue #422; removed=\(removedIDs)")

        // Exercise foreground `willPresent` for obsolete A while B owns `issue-422`: suppresses A without removing B!
        let optsA = ctrl.presentationOptionsForNotificationForTesting(replyID: targetA.replyID, issueNumber: 422)
        XCTAssertTrue(optsA.isEmpty, "H23-22: Obsolete A must be suppressed in foreground")
        XCTAssertTrue(removedIDs.isEmpty, "H23-22: Suppressing obsolete A in foreground must NOT remove B's alert")

        let optsB = ctrl.presentationOptionsForNotificationForTesting(replyID: targetB.replyID, issueNumber: 422)
        XCTAssertFalse(optsB.isEmpty, "H23-22: Active unread B must still present")
    }

    // MARK: - H23-23 (P3): Both host recovery messages are localized across all 6 catalogs

    func testH23_23_ExternalEditorAndPreviewNotReadyGuidanceLocalizedAcrossAllSixLocales() throws {
        let keys = [
            "Could not open this document in an external editor. Reveal it in Finder to choose an editor manually.",
            "The preview is not ready to export yet. Reload the preview, then try exporting again.",
        ]
        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        for locale in locales {
            let stringsURL = repoRoot.appendingPathComponent("Sources/Markdown/\(locale).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: stringsURL) as? [String: String])
            for key in keys {
                let value = try XCTUnwrap(dict[key], "H23-23: Missing key '\(key)' in \(locale)")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if locale != "en" {
                    XCTAssertNotEqual(value, key, "H23-23: Key '\(key)' must be translated in \(locale)")
                }
            }
        }

        // Exercise live Arabic and German host notice paths directly!
        for locale in ["ar", "de"] {
            LocalizationManager.apply(languageCode: locale)
            isolation.preference.uiLanguage = locale
            ErrorFeedback.preferenceProvider = { self.isolation.preference }
            for key in keys {
                let resolved = ErrorFeedback.text(key)
                XCTAssertNotEqual(resolved, key, "H23-23: Runtime ErrorFeedback.text must localize '\(key)' in \(locale)")
            }
        }
    }
}
