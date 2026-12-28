import AppKit
import Darwin
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

private final class R24MockURLProtocol: URLProtocol {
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

/// Regression tests for ALL 43 Round 24 Host App & CLI findings (`H24-01..H24-43`) plus `W24-15` native route.
final class Round24HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round24-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R24MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R24MockURLProtocol.handler = nil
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
        FeedbackMaterialWindow.confirmBackingFileDivergenceForTesting = nil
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
        WindowAccessor.startupPersistenceSettlementDelayForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.preferenceProvider = { AppearancePreference.shared }
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
            GeneralFeedbackDraftStore.discardOperationTimeoutForTesting = nil
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
        PromotionAttributionController.shared.failurePresenterForTesting = nil
        PromotionAttributionController.shared.availabilityLookupForTesting = nil
        PromotionAttributionController.shared.nowProviderForTesting = nil
        PromotionAttributionController.shared.unavailableAvailabilityPresenterForTesting = nil
        PromotionAttributionController.shared.confirmationHookForTesting = nil
        PromotionAttributionController.shared.confirmationModalRunnerForTesting = nil
        PromotionAttributionController.shared.redeemExecutorForTesting = nil
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R24MockURLProtocol.self]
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

    @discardableResult
    private func writeSpillFixture(
        in dir: URL,
        filename: String,
        sampleText: String,
        notes: String = "",
        textEditRevision: UInt64 = 0,
        includeDiagnostics: Bool = true,
        diagnosticsEditRevision: UInt64 = 0
    ) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "stateVersion": UUID().uuidString,
            "activeSnapshotID": UUID().uuidString,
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
            "explicitDiagnosticsChoice": false,
            "notes": notes,
            "textEditRevision": textEditRevision,
            "additionalAlternates": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let file = dir.appendingPathComponent(filename)
        try data.write(to: file, options: .atomic)
        return file
    }

    private func spillJSONFiles(in dir: URL, for incidentID: UUID) -> [URL] {
        guard let listed = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        return listed.filter { $0.lastPathComponent.hasPrefix(incidentID.uuidString) && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - H24-01 (P1): Timed-out save after predecessor unlink never deletes committed replacement

    @MainActor
    func testH24_01_TimedOutSaveAfterPredecessorUnlinkPreservesCommittedReplacement() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-01", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-01")
        let oldBody = "OLD_V1_" + String(repeating: "A", count: 300)
        let newBody = "NEW_V2_" + String(repeating: "B", count: 300)
        let oldFile = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: oldBody)

        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.sampleTextForTesting == oldBody })

        let unlinkedOld = DispatchSemaphore(value: 0)
        let releaseRemover = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            try FileManager.default.removeItem(at: url)
            if url.lastPathComponent == oldFile.lastPathComponent {
                unlinkedOld.signal()
                _ = releaseRemover.wait(timeout: .now() + 3.0)
            }
        }
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .keepOpen }

        win.setSourceTextForTesting(newBody)
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertEqual(unlinkedOld.wait(timeout: .now() + 3.0), .success)
        // Wait for watchdog to expire while remover is paused after unlinking old file.
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillSaveInFlightForTesting })
        releaseRemover.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let remaining = spillJSONFiles(in: spillDir, for: inc.id)
        XCTAssertFalse(remaining.isEmpty, "H24-01: Irrevocably committed replacement MUST survive watchdog timeout")
        let allTexts = remaining.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(allTexts.contains(where: { $0.contains("NEW_V2_") }), "H24-01: Committed replacement must remain decodable on disk")
    }

    // MARK: - H24-02 (P1): Discard Edits after uncertain inventory preserves pre-existing drafts

    @MainActor
    func testH24_02_DiscardEditsAfterUncertainInventoryPreservesPreExistingDrafts() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-02", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 512
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 64 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-02")
        let primary = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: "PREEXISTING_PRIMARY")
        let versioned = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).draft-0001.json", sampleText: "PREEXISTING_VERSIONED")

        var failFirstScan = true
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { dir in
            if failFirstScan {
                failFirstScan = false
                throw CocoaError(.fileReadNoPermission)
            }
            let urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            return urls.filter { $0.pathExtension == "json" }.map {
                let attrs = (try? FileManager.default.attributesOfItem(atPath: $0.path)) ?? [:]
                return ($0, (attrs[.modificationDate] as? Date) ?? Date(), (attrs[.size] as? Int) ?? 0)
            }
        }

        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })

        // Paste draft exceeding maxSpillEntryBytes -> forces oversized close recovery -> Discard Edits!
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .discardAndClose }
        win.setSourceTextForTesting("OVERSIZED_" + String(repeating: "X", count: 1200))
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil { win.isClosedForTesting })
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        XCTAssertTrue(FileManager.default.fileExists(atPath: primary.path), "H24-02: Primary pre-existing draft must survive Discard Edits")
        XCTAssertTrue(FileManager.default.fileExists(atPath: versioned.path), "H24-02: Versioned pre-existing draft must survive Discard Edits")
    }

    // MARK: - H24-03 (P1): Saving preserves unexpected concurrent sibling and surfaces conflict

    @MainActor
    func testH24_03_SavingPreservesConcurrentSiblingAndSurfacesConflict() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-03", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-03")
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: "ORIGINAL_A_" + String(repeating: "A", count: 250))

        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.sampleTextForTesting.contains("ORIGINAL_A_") })

        // Simulate concurrent process B writing another valid version after A's initial probe!
        let concurrentB = try writeSpillFixture(
            in: spillDir,
            filename: "\(inc.id.uuidString).draft-concurrent-b.json",
            sampleText: "CONCURRENT_B_" + String(repeating: "B", count: 250)
        )

        win.setSourceTextForTesting("EDITED_A_" + String(repeating: "E", count: 250))
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil { !win.isSpillSaveInFlightForTesting })

        XCTAssertTrue(FileManager.default.fileExists(atPath: concurrentB.path), "H24-03: Concurrent sibling B must NEVER be deleted by A's save")
        XCTAssertTrue(win.hasSpillConflictForTesting, "H24-03: Discovering unexpected sibling must surface conflict workflow")
        let files = spillJSONFiles(in: spillDir, for: inc.id)
        let texts = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(texts.contains(where: { $0.contains("CONCURRENT_B_") }))
        XCTAssertTrue(texts.contains(where: { $0.contains("EDITED_A_") }))
    }

    // MARK: - H24-04 (P1): Small Keep Both and Retry restoration retain durable disk backing across restart

    @MainActor
    func testH24_04_SmallKeepBothAndRetrySurviveProcessRestart() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-04", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024 * 1024 // large RAM cache budget
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        // Part 1: Small Keep Both
        let inc1 = ErrorIncident(kind: .renderer, source: .app, stage: "h24-04-kb")
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc1.id.uuidString).json", sampleText: "SMALL_A_BODY")
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc1.id.uuidString).new-draft.json", sampleText: "SMALL_B_BODY")

        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        openedWindows.append(win1.window!)
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting && win1.hasSpillConflictForTesting })
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win1.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win1.isSpillRestoreInFlightForTesting && !win1.isSpillSaveInFlightForTesting && !win1.hasSpillConflictForTesting })

        // Simulate process restart by clearing ONLY in-memory process state!
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        FeedbackMaterialWindow.clearPreservedStatesForTesting()
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024 * 1024

        let reopened1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        openedWindows.append(reopened1.window!)
        XCTAssertTrue(waitUntil { reopened1.hasCompletedInitialSpillProbeForTesting })
        var seen1 = Set<String>([reopened1.sampleTextForTesting])
        for alt in reopened1.allRetainedAlternatesForTesting {
            seen1.insert(alt.sampleSlot.text)
        }
        XCTAssertTrue(seen1.contains("SMALL_A_BODY") && seen1.contains("SMALL_B_BODY"),
                      "H24-04: Small Keep Both MUST survive process restart; got \(seen1)")

        // Part 2: Small Retry (.useRestored)
        let inc2 = ErrorIncident(kind: .renderer, source: .app, stage: "h24-04-retry")
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc2.id.uuidString).json", sampleText: "SMALL_RETRY_BODY")
        var failOnce = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if failOnce { failOnce = false; throw CocoaError(.fileReadUnknown) }
            return try Data(contentsOf: url)
        }
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        openedWindows.append(win2.window!)
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting && win2.hasProtectedUnreadableSpillForTesting })
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .useRestored }
        win2.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win2.isSpillRestoreInFlightForTesting && win2.sampleTextForTesting == "SMALL_RETRY_BODY" })
        FeedbackMaterialWindow.spillFileReaderForTesting = nil

        // Simulate process restart
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        FeedbackMaterialWindow.clearPreservedStatesForTesting()
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024 * 1024

        let reopened2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        openedWindows.append(reopened2.window!)
        XCTAssertTrue(waitUntil { reopened2.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(reopened2.sampleTextForTesting, "SMALL_RETRY_BODY", "H24-04: Small Retry restored copy MUST retain durable backing across restart")
    }

    // MARK: - H24-05 (P1): Quit verifies plain-text rescue digest off-main and refuses replaced file

    @MainActor
    func testH24_05_QuitVerifiesPlainTextRescueBytesAgainstRecordedDigest() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-05", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-05")
        let expectedText = "RESCUE_EXPECTED_" + String(repeating: "R", count: 300)
        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting(expectedText)

        let rescueURL = isolation.rootDirectory.appendingPathComponent("h24-05-rescue.md")
        win.savePlainTextDestinationProviderForTesting = { rescueURL }
        // Injected writer writes expected text then replaces the file BEFORE returning!
        win.plainTextFileWriterForTesting = { text, dest in
            try Data(text.utf8).write(to: dest, options: .atomic)
            let replacement = "REPLACED_UNRELATED_" + String(repeating: "Z", count: 300)
            try Data(replacement.utf8).write(to: dest, options: .atomic)
        }
        let savedExp = expectation(description: "plain text saved")
        win.savePlainTextDraftForTesting { ok in
            XCTAssertTrue(ok)
            savedExp.fulfill()
        }
        wait(for: [savedExp], timeout: 3.0)

        // Force spill writer to fail so quit MUST refuse clean approval when plain-text digest mismatches!
        var spillAttempted = false
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in
            spillAttempted = true
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchID)
        let waitExp = expectation(description: "quit verification settled")
        var cleanOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 3.0) { ok in
            cleanOK = ok
            waitExp.fulfill()
        }
        wait(for: [waitExp], timeout: 4.0)
        XCTAssertTrue(spillAttempted, "H24-05: Mismatched plain-text rescue digest must trigger fallback spill save")
        XCTAssertEqual(cleanOK, false, "H24-05: Quit must refuse clean exit when plain-text rescue mismatches and fallback spill fails")
    }

    // MARK: - H24-06 (P1) & W24-15: Reload during PDF capture selects newest deferred payload on recovery

    @MainActor
    func testH24_06_And_W24_15_RetryPreviewSelectsNewestDeferredRequestAcrossPDFCaptureAndRoutesUntitledRecovery() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h24-06.md")
        try "PAYLOAD_ALPHA_A\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView

        // Verify W24-15: untitled document passes `isFileBacked: false` in render options!
        var untitledScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            untitledScripts.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()
        coord.render(
            webView: webView,
            content: "UNTITLED_BODY",
            fileURL: nil,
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
        XCTAssertTrue(waitUntil { !untitledScripts.isEmpty })
        XCTAssertTrue(untitledScripts[0].contains("\"isFileBacked\":false") || untitledScripts[0].contains("\"isFileBacked\": false"),
                      "W24-15: Untitled document must pass isFileBacked=false in render options")

        // Now seed committed render A on file-backed doc, hold PDF print capture, reload B!
        coord.renderJavaScriptEvaluatorForTesting = nil
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "PAYLOAD_ALPHA_A\n", fileURL: docURL, appearanceMode: .light, resolvedTheme: "light")

        var finishCapture: ((Bool) -> Void)?
        coord.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        coord.pdfPrintOperationRunnerForTesting = { _, ticket, done in
            finishCapture = { ok in
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: ok ? .succeeded : .failed)
                done(ok)
            }
        }
        let pdfOut = isolation.rootDirectory.appendingPathComponent("h24-06.pdf")
        coord.pdfSavePanelProviderForTesting = { _, fontSize, cb in cb(pdfOut, fontSize) }
        coord.handleExportPDF()
        XCTAssertTrue(waitUntil { finishCapture != nil && coord.isExportingPDFForTesting })

        // Reload B from disk while PDF capture holds WebView -> queued in deferredRenderAfterPDFExport!
        try "PAYLOAD_BETA_B\n".write(to: docURL, atomically: true, encoding: .utf8)
        var reloadOutcomes: [Bool?] = []
        coord.triggerReloadFromDiskForTesting(url: docURL, force: true) { reloadOutcomes.append($0) }
        XCTAssertTrue(waitUntil { coord.hasDeferredRenderAfterPDFExportForTesting })

        // Terminate WebContent and click Reload (retryPreview) BEFORE capture finishes!
        coord.webViewWebContentProcessDidTerminate(webView)
        coord.retryPreview()

        var recoveredScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            recoveredScripts.append(js)
            cb(.success(["status": "completed"]))
        }
        // Finish capture BEFORE next handshake, then deliver rendererReady!
        finishCapture?(true)
        coord.simulateRendererReadyForTesting()
        XCTAssertTrue(waitUntil { !recoveredScripts.isEmpty && !reloadOutcomes.isEmpty })

        XCTAssertEqual(recoveredScripts.count, 1, "H24-06: Recovery must execute a single render for newest deferred payload B")
        XCTAssertTrue(recoveredScripts.contains(where: { $0.contains("window.renderMarkdown(\"PAYLOAD_BETA_B\\n\"") }),
                      "H24-06: Recovery must commit newer deferred payload B")
        XCTAssertFalse(recoveredScripts.contains(where: { $0.contains("window.renderMarkdown(\"PAYLOAD_ALPHA_A\\n\"") }),
                       "H24-06: Recovery must NOT restore stale payload A as primary content")
        XCTAssertEqual(reloadOutcomes.count, 1)
        XCTAssertEqual(reloadOutcomes.first ?? nil, true)
    }

    // MARK: - H24-07 (P2): Tight-quota Keep Both in-place write coordinates with parent discard

    @MainActor
    func testH24_07_LateKeepBothInPlaceWriteCoordinatesWithParentDiscard() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-07", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 64
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-07")
        let bodyA = "TIGHT_A_" + String(repeating: "A", count: 600)
        let bodyB = "TIGHT_B_" + String(repeating: "B", count: 600)
        let fileA = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: bodyA)
        let fileB = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).new-draft.json", sampleText: bodyB)
        let sizeA = try Data(contentsOf: fileA).count
        let sizeB = try Data(contentsOf: fileB).count
        // Quota allows replacing one file in place (sizeB + merged <= total), NOT keeping all 3 simultaneously!
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = sizeA + sizeB + 1500

        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasSpillConflictForTesting })

        let writerLock = NSLock()
        var enteredInPlaceWriter = false
        var writtenDestinationName: String?
        let releaseWriter = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileWriterForTesting = { data, dest in
            writerLock.withLock {
                enteredInPlaceWriter = true
                writtenDestinationName = dest.lastPathComponent
            }
            _ = releaseWriter.wait(timeout: .now() + 3.0)
            try data.write(to: dest, options: .atomic)
        }
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { writerLock.withLock { enteredInPlaceWriter } },
                      "H24-07: Tight-quota Keep Both must enter in-place replacement writer")
        let destName = writerLock.withLock { writtenDestinationName }
        XCTAssertTrue(destName == fileA.lastPathComponent || destName == fileB.lastPathComponent,
                      "H24-07: Tight-quota Keep Both must replace an existing slot in place; got \(destName ?? "nil")")

        // Expire watchdog so queue rotates, then request parent discard!
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillSaveInFlightForTesting })
        var discardDone = false
        var discardOK = false
        FeedbackMaterialWindow.discardArchivedMaterials(for: inc.id) { ok, _ in
            discardOK = ok
            discardDone = true
        }
        // Release the paused writer on the old queue so discard completes after coordinating!
        releaseWriter.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { discardDone })
        XCTAssertTrue(discardOK)
        XCTAssertTrue(spillJSONFiles(in: spillDir, for: inc.id).isEmpty,
                      "H24-07: Once discard reports success, incident inventory MUST be empty")
    }

    // MARK: - H24-08 (P2): Partial draft deletion preserves unreadable file A byte-for-byte

    @MainActor
    func testH24_08_PartialDiscardPreservesUnreadableFileAByteForByteInBothOrders() throws {
        for reverseOrder in [false, true] {
            let spillDir = isolation.rootDirectory.appendingPathComponent("h24-08-\(reverseOrder)", isDirectory: true)
            FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
            FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 64 * 1024

            let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-08")
            let rawA = Data("OPAQUE_EXACT_BYTES_A_\(reverseOrder)".utf8)
            let fileA = spillDir.appendingPathComponent("\(inc.id.uuidString).json")
            try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
            try rawA.write(to: fileA, options: .atomic)
            let fileB = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).new-draft.json", sampleText: "VALID_B")

            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
                let pair: [(url: URL, mtime: Date, size: Int)] = [
                    (fileA, Date(), rawA.count),
                    (fileB, Date(), 200),
                ]
                return reverseOrder ? pair.reversed() : pair
            }
            FeedbackMaterialWindow.spillFileReaderForTesting = { url in
                if url.lastPathComponent == fileA.lastPathComponent {
                    throw CocoaError(.fileReadNoPermission)
                }
                return try Data(contentsOf: url)
            }
            FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
                if url.lastPathComponent == fileB.lastPathComponent {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try FileManager.default.removeItem(at: url)
            }

            let done = expectation(description: "discard failed")
            var okResult = true
            FeedbackMaterialWindow.discardArchivedMaterials(for: inc.id) { ok, _ in
                okResult = ok
                done.fulfill()
            }
            wait(for: [done], timeout: 3.0)
            XCTAssertFalse(okResult)
            XCTAssertEqual(try Data(contentsOf: fileA), rawA, "H24-08: File A must remain byte-for-byte intact (reverse=\(reverseOrder))")
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path), "H24-08: File B must remain intact (reverse=\(reverseOrder))")
        }
    }

    // MARK: - H24-09 (P2): Timed-out initial probe still triggers conflict confirmation on retry

    @MainActor
    func testH24_09_TimedOutInitialProbeRequiresConflictConfirmationOnRetry() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-09", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 64 * 1024
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.06

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-09")
        let draft = IncidentDraft(inc)
        // Seed a RAM draft by opening and closing a small draft first
        let seedWin = FeedbackMaterialWindow(draft)
        openedWindows.append(seedWin.window!)
        XCTAssertTrue(waitUntil { seedWin.hasCompletedInitialSpillProbeForTesting })
        seedWin.setSourceTextForTesting("RAM_LOCAL_DRAFT_BODY")
        seedWin.window?.close()
        XCTAssertTrue(waitUntil { seedWin.isClosedForTesting })

        // Now place a DIFFERENT disk copy in spillDir and stall the first enumerator past timeout!
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: "DISK_DIFFERENT_BODY")
        let blockFirstEnum = DispatchSemaphore(value: 0)
        var firstCall = true
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { dir in
            if firstCall {
                firstCall = false
                _ = blockFirstEnum.wait(timeout: .now() + 2.0)
            }
            let urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            return urls.filter { $0.pathExtension == "json" }.map { ($0, Date(), 200) }
        }

        let win = FeedbackMaterialWindow(draft)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })
        XCTAssertEqual(win.sampleTextForTesting, "RAM_LOCAL_DRAFT_BODY")

        var conflictPromptFired = false
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in
            conflictPromptFired = true
            return .keepCurrent
        }
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 2.0
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillRestoreInFlightForTesting && conflictPromptFired })
        blockFirstEnum.signal()
        XCTAssertEqual(win.sampleTextForTesting, "RAM_LOCAL_DRAFT_BODY",
                       "H24-09: Keep Current Edits after timed-out initial probe must preserve original RAM body")
    }

    // MARK: - H24-10 (P2): Keep Both preserves live notes A alongside higher-revision disk notes B

    @MainActor
    func testH24_10_KeepBothPreservesLiveNotesAAlongsideHigherRevisionDiskNotesB() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-10", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-10")
        let sharedBody = "EQUAL_BODY_TEXT"
        _ = try writeSpillFixture(
            in: spillDir,
            filename: "\(inc.id.uuidString).json",
            sampleText: sharedBody,
            notes: "DISK_NOTES_B_REV3",
            textEditRevision: 3
        )
        var failFirst = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if failFirst { failFirst = false; throw CocoaError(.fileReadUnknown) }
            return try Data(contentsOf: url)
        }
        let d = IncidentDraft(inc)
        d.restoreNotes("LIVE_NOTES_A_REV2")
        d.textEditRevision = 2
        let win = FeedbackMaterialWindow(d)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })
        win.setSourceTextForTesting(sharedBody)

        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !win.isSpillRestoreInFlightForTesting && !win.isSpillSaveInFlightForTesting && win.hasAlternateSnapshotForTesting })

        var allNotes = Set<String>([win.draft.notes])
        for alt in win.allRetainedAlternatesForTesting {
            allNotes.insert(alt.notes)
        }
        XCTAssertTrue(allNotes.contains("LIVE_NOTES_A_REV2"), "H24-10: Live notes A must survive Keep Both")
        XCTAssertTrue(allNotes.contains("DISK_NOTES_B_REV3"), "H24-10: Disk notes B must survive Keep Both")

        let files = spillJSONFiles(in: spillDir, for: inc.id)
        let encodedAll = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        XCTAssertTrue(encodedAll.contains("LIVE_NOTES_A_REV2") && encodedAll.contains("DISK_NOTES_B_REV3"))
    }

    // MARK: - H24-11 (P2): Close and quit verify backing file off-main and detect external replacement

    @MainActor
    func testH24_11_CloseAndQuitVerifyBackingFileOffMainAndPreserveReplacedVersions() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-11", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        // Control: unchanged backing file closes cleanly without conflict.
        let incCtrl = ErrorIncident(kind: .renderer, source: .app, stage: "h24-11-ctrl")
        let ctrlBody = "CTRL_BODY_" + String(repeating: "C", count: 250)
        _ = try writeSpillFixture(in: spillDir, filename: "\(incCtrl.id.uuidString).json", sampleText: ctrlBody)
        let winCtrl = FeedbackMaterialWindow(IncidentDraft(incCtrl))
        openedWindows.append(winCtrl.window!)
        XCTAssertTrue(waitUntil { winCtrl.hasCompletedInitialSpillProbeForTesting && winCtrl.sampleTextForTesting == ctrlBody })
        XCTAssertFalse(winCtrl.windowShouldClose(winCtrl.window!))
        XCTAssertTrue(waitUntil { !winCtrl.isSpillSaveInFlightForTesting && winCtrl.isClosedForTesting })
        XCTAssertFalse(winCtrl.hasSpillConflictForTesting)

        // Replaced backing file on close: MUST keep window open and surface conflict with BOTH versions!
        let incRep = ErrorIncident(kind: .renderer, source: .app, stage: "h24-11-rep")
        let bodyOrig = "ORIG_BACKING_" + String(repeating: "O", count: 250)
        let bodyExt = "EXTERNAL_REPLACED_" + String(repeating: "X", count: 250)
        let backingURL = try writeSpillFixture(in: spillDir, filename: "\(incRep.id.uuidString).json", sampleText: bodyOrig)
        let winRep = FeedbackMaterialWindow(IncidentDraft(incRep))
        FeedbackMaterialWindow.registerRetainedForTesting(winRep)
        openedWindows.append(winRep.window!)
        XCTAssertTrue(waitUntil { winRep.hasCompletedInitialSpillProbeForTesting && winRep.sampleTextForTesting == bodyOrig })

        // Externally replace the file at the exact same URL!
        _ = try writeSpillFixture(in: spillDir, filename: backingURL.lastPathComponent, sampleText: bodyExt)
        XCTAssertFalse(winRep.windowShouldClose(winRep.window!))
        XCTAssertTrue(waitUntil { !winRep.isSpillSaveInFlightForTesting && winRep.hasSpillConflictForTesting })
        XCTAssertFalse(winRep.isClosedForTesting, "H24-11: Replaced backing file must keep editor open and surface conflict")
        XCTAssertEqual(winRep.sampleTextForTesting, bodyOrig)

        // Replaced backing file on quit: MUST write exclusive fresh copy alongside replaced file so BOTH survive!
        let incQuit = ErrorIncident(kind: .renderer, source: .app, stage: "h24-11-quit")
        let qOrig = "QUIT_ORIG_" + String(repeating: "Q", count: 250)
        let qExt = "QUIT_EXTERNAL_" + String(repeating: "E", count: 250)
        let qURL = try writeSpillFixture(in: spillDir, filename: "\(incQuit.id.uuidString).json", sampleText: qOrig)
        let winQ = FeedbackMaterialWindow(IncidentDraft(incQuit))
        FeedbackMaterialWindow.registerRetainedForTesting(winQ)
        openedWindows.append(winQ.window!)
        XCTAssertTrue(waitUntil { winQ.hasCompletedInitialSpillProbeForTesting && winQ.sampleTextForTesting == qOrig })
        _ = try writeSpillFixture(in: spillDir, filename: qURL.lastPathComponent, sampleText: qExt)

        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchID)
        let qExp = expectation(description: "quit verification done")
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 4.0) { _ in
            qExp.fulfill()
        }
        wait(for: [qExp], timeout: 5.0)
        let qTexts = spillJSONFiles(in: spillDir, for: incQuit.id).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(qTexts.contains(where: { $0.contains("QUIT_ORIG_") }), "H24-11: Quit must preserve editor's original copy")
        XCTAssertTrue(qTexts.contains(where: { $0.contains("QUIT_EXTERNAL_") }), "H24-11: Quit must preserve externally replaced copy")
    }

    // MARK: - H24-12 (P2): Failed sibling cleanup is visible, retryable, and counted in quota

    @MainActor
    func testH24_12_FailedSiblingCleanupRemainsVisibleAndCountedInQuotaUntilRemoved() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-12", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-12")
        let v1Body = "V1_DEBT_" + String(repeating: "1", count: 900)
        let v2Body = "V2_NEW_" + String(repeating: "2", count: 900)
        let oldURL = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: v1Body)
        let oldSize = try Data(contentsOf: oldURL).count
        // Budget fits 2 copies (oldSize + v2), NOT 3 copies!
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = oldSize * 2 + 500

        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.sampleTextForTesting == v1Body })

        var throwOnRemove = true
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            if throwOnRemove {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.removeItem(at: url)
        }

        win.setSourceTextForTesting(v2Body)
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil { !win.isSpillSaveInFlightForTesting })
        XCTAssertTrue(win.hasPendingSiblingCleanupForTesting, "H24-12: Failed sibling retirement must record visible cleanup debt")
        XCTAssertTrue(FeedbackMaterialWindow.pendingSiblingCleanupFilenames(for: inc.id).contains(oldURL.lastPathComponent))

        // Verify a 3rd incident exceeding quota alongside BOTH files is blocked!
        let incOther = ErrorIncident(kind: .renderer, source: .app, stage: "h24-12-other")
        let winOther = FeedbackMaterialWindow(IncidentDraft(incOther))
        openedWindows.append(winOther.window!)
        XCTAssertTrue(waitUntil { winOther.hasCompletedInitialSpillProbeForTesting })
        var quotaAlertShown = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            quotaAlertShown = true
            return .keepOpen
        }
        winOther.setSourceTextForTesting("OTHER_" + String(repeating: "O", count: 900))
        XCTAssertFalse(winOther.windowShouldClose(winOther.window!))
        XCTAssertTrue(waitUntil { !winOther.isSpillSaveInFlightForTesting && quotaAlertShown },
                      "H24-12: Subsequent quota accounting must include BOTH committed replacement and unremoved predecessor")

        // Retry targeted cleanup without republishing -> clears debt cleanly!
        throwOnRemove = false
        let cleanupExp = expectation(description: "cleanup retried")
        FeedbackMaterialWindow.retryPendingSiblingCleanup(for: inc.id) { ok in
            XCTAssertTrue(ok)
            cleanupExp.fulfill()
        }
        wait(for: [cleanupExp], timeout: 3.0)
        XCTAssertFalse(win.hasPendingSiblingCleanupForTesting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
    }

    // MARK: - H24-13 (P2): Removing one redundant manual copy still allows clean quit

    @MainActor
    func testH24_13_MissingRedundantManualCopyAllowsCleanQuitWhenSecondSurvives() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-13", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-13")
        let body = "REDUNDANT_RESCUE_" + String(repeating: "M", count: 300)
        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting(body)

        let copy1 = isolation.rootDirectory.appendingPathComponent("h24-13-copy1.md")
        let copy2 = isolation.rootDirectory.appendingPathComponent("h24-13-copy2.md")
        win.savePlainTextDestinationProviderForTesting = { copy1 }
        let s1 = expectation(description: "copy1 saved")
        win.savePlainTextDraftForTesting { ok in XCTAssertTrue(ok); s1.fulfill() }
        wait(for: [s1], timeout: 3.0)

        win.savePlainTextDestinationProviderForTesting = { copy2 }
        let s2 = expectation(description: "copy2 saved")
        win.savePlainTextDraftForTesting { ok in XCTAssertTrue(ok); s2.fulfill() }
        wait(for: [s2], timeout: 3.0)

        // Remove copy1, keep copy2, and force spill failure -> quit MUST still succeed cleanly!
        try FileManager.default.removeItem(at: copy1)
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }

        let batch1 = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        let q1 = expectation(description: "quit with copy2 surviving")
        var q1OK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batch1, timeout: 3.0) { ok in
            q1OK = ok
            q1.fulfill()
        }
        wait(for: [q1], timeout: 4.0)
        XCTAssertEqual(q1OK, true, "H24-13: Surviving copy2 must approve clean quit even after copy1 is removed")

        // Negative control: remove copy2 too -> quit MUST warn!
        try FileManager.default.removeItem(at: copy2)
        let batch2 = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        let q2 = expectation(description: "quit with both copies removed")
        var q2OK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batch2, timeout: 3.0) { ok in
            q2OK = ok
            q2.fulfill()
        }
        wait(for: [q2], timeout: 4.0)
        XCTAssertEqual(q2OK, false, "H24-13: Removing the last surviving copy must require spill or quit warning")
    }

    // MARK: - H24-14 (P2): Late completion after discard and dealloc never restores quit warning

    @MainActor
    func testH24_14_LateCompletionAfterDiscardAndDeallocNeverRestoresQuitWarning() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-14", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 128 * 1024
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.06

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-14")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 3.0)
            throw CocoaError(.fileWriteOutOfSpace)
        }
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in .discardAndClose }

        do {
            let win = FeedbackMaterialWindow(IncidentDraft(inc))
            FeedbackMaterialWindow.registerRetainedForTesting(win)
            XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
            win.setSourceTextForTesting("DISCARDED_" + String(repeating: "D", count: 300))
            XCTAssertFalse(win.windowShouldClose(win.window!))
            XCTAssertEqual(entered.wait(timeout: .now() + 3.0), .success)
            XCTAssertTrue(waitUntil(timeout: 2.0) { win.isClosedForTesting })
        }
        // Controller is now deallocated and discard cleared unresolved failure.
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures)

        // Release late superseded writer -> MUST NOT restore quit warning!
        release.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                       "H24-14: Late completion for already-settled token must never restore quit warning")
    }

    // MARK: - H24-15 (P2): Stalled parent discard unlocks rescue actions on cancelled quit and protects newer edits

    @MainActor
    func testH24_15_StalledParentDiscardUnlocksOnCancelledQuitAndFencesLateCallback() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-15", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "INITIAL_NOTES_H24_15"
        let oldID = store.trackingIncident.id
        _ = try writeSpillFixture(in: spillDir, filename: "\(oldID.uuidString).json", sampleText: "SPILL_H24_15")
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(oldID)

        let enteredEnum = DispatchSemaphore(value: 0)
        let releaseEnum = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { dir in
            enteredEnum.signal()
            _ = releaseEnum.wait(timeout: .now() + 3.0)
            let urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            return urls.filter { $0.pathExtension == "json" }.map { ($0, Date(), 200) }
        }

        var finishCallCount = 0
        var finishResult: Bool?
        store.discardCurrentDraft { ok in
            finishCallCount += 1
            finishResult = ok
        }
        XCTAssertTrue(store.isDiscardingDraft)
        XCTAssertEqual(enteredEnum.wait(timeout: .now() + 3.0), .success)

        // Simulate user cancelling Quit while parent discard is stalled!
        store.thawAfterCancelledTermination()
        XCTAssertFalse(store.isDiscardingDraft, "H24-15: Cancelling quit must unlock parent report controls")
        XCTAssertNotNil(store.discardMaterialsFailure, "H24-15: Unresolved discard status must be explicit")
        XCTAssertEqual(finishCallCount, 1)
        XCTAssertEqual(finishResult, false)

        // User makes a new edit and copies report while old discard is still blocked!
        store.notes = "NEWER_EDITED_NOTES_AFTER_THAW"
        var copiedText: String?
        XCTAssertTrue(store.copyReport(using: { copiedText = $0; return true }))
        XCTAssertTrue(copiedText?.contains("NEWER_EDITED_NOTES_AFTER_THAW") == true)

        // Release old discard callback -> MUST NOT clear newer edits or fire completion twice!
        releaseEnum.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(store.notes, "NEWER_EDITED_NOTES_AFTER_THAW", "H24-15: Late discard callback must never clear newer edits")
        XCTAssertEqual(finishCallCount, 1)
    }

    // MARK: - H24-16 (P2): Abandoned spill worker slots release on drain and single queue rotates once

    @MainActor
    func testH24_16_SpillWorkerSlotsReleaseOnDrainAndSingleStalledQueueRotatesOnce() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-16", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.05

        // Stall and release 4 probes sequentially -> abandoned count returns to 0 after each drains!
        for i in 0..<4 {
            let enter = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
                enter.signal()
                _ = release.wait(timeout: .now() + 3.0)
                return []
            }
            let win = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app, stage: "h24-16-\(i)")))
            openedWindows.append(win.window!)
            XCTAssertEqual(enter.wait(timeout: .now() + 2.0), .success)
            XCTAssertTrue(waitUntil(timeout: 2.0) { win.hasCompletedInitialSpillProbeForTesting })
            release.signal()
            XCTAssertTrue(waitUntil(timeout: 2.0) { FeedbackMaterialWindow.abandonedSpillWorkerCountForTesting == 0 },
                          "H24-16: Abandoned spill worker slot \(i) must release when drained")
        }

        // Stall a 5th probe and verify another incident still makes progress on the rotated queue!
        let enter5 = DispatchSemaphore(value: 0)
        let release5 = DispatchSemaphore(value: 0)
        var blockFifth = true
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            if blockFifth {
                blockFifth = false
                enter5.signal()
                _ = release5.wait(timeout: .now() + 3.0)
            }
            return []
        }
        let win5 = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app, stage: "h24-16-5")))
        openedWindows.append(win5.window!)
        XCTAssertEqual(enter5.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win5.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(FeedbackMaterialWindow.abandonedSpillWorkerCountForTesting, 1)

        // 6th incident MUST complete immediately on the fresh rotated worker while 5th is still blocked!
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 1.0
        let win6 = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app, stage: "h24-16-6")))
        openedWindows.append(win6.window!)
        XCTAssertTrue(waitUntil(timeout: 2.0) { win6.hasCompletedInitialSpillProbeForTesting && !win6.hasProtectedUnreadableSpillForTesting },
                      "H24-16: Fresh incident must make progress after 4 prior temporary stalls drained")
        release5.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { FeedbackMaterialWindow.abandonedSpillWorkerCountForTesting == 0 })
    }

    // MARK: - H24-17 (P2): Superseded resource validation neither cancels B's deferred close nor double-completes A

    @MainActor
    func testH24_17_SupersededResourceValidationPreservesNewerDeferredCloseAndSettlesOnce() throws {
        let docDir = isolation.rootDirectory.appendingPathComponent("h24-17-doc", isDirectory: true)
        try FileManager.default.createDirectory(at: docDir, withIntermediateDirectories: true)
        let mdURL = docDir.appendingPathComponent("doc.md")
        let imgA = docDir.appendingPathComponent("a.png")
        let imgB = docDir.appendingPathComponent("b.png")
        try "![a](a.png) ![b](b.png)".write(to: mdURL, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgA)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgB)

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h24-17")
        let draft = IncidentDraft(inc)
        draft.materialContext = FeedbackMaterialContext(
            document: "![a](a.png) ![b](b.png)",
            sample: nil,
            originalURL: mdURL,
            provenance: "selected-at-report-time",
            mode: "document"
        )
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.06
        let win = FeedbackMaterialWindow(draft)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        let enteredA = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        var completionsA = 0
        win.applyResourceSelectionAsync([imgA], validator: { _, _, _, _ in
            enteredA.signal()
            _ = releaseA.wait(timeout: .now() + 3.0)
            return true
        }) { _ in
            completionsA += 1
        }
        XCTAssertEqual(enteredA.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 2.0) { completionsA == 1 && !win.isValidatingResources })

        // Start validation B with longer timeout and request close while B is pending!
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 2.0
        let enteredB = DispatchSemaphore(value: 0)
        let releaseB = DispatchSemaphore(value: 0)
        var completionsB = 0
        win.applyResourceSelectionAsync([imgB], validator: { _, _, _, _ in
            enteredB.signal()
            _ = releaseB.wait(timeout: .now() + 3.0)
            return true
        }) { ok in
            XCTAssertTrue(ok)
            completionsB += 1
        }
        XCTAssertEqual(enteredB.wait(timeout: .now() + 2.0), .success)
        XCTAssertFalse(win.windowShouldClose(win.window!))

        // Release stale A BEFORE B finishes!
        releaseA.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(completionsA, 1, "H24-17: Timed-out validation A must settle at most once")

        // Now finish B -> deferred close MUST still resume and close the window!
        releaseB.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { completionsB == 1 && win.isClosedForTesting },
                      "H24-17: Stale A callback must not cancel B's deferred close")
        XCTAssertEqual(completionsA, 1)
    }

    // MARK: - H24-18 (P2): Failed report spills persist index, reconcile on launch, and expose cleanup errors

    @MainActor
    func testH24_18_FailedReportSpillsReconcileOnLaunchAndExposeRemovalFailures() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-18-spill", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store1.notes = "PERSISTED_FAILED_REPORT_H24_18"
        let expectedPayload = store1.fullReport
        let saveFail = expectation(description: "first save failed and spilled")
        store1.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { ok in XCTAssertFalse(ok); saveFail.fulfill() }
        )
        wait(for: [saveFail], timeout: 3.0)
        let spilledEntry = try XCTUnwrap(store1.failedReportSaves.first)
        XCTAssertNotNil(spilledEntry.spilledSnapshotURL)

        // Also seed an unindexed orphan spill file that fails deletion!
        let orphanURL = spillDir.appendingPathComponent("failed-save-orphan-test.md")
        try Data("ORPHAN_BYTES".utf8).write(to: orphanURL, options: .atomic)
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = { url in
            if url.lastPathComponent == orphanURL.lastPathComponent {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.removeItem(at: url)
        }

        // Reconstruct fresh store (simulating restart) and reconcile!
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let reconExp = expectation(description: "reconciled on launch")
        store2.reconcilePersistedFailedSavesOnLaunch {
            reconExp.fulfill()
        }
        wait(for: [reconExp], timeout: 3.0)

        let restored = try XCTUnwrap(store2.failedReportSaves.first(where: { $0.id == spilledEntry.id }),
                                     "H24-18: Indexed failed save must be recovered after restart")
        let copyExp = expectation(description: "copied recovered snapshot")
        var copiedText: String?
        _ = store2.copyFailedReportSnapshot(restored.id, using: { copiedText = $0; return true }) { ok in
            XCTAssertTrue(ok)
            copyExp.fulfill()
        }
        wait(for: [copyExp], timeout: 3.0)
        XCTAssertEqual(copiedText, expectedPayload)
        XCTAssertTrue(store2.failedSpillCleanupURLs.contains(where: { $0.lastPathComponent == orphanURL.lastPathComponent }),
                      "H24-18: Failed orphan spill deletion must be surfaced instead of silently ignored")
    }

    // MARK: - H24-19 (P2): Repeated failed save refreshes unreadable spill (visible and overflow)

    @MainActor
    func testH24_19_RepeatedFailedSaveRefreshesUnreadableSpillKeepingStableID() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-19-spill", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "REFRESH_TARGET_BODY"
        let expected = store.fullReport

        let f1 = expectation(description: "first failure")
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("f1.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _ in f1.fulfill() }
        )
        wait(for: [f1], timeout: 3.0)
        let entry1 = try XCTUnwrap(store.failedReportSaves.first)
        let oldSpillURL = try XCTUnwrap(entry1.spilledSnapshotURL)

        // Delete the spill file behind the store's back so the old reference is unreadable!
        try FileManager.default.removeItem(at: oldSpillURL)

        // Trigger identical second save failure -> MUST keep stable ID and refresh bytes!
        let f2 = expectation(description: "second identical failure")
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("f2.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _ in f2.fulfill() }
        )
        wait(for: [f2], timeout: 3.0)
        XCTAssertEqual(store.allFailedReportSaves.count, 1)
        let refreshed = try XCTUnwrap(store.failedReportSaves.first)
        XCTAssertEqual(refreshed.id, entry1.id, "H24-19: Stable recovery ID must be preserved")

        let copyExp = expectation(description: "copy refreshed entry")
        var copied: String?
        _ = store.copyFailedReportSnapshot(refreshed.id, using: { copied = $0; return true }) { ok in
            XCTAssertTrue(ok)
            copyExp.fulfill()
        }
        wait(for: [copyExp], timeout: 3.0)
        XCTAssertEqual(copied, expected, "H24-19: Copy must return exact refreshed bytes after replacing unreadable spill")
    }

    // MARK: - H24-20 (P2): Spilling and reloading failed reports never block MainActor

    @MainActor
    func testH24_20_FailedReportSpillWriteAndReadKeepMainActorResponsive() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h24-20-spill", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let flagLock = NSLock()
        var writerEnteredFlag = false
        let releaseWriter = DispatchSemaphore(value: 0)
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = { data, dest in
            flagLock.withLock { writerEnteredFlag = true }
            _ = releaseWriter.wait(timeout: .now() + 3.0)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest, options: .atomic)
        }

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "OFF_MAIN_SPILL_PAYLOAD"
        let expected = store.fullReport

        let failExp = expectation(description: "save failed")
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail20.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _ in failExp.fulfill() }
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { flagLock.withLock { writerEnteredFlag } })

        // While spill writer is blocked, MainActor MUST remain responsive for independent actions!
        var sentinelRan = false
        DispatchQueue.main.async { sentinelRan = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { sentinelRan }, "H24-20: Suspended spill writer must NOT block main queue")

        releaseWriter.signal()
        wait(for: [failExp], timeout: 3.0)
        let entry = try XCTUnwrap(store.failedReportSaves.first)

        // Now suspend reader and verify MainActor stays responsive during copyFailedReportSnapshot!
        var readerEnteredFlag = false
        let releaseReader = DispatchSemaphore(value: 0)
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            flagLock.withLock { readerEnteredFlag = true }
            _ = releaseReader.wait(timeout: .now() + 3.0)
            return try Data(contentsOf: url)
        }
        let copyDone = expectation(description: "async copy finished")
        var copied: String?
        _ = store.copyFailedReportSnapshot(entry.id, using: { copied = $0; return true }) { ok in
            XCTAssertTrue(ok)
            copyDone.fulfill()
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { flagLock.withLock { readerEnteredFlag } })
        var sentinel2 = false
        DispatchQueue.main.async { sentinel2 = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { sentinel2 }, "H24-20: Suspended spill reader must NOT block main queue")
        releaseReader.signal()
        wait(for: [copyDone], timeout: 3.0)
        XCTAssertEqual(copied, expected)
    }

    // MARK: - H24-21 (P2): Generated diagnostics update keeps Copy Link valid and working

    @MainActor
    func testH24_21_GeneratedDiagnosticsRefreshesBrowserFallbackSoCopyLinkWorks() {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let followUp = FeedbackFollowUpController(
            file: isolation.rootDirectory.appendingPathComponent("h24-21-fu.json"),
            openURL: { _ in false },
            defaults: isolation.defaults
        )
        let token = store.applyGeneratedDiagnostics("BASE_DIAG")
        store.notes = "Issue notes"
        XCTAssertFalse(store.openGitHubReport(followUp: followUp, using: { _ in false }))
        XCTAssertNotNil(store.visibleOperationActionFailure)

        // Complete async Quick Look summary -> Copy Link MUST work and include updated link!
        store.appendAsyncDiagnosticsIfUnedited(
            "\n- ql-check: ok",
            expectingBase: "BASE_DIAG",
            incidentID: token.incidentID,
            generation: token.generation
        )
        XCTAssertNotNil(store.visibleOperationActionFailure)
        var copiedURL: String?
        XCTAssertTrue(store.copyOperationActionFailureLink(using: { copiedURL = $0; return true }),
                      "H24-21: Visible Copy Link must never silently do nothing after generated diagnostics arrive")
        XCTAssertNotNil(copiedURL)
    }

    // MARK: - H24-22 (P2): Fallback snapshot save distinguishes earlier snapshot A from newer edits B

    @MainActor
    func testH24_22_FallbackSnapshotSaveMarksEarlierSnapshotWarningWhenDraftChanged() {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "NOTES_A"
        let frozenA = store.fullReport
        XCTAssertFalse(store.copyReport(using: { _ in false }))
        XCTAssertEqual(store.visibleOperationActionFailure?.kind, .copy)

        // Edit live draft to B before invoking fallback snapshot save!
        store.notes = "NOTES_B_NEWER"
        var written: String?
        let done = expectation(description: "snapshot saved")
        store.saveOperationActionFailureSnapshot(
            to: isolation.rootDirectory.appendingPathComponent("h24-22.md"),
            writer: { content, _ in written = content },
            completion: { ok in XCTAssertTrue(ok); done.fulfill() }
        )
        wait(for: [done], timeout: 3.0)
        XCTAssertEqual(written, frozenA)
        XCTAssertEqual(store.statusKey, "Saved an earlier snapshot of your report. Save again to include your latest edits.",
                       "H24-22: Fallback snapshot save must NOT mark newer edits B as saved")
    }

    // MARK: - H24-23 (P2): Missing attachment transitions Delete retry out of Refresh loop

    @MainActor
    func testH24_23_MissingAttachmentTransitionsDeleteRetryToOpenGitHubIssues() async throws {
        let incident = ErrorIncident(kind: .renderer, source: .app, stage: "h24-23")
        let key = String(repeating: "a", count: 64)
        let job = FeedbackAttachmentJob(
            incident: incident,
            notes: "n",
            includeDiagnostics: false,
            document: "doc",
            displayName: "sample.md",
            fingerprint: String(repeating: "1", count: 64),
            key: key,
            receipt: nil,
            sharePublic: false
        )
        var scanJobs: [FeedbackAttachmentJob] = [job]
        let controller = FeedbackFollowUpController(
            file: isolation.rootDirectory.appendingPathComponent("h24-23.json"),
            openURL: { _ in true },
            defaults: isolation.defaults,
            attachmentJobsProvider: { scanJobs }
        )
        controller.revokeAttachmentProviderForTesting = { _, _, _ in .pendingConfirmation }
        XCTAssertEqual(controller.attachmentJobs.count, 1)

        // Trigger pendingConfirmation delete failure -> creates row-level .retryDeleteAttachment failure
        controller.deleteAttachmentJob(job)
        let hasRetryDelete = await waitUntilAsync {
            controller.scopedFailures[.attachmentDelete(incident.id, key)]?.primaryAction == .retryDeleteAttachment
        }
        XCTAssertTrue(hasRetryDelete)

        // Remove local row and run explicit refresh -> banner MUST transition to .openGitHubIssuesPage without re-invoking revoke!
        var revokeCountAfter = 0
        controller.revokeAttachmentProviderForTesting = { _, _, _ in
            revokeCountAfter += 1
            return .pendingConfirmation
        }
        scanJobs = []
        controller.reloadAttachmentJobs(explicitRefresh: true)
        let jobsCleared = await waitUntilAsync { controller.attachmentJobs.isEmpty }
        XCTAssertTrue(jobsCleared)

        // Explicit rescan with confirmed missing local row transitions retryDeleteAttachment -> openGitHubIssuesPage!
        let transitioned = await waitUntilAsync {
            controller.orderedBannerFailures.contains(where: { $0.primaryAction == .openGitHubIssuesPage })
        }
        XCTAssertTrue(transitioned, "H24-23: Confirmed missing attachment must advance retryDeleteAttachment to Open GitHub Issues")
        XCTAssertEqual(revokeCountAfter, 0, "H24-23: Must never re-submit revoke for missing attachment")
    }

    // MARK: - H24-24 (P2): Review started during in-flight deletion is blocked for A while B opens

    @MainActor
    func testH24_24_ReviewBlockedWhileDeletingSameAttachmentAndReEnabledOnFailure() async throws {
        let incA = ErrorIncident(kind: .renderer, source: .app, stage: "h24-24-a")
        let incB = ErrorIncident(kind: .renderer, source: .app, stage: "h24-24-b")
        let keyA = String(repeating: "a", count: 64)
        let keyB = String(repeating: "b", count: 64)
        let jobA = FeedbackAttachmentJob(incident: incA, notes: "a", includeDiagnostics: false, document: "A", displayName: "a.md", fingerprint: String(repeating: "1", count: 64), key: keyA, receipt: nil, sharePublic: false)
        let jobB = FeedbackAttachmentJob(incident: incB, notes: "b", includeDiagnostics: false, document: "B", displayName: "b.md", fingerprint: String(repeating: "2", count: 64), key: keyB, receipt: nil, sharePublic: false)

        let controller = FeedbackFollowUpController(
            file: isolation.rootDirectory.appendingPathComponent("h24-24.json"),
            openURL: { _ in true },
            defaults: isolation.defaults,
            attachmentJobsProvider: { [jobA, jobB] }
        )
        controller.attachmentMetadataLoaderForTesting = { id in
            id == incA.id ? jobA : (id == incB.id ? jobB : nil)
        }
        var shownIncidentIDs: [UUID] = []
        controller.showReviewedDraftHandler = { draft in
            shownIncidentIDs.append(draft.incident.id)
        }
        var revokeEntered = false
        var resumeRevoke: CheckedContinuation<FeedbackAttachmentRevokeOutcome, Error>?
        controller.revokeAttachmentProviderForTesting = { _, _, _ in
            revokeEntered = true
            return try await withCheckedThrowingContinuation { cont in
                resumeRevoke = cont
            }
        }
        XCTAssertEqual(controller.attachmentJobs.count, 2)

        controller.deleteAttachmentJob(jobA)
        let entered = await waitUntilAsync { revokeEntered && resumeRevoke != nil }
        XCTAssertTrue(entered)

        // While A is deleting: A MUST be blocked from review, B MUST open normally!
        let reviewAExp = expectation(description: "review A blocked")
        var aOutcome: AttachmentReviewOutcome?
        controller.reviewAttachmentJobWithOutcome(jobA) { outcome in aOutcome = outcome; reviewAExp.fulfill() }
        await fulfillment(of: [reviewAExp], timeout: 2.0)
        XCTAssertNotEqual(aOutcome, .opened, "H24-24: Review of deleting attachment A must be blocked")
        XCTAssertFalse(shownIncidentIDs.contains(incA.id))

        let reviewBExp = expectation(description: "review B opens")
        var bOutcome: AttachmentReviewOutcome?
        controller.reviewAttachmentJobWithOutcome(jobB) { outcome in bOutcome = outcome; reviewBExp.fulfill() }
        await fulfillment(of: [reviewBExp], timeout: 2.0)
        XCTAssertEqual(bOutcome, .opened)
        XCTAssertTrue(shownIncidentIDs.contains(incB.id))

        // Fail revoke -> A becomes reviewable again!
        resumeRevoke?.resume(throwing: URLError(.timedOut))
        resumeRevoke = nil
        let aDeleteFinished = await waitUntilAsync { !controller.isDeletingAttachment(jobA) }
        XCTAssertTrue(aDeleteFinished)
        let reviewA2 = expectation(description: "review A after failed delete")
        var a2Outcome: AttachmentReviewOutcome?
        controller.reviewAttachmentJobWithOutcome(jobA) { outcome in a2Outcome = outcome; reviewA2.fulfill() }
        await fulfillment(of: [reviewA2], timeout: 2.0)
        XCTAssertEqual(a2Outcome, .opened, "H24-24: Recoverable revoke failure must re-enable review for A")
    }

    // MARK: - H24-25 (P2): Opting out during initial history load removes loaded issue notifications

    @MainActor
    func testH24_25_OptingOutDuringInitialHistoryLoadRetiresLoadedIssueNotifications() async throws {
        let storeFile = isolation.rootDirectory.appendingPathComponent("h24-25.json")
        let inc = UUID()
        var seedState = FeedbackFollowUpState()
        seedState.register(incident: inc, date: Date(timeIntervalSince1970: 1_700_000_000))
        let issue = FeedbackIssue(number: 425, title: "Loaded issue", body: "", author: "u", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        try seedState.associate(incident: inc, candidates: [issue], manual: true)
        seedState.merge(number: 425, replies: [FeedbackReply(id: 9001, author: "maintainer", body: "Reply", createdAt: Date(timeIntervalSince1970: 1_700_000_010))], compact: false)
        try seedState.save(to: storeFile)
        isolation.defaults.set(true, forKey: "feedback.followReplies")

        let enteredHook = DispatchSemaphore(value: 0)
        let releaseHook = DispatchSemaphore(value: 0)
        var removedIdentifiers: [String] = []

        let controller = FeedbackFollowUpController(
            file: storeFile,
            openURL: { _ in true },
            defaults: isolation.defaults,
            deferInitialLoad: true,
            beforeInitialLoadHook: {
                enteredHook.signal()
                _ = releaseHook.wait(timeout: .now() + 3.0)
            }
        )
        controller.notificationRemover = { ids in
            removedIdentifiers.append(contentsOf: ids)
        }
        XCTAssertEqual(enteredHook.wait(timeout: .now() + 2.0), .success)

        // Disable checks while initial load is blocked!
        controller.enable(false)
        releaseHook.signal()
        let removedLoaded = await waitUntilAsync { removedIdentifiers.contains("issue-425") }
        XCTAssertTrue(removedLoaded,
                      "H24-25: Opting out during initial history load must reconcile and remove loaded issue notification; got \(removedIdentifiers)")
    }

    // MARK: - H24-26 (P2): Rate limit at resumed discovery boundary check persists tentative batch and rotates

    @MainActor
    func testH24_26_RateLimitAtDiscoveryPostCheckPersistsTentativeProgressAndRotates() async throws {
        let storeFile = isolation.rootDirectory.appendingPathComponent("h24-26.json")
        let id1 = UUID()
        let id2 = UUID()
        var st = FeedbackFollowUpState()
        st.register(incident: id1, date: Date(timeIntervalSince1970: 1_700_000_000))
        st.register(incident: id2, date: Date(timeIntervalSince1970: 1_700_000_005))
        st.updateDiscoveryProgress(
            incident: id1,
            progress: FeedbackDiscoveryProgress(
                sinceISO: "2023-11-14T22:13:19Z",
                nextPage: 2,
                matchedIssues: [],
                ambiguous: false,
                overLimit: false,
                firstIssueNumber: 100,
                firstIssueUpdatedAt: "2023-11-15T00:00:10Z",
                lastPageLastIssueNumber: 100,
                lastPageLastIssueUpdatedAt: "2023-11-15T00:00:10Z",
                scanGeneration: 1,
                perPage: 1
            )
        )
        st.updateDiscoveryProgress(
            incident: id2,
            progress: FeedbackDiscoveryProgress(
                sinceISO: "2023-11-14T22:13:25Z",
                nextPage: 2,
                matchedIssues: [],
                ambiguous: false,
                overLimit: false,
                firstIssueNumber: 200,
                firstIssueUpdatedAt: "2023-11-15T00:00:20Z",
                lastPageLastIssueNumber: 200,
                lastPageLastIssueUpdatedAt: "2023-11-15T00:00:20Z",
                scanGeneration: 1,
                perPage: 1
            )
        )
        try st.save(to: storeFile)
        isolation.defaults.set(true, forKey: "feedback.followReplies")

        let lock = NSLock()
        var clockNow = Date(timeIntervalSince1970: 1_700_001_000)
        var callIndex = 0
        R24MockURLProtocol.handler = { req in
            let n = lock.withLock { () -> Int in callIndex += 1; return callIndex }
            let urlStr = req.url?.absoluteString ?? ""
            if urlStr.contains("22:13:25") || urlStr.contains("22%3A13%3A25") {
                let p1 = #"[{"number":200,"title":"P1-2","body":"unrelated","user":{"login":"u"},"created_at":"2023-11-15T00:00:00Z","updated_at":"2023-11-15T00:00:20Z"}]"#
                let p2 = #"[{"number":201,"title":"Match2","body":"Incident: \#(id2.uuidString)","user":{"login":"u"},"created_at":"2023-11-15T00:00:00Z","updated_at":"2023-11-15T00:00:19Z"}]"#
                let page = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value.flatMap(Int.init) ?? 1
                return page == 1
                    ? (200, nil, ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?since=2023-11-14T22:13:25Z&per_page=1&page=2>; rel=\"next\""], Data(p1.utf8))
                    : (200, nil, ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?since=2023-11-14T22:13:25Z&per_page=1&page=1>; rel=\"prev\""], Data(p2.utf8))
            }
            let p1 = #"[{"number":100,"title":"P1","body":"unrelated","user":{"login":"u"},"created_at":"2023-11-15T00:00:00Z","updated_at":"2023-11-15T00:00:10Z"}]"#
            let p2 = #"[{"number":101,"title":"Match1","body":"Incident: \#(id1.uuidString)","user":{"login":"u"},"created_at":"2023-11-15T00:00:00Z","updated_at":"2023-11-15T00:00:09Z"}]"#
            // Call 1: page 1 precheck OK; Call 2: final resumed page 2 OK (rel="prev" only -> hasMore=false); Call 3: page 1 post-check 429 rate limited!
            if n == 1 {
                return (200, nil, ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?since=2023-11-14T22:13:19Z&per_page=1&page=2>; rel=\"next\""], Data(p1.utf8))
            } else if n == 2 {
                return (200, nil, ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?since=2023-11-14T22:13:19Z&per_page=1&page=1>; rel=\"prev\""], Data(p2.utf8))
            } else {
                return (429, nil, ["Retry-After": "10"], Data("{}".utf8))
            }
        }

        let controller = FeedbackFollowUpController(
            file: storeFile,
            session: makeMockSession(),
            openURL: { _ in true },
            now: { lock.withLock { clockNow } },
            defaults: isolation.defaults
        )
        controller.discoveryMaxPagesPerBatchForTesting = 5
        controller.refresh(force: true)
        let refreshed = await waitUntilAsync { !controller.isRefreshingForTesting }
        XCTAssertTrue(refreshed)

        let report1 = try XCTUnwrap(controller.state.reports.first(where: { $0.incident == id1 }))
        XCTAssertNil(report1.issue, "H24-26: Must NOT prematurely associate before post-check verifies boundary")
        XCTAssertEqual(report1.discoveryProgress?.pendingBoundaryPage, 1, "H24-26: Must persist pending boundary recheck page")

        // After cooldown, rotation MUST advance to sibling report2 and link Issue #201!
        lock.withLock { clockNow = clockNow.addingTimeInterval(30) }
        controller.refresh(force: true)
        let refreshed2 = await waitUntilAsync { !controller.isRefreshingForTesting }
        XCTAssertTrue(refreshed2)
        XCTAssertEqual(controller.state.reports.first(where: { $0.incident == id2 })?.issue?.number, 201,
                       "H24-26: After persisting tentative progress, cursor must rotate to sibling report2")
    }

    // MARK: - H24-27 (P2): Startup repair retains unresolved record while FluxMarkdown still owns .all

    func testH24_27_StartupRepairRetainsLedgerWhileFluxMarkdownOwnsAllWithoutOverwritingB() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h24-27-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = isolation.rootDirectory.appendingPathComponent("h24-27.lock")

        let fluxID = Bundle.main.bundleIdentifier ?? "com.xykong.Markdown"
        let uti = "net.daringfireball.markdown"
        let savedTriple: [String: String] = ["all": "com.example.editorA", "viewer": "com.example.editorA", "editor": "com.example.editorA"]
        let ledger: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "preEditorRoles": [uti: savedTriple],
            "editorsRestored": false,
            "orderSnapshot": ["hasOrder": false, "hasUserOrdered": false],
            "extensionPath": "",
        ]
        try JSONSerialization.data(withJSONObject: ledger).write(to: ledgerURL, options: .atomic)

        var wroteRoles: [(String, LSRolesMask, String)] = []
        let resolved = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            roleHandlersProvider: { type in
                if type == uti {
                    return QuickLookRegistration.EditorRoleHandlers(all: fluxID, viewer: "com.example.viewerB", editor: "com.example.editorA")
                }
                return QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
            },
            setRoleHandlerProvider: { type, role, bundleID in
                wroteRoles.append((type, role, bundleID))
                return noErr
            }
        )
        XCTAssertFalse(resolved, "H24-27: Active ledger MUST remain unresolved while FluxMarkdown still owns .all")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path), "H24-27: Unresolved ledger must NOT be retired")
        XCTAssertFalse(wroteRoles.contains(where: { $0.1 == .all }), "H24-27: Must NEVER execute broad .all write overwriting third-party viewer B")
    }

    // MARK: - H24-28 (P2): Common validation contract for default-editor snapshot capture and import

    func testH24_28_EditorStateCaptureAndImportShareValidationContract() throws {
        let singleComponent = "InvalidSingleComponent"
        let overlength = "com." + String(repeating: "a", count: 130) + ".app"
        let validID = "com.example.validEditor"

        XCTAssertFalse(QuickLookRegistration.isValidBundleIdentifier(singleComponent))
        XCTAssertFalse(QuickLookRegistration.isValidBundleIdentifier(overlength))
        XCTAssertTrue(QuickLookRegistration.isValidBundleIdentifier(validID))

        let capSingle = QuickLookRegistration.captureValidatedEditorState(current: { _ in singleComponent }, handlers: [])
        if case .unrepresentable(let types) = capSingle {
            XCTAssertFalse(types.isEmpty)
        } else {
            XCTFail("H24-28: Single-component handler must fail validation as unrepresentable")
        }

        let capLong = QuickLookRegistration.captureValidatedEditorState(current: { _ in overlength }, handlers: [])
        if case .unrepresentable(let types) = capLong {
            XCTAssertFalse(types.isEmpty)
        } else {
            XCTFail("H24-28: >128-byte handler must fail validation as unrepresentable")
        }

        let capValid = QuickLookRegistration.captureValidatedEditorState(current: { _ in validID }, handlers: [])
        if case .valid(let state) = capValid {
            let json = try JSONEncoder().encode(state)
            let decoded = try JSONDecoder().decode([String: String].self, from: json)
            XCTAssertTrue(QuickLookRegistration.validEditorState(decoded),
                          "H24-28: Every valid producer result must be accepted by repair validator")
        } else {
            XCTFail("Expected valid capture")
        }
        let msg = CLIErrorGuidance.formatUnrepresentableEditorState(invalidTypes: ["net.daringfireball.markdown"], languagePreference: "en")
        XCTAssertTrue(msg.contains("--repair-quicklook"))
    }

    // MARK: - H24-29 (P2): Persistent telemetry coordinator retains failure state after tab view release

    @MainActor
    func testH24_29_FailedTelemetryChangeSurvivesTabSwitchAndOffersRetry() {
        let telemetry = UsageTelemetry(directory: isolation.rootDirectory.appendingPathComponent("h24-29-telemetry", isDirectory: true))
        var pendingWriteCompletion: ((Bool) -> Void)?
        var presentedFailureCount = 0

        do {
            let controller = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .resolved(.enabled(installationID: "inst-24", disclosed: true)),
                writeCoordinator: .shared,
                writeEnabled: { _, completion in
                    pendingWriteCompletion = completion
                },
                presentFailure: { _, _ in
                    presentedFailureCount += 1
                }
            )
            controller.applyEnabled(false)
            XCTAssertTrue(UsageTelemetryWriteCoordinator.shared.isUpdating(for: telemetry))
        }
        // Transient tab controller is now released while write is still pending!
        pendingWriteCompletion?(false)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            UsageTelemetryWriteCoordinator.shared.failedWrite(for: telemetry) != nil
        }, "H24-29: Persistent coordinator must record failed disable request after transient controller deallocates")
        XCTAssertEqual(UsageTelemetryWriteCoordinator.shared.failedWrite(for: telemetry)?.requestedEnabled, false)
        XCTAssertEqual(presentedFailureCount, 1, "H24-29: Failure presenter must still fire even after tab controller deallocates")

        // Reopening the Appearance tab observes the unresolved failure immediately!
        let reopened = UsageTelemetrySettingController(telemetry: telemetry, writeCoordinator: .shared)
        XCTAssertEqual(reopened.lastFailedWrite?.requestedEnabled, false)
    }

    // MARK: - H24-30 (P2): Source mode bypasses stalled analysis limiter and exhausted read offers Choose Another File

    @MainActor
    func testH24_30_SourceRenderBypassesStalledAnalysisLimiterAndReadExhaustionOffersRecovery() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("h24-30.md")
        try "# Hello".write(to: mdURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        var renderedScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            renderedScripts.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()

        // Hold both image-analysis permits!
        let hold1 = DispatchSemaphore(value: 0)
        let hold2 = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let countLock = NSLock()
        var callCount = 0
        coord.renderAnalysisProviderForTesting = { _, _, _, _ in
            let n = countLock.withLock { () -> Int in callCount += 1; return callCount }
            if n == 1 { hold1.signal() } else if n == 2 { hold2.signal() }
            _ = release.wait(timeout: .now() + 3.0)
            return nil
        }
        coord.renderTimeoutForTesting = 0.05

        coord.render(
            webView: webView, content: "![a](a.png) 1", fileURL: mdURL, viewMode: .preview,
            appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296
        )
        XCTAssertEqual(hold1.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 1.5) { !webView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty })

        coord.render(
            webView: webView, content: "![b](b.png) 2", fileURL: mdURL, viewMode: .preview,
            appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296
        )
        XCTAssertEqual(hold2.wait(timeout: .now() + 2.0), .success)

        // Switching to Source mode MUST bypass the stalled image-analysis limiter and render immediately!
        renderedScripts.removeAll()
        coord.render(
            webView: webView, content: "SOURCE_ONLY_PAYLOAD", fileURL: mdURL, viewMode: .source,
            appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil(timeout: 1.5) { renderedScripts.contains(where: { $0.contains("SOURCE_ONLY_PAYLOAD") }) },
                      "H24-30: Source-mode render must bypass stalled filesystem analysis limiter")
        release.signal()
        release.signal()
    }

    // MARK: - H24-31 (P2): Late export success A never dismisses newer preflight failure notice B

    @MainActor
    func testH24_31_LateExportSuccessNeverDismissesNewerPreflightFailureNotice() throws {
        let mdURL = isolation.rootDirectory.appendingPathComponent("h24-31.md")
        try "# Test\n".write(to: mdURL, atomically: true, encoding: .utf8)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Test\n", fileURL: mdURL, appearanceMode: .light, resolvedTheme: "light")

        // Start PDF export A, release WebView capture early while holding destination commit!
        var finishPrintA: ((Bool) -> Void)?
        coord.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        coord.pdfPrintOperationRunnerWithCaptureHookForTesting = { _, ticket, onCaptureDone, done in
            onCaptureDone()
            finishPrintA = { ok in
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: ok ? .succeeded : .failed)
                done(ok)
            }
        }
        let pdfOutA = isolation.rootDirectory.appendingPathComponent("h24-31-a.pdf")
        coord.pdfSavePanelProviderForTesting = { _, fontSize, cb in cb(pdfOutA, fontSize) }
        coord.handleExportPDF()
        XCTAssertTrue(waitUntil { finishPrintA != nil && !coord.isExportingPDFForTesting })

        // Now fail a theme change so PDF export B fails preflight cleanly with a HIGHER attempt sequence!
        coord.themeJavaScriptEvaluatorForTesting = { _, cb in cb(nil, NSError(domain: "WKErrorDomain", code: 2)) }
        coord.render(
            webView: webView, content: "# Test\n", fileURL: mdURL, viewMode: .preview,
            appearanceMode: .dark, baseFontSize: 16, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: false, showCopyButtons: true, nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil { coord.isThemeSyncFailedForTesting })

        coord.handleExportPDF()
        XCTAssertTrue(waitUntil {
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .exportPDF })
        }, "Preflight failure notice for B must appear")

        // Finish earlier export A cleanly -> MUST NOT retire newer failure notice B!
        finishPrintA?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .exportPDF }),
            "H24-31: Earlier export A completing must NEVER dismiss newer preflight failure notice B"
        )
    }

    // MARK: - H24-32 (P2): Cross-file link clicks resolve in click order, never resolution order

    @MainActor
    func testH24_32_CrossFileLinkClicksEnforceClickOrderAcrossAsyncResolution() {
        let store = DocumentPositionStore.shared
        let targetPath = "/tmp/h24-32-target.md"
        let seq1 = DocumentPositionStore.nextArrivalSequence()
        let seq2 = DocumentPositionStore.nextArrivalSequence()
        XCTAssertGreaterThan(seq2, seq1)

        // Click 2 resolves FIRST!
        XCTAssertNotNil(store.setIfNewer(
            .anchor("heading-second"),
            for: URL(fileURLWithPath: targetPath),
            canonicalPath: targetPath,
            arrivalSequence: seq2
        ))
        XCTAssertTrue(store.isArrivalCurrent(seq2, forCanonicalPath: targetPath))

        // Delayed Click 1 finishes SECOND -> MUST be rejected!
        XCTAssertNil(store.setIfNewer(
            .anchor("heading-first"),
            for: URL(fileURLWithPath: targetPath),
            canonicalPath: targetPath,
            arrivalSequence: seq1
        ), "H24-32: Earlier click resolving late must not overwrite newer click's heading")
        XCTAssertFalse(store.isArrivalCurrent(seq1, forCanonicalPath: targetPath))

        let consumed = store.consume(for: URL(fileURLWithPath: targetPath))
        XCTAssertEqual(consumed, .anchor("heading-second"))
    }

    // MARK: - H24-33 (P2): Dropped-file batch settles on time and never cancels inline success

    @MainActor
    func testH24_33_DropBatchStaysResponsiveDoesNotCancelInlineSuccessAndSettlesOnce() {
        let urlA = isolation.rootDirectory.appendingPathComponent("a.md")
        let pA = Progress(totalUnitCount: 1)
        let pB = Progress(totalUnitCount: 1)
        var cancelledA = false
        var cancelledB = false
        pA.cancellationHandler = { cancelledA = true }
        pB.cancellationHandler = { cancelledB = true }

        let itemA = NSItemProvider()
        let itemB = NSItemProvider()
        let blockBReturn = DispatchSemaphore(value: 0)
        var openedURLs: [URL] = []
        var settlementCount = 0
        var failureCount = 0
        let batchDone = expectation(description: "drop batch settled on deadline")

        WelcomeView.resolveDroppedProviders(
            [itemA, itemB],
            timeout: 0.08,
            loader: { provider, handler in
                if provider === itemA {
                    // Synchronous inline success BEFORE returning Progress!
                    handler(urlA as NSURL, nil)
                    return pA
                } else {
                    // Stalls BEFORE returning Progress past the deadline!
                    _ = blockBReturn.wait(timeout: .now() + 2.0)
                    return pB
                }
            },
            completion: { urls, failures in
                settlementCount += 1
                openedURLs = urls
                failureCount = failures.count
                batchDone.fulfill()
            }
        )

        wait(for: [batchDone], timeout: 1.5)
        XCTAssertEqual(settlementCount, 1)
        XCTAssertEqual(openedURLs, [urlA])
        XCTAssertEqual(failureCount, 1)
        XCTAssertFalse(cancelledA, "H24-33: Inline successful provider A must NEVER be cancelled")

        blockBReturn.signal()
        XCTAssertTrue(waitUntil(timeout: 1.5) { cancelledB }, "H24-33: Late-bound timed-out provider B progress must cancel off-main")
    }

    // MARK: - H24-34 (P2): Ordered stderr writer prevents progress line from splitting final diagnostic

    func testH24_34_OrderedStderrWriterPreventsProgressFromSplittingFinalDiagnostic() throws {
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            if stderrPipe[0] >= 0 { Darwin.close(stderrPipe[0]) }
            if stderrPipe[1] >= 0 { Darwin.close(stderrPipe[1]) }
        }
        var captured = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(stderrPipe[0], &buf, buf.count)
                if n > 0 { captured.append(buf, count: n) } else { break }
            }
            readDone.signal()
        }

        let inURL = isolation.rootDirectory.appendingPathComponent("h24-34.md")
        let outURL = isolation.rootDirectory.appendingPathComponent("h24-34.pdf")
        try "# Test".write(to: inURL, atomically: true, encoding: .utf8)

        let exited = expectation(description: "cli exited")
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { _ in
            exited.fulfill()
        })
        exporter.terminalStderrFDForTesting = stderrPipe[1]
        exporter.terminalOutputGraceSecondsForTesting = 1.0

        // Queue a progress line and immediately trigger a long terminal failure report!
        exporter.writeProgressToStderrBestEffort("Rendering markdown…\n")
        exporter.emitFailureForTesting(
            message: "Error: print failed " + String(repeating: "X", count: 800) + " https://github.com/xykong/flux-markdown/issues/new\n",
            exitCode: 1
        )

        wait(for: [exited], timeout: 3.0)
        Darwin.close(stderrPipe[1])
        stderrPipe[1] = -1
        XCTAssertEqual(readDone.wait(timeout: .now() + 2.0), .success)

        let text = try XCTUnwrap(String(data: captured, encoding: .utf8), "H24-34: Captured stderr must be valid contiguous UTF-8")
        XCTAssertTrue(text.contains("https://github.com/xykong/flux-markdown/issues/new"),
                      "H24-34: Feedback URL must remain contiguous and unsplit by progress output")
    }

    // MARK: - H24-35 (P3): Shared TSV completeness rule & native window export confirmation

    @MainActor
    func testH24_35_SharedTSVCompletenessRuleAndWindowExportConfirmation() {
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVCompleteness(statusValue: ["tsvLimited": true], evaluationError: nil, byteTruncated: false),
            .limited
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVCompleteness(statusValue: ["tsvLimited": false], evaluationError: nil, byteTruncated: false),
            .complete
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVCompleteness(statusValue: ["tsvLimited": "bad"], evaluationError: nil, byteTruncated: false),
            .unknown
        )

        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        var confirmations: [(CLIErrorGuidance.TSVCompletenessStatus, FailureKind)] = []
        coordinator.tsvPartialExportConfirmationForTesting = { status, kind in
            confirmations.append((status, kind))
            return false // user cancelled after seeing disclosure
        }
        coordinator.setCommittedTSVCompletenessForTesting(.limited)
        XCTAssertFalse(coordinator.confirmTSVPartialExportForTesting(kind: .exportHTML).proceed)
        XCTAssertFalse(coordinator.confirmTSVPartialExportForTesting(kind: .exportPDF).proceed)
        XCTAssertEqual(confirmations.count, 2)
        XCTAssertEqual(confirmations[0].0, .limited)
        XCTAssertEqual(confirmations[1].0, .limited)

        // Complete TSV takes normal path without confirmation prompt!
        confirmations.removeAll()
        coordinator.setCommittedTSVCompletenessForTesting(.complete)
        XCTAssertTrue(coordinator.confirmTSVPartialExportForTesting(kind: .exportHTML).proceed)
        XCTAssertTrue(confirmations.isEmpty)
    }

    // MARK: - H24-36 (P3): Limited TSV stdout carries marker at byte 0 and partial stdout fails non-zero

    func testH24_36_LimitedTSVStdoutCarriesMarkerAtByteZeroAndRejectsPartialStdout() throws {
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            for fd in [stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] where fd >= 0 {
                Darwin.close(fd)
            }
        }

        let longDir = isolation.rootDirectory.appendingPathComponent(String(repeating: "d", count: 80), isDirectory: true)
        try FileManager.default.createDirectory(at: longDir, withIntermediateDirectories: true)
        let inURL = longDir.appendingPathComponent("input.tsv")
        let outURL = longDir.appendingPathComponent(String(repeating: "o", count: 140) + ".pdf")
        try "a\tb\n1\t2".write(to: inURL, atomically: true, encoding: .utf8)

        var stdoutChunkCalls = 0
        CLITerminalIO.writeChunkForTesting = { fd, ptr, len in
            if fd == stdoutPipe[1] {
                stdoutChunkCalls += 1
                if stdoutChunkCalls == 1 {
                    let first = min(len, 64)
                    return Darwin.write(fd, ptr, first)
                }
                errno = EPIPE
                return -1
            }
            return Darwin.write(fd, ptr, len)
        }

        var capturedStdout = Data()
        let stdoutReadDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(stdoutPipe[0], &buf, buf.count)
                if n > 0 { capturedStdout.append(buf, count: n) } else { break }
            }
            stdoutReadDone.signal()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while Darwin.read(stderrPipe[0], &buf, buf.count) > 0 {}
        }

        let exited = expectation(description: "limited tsv exited")
        var exitCode: Int32 = -1
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { code in
            exitCode = code
            exited.fulfill()
        })
        exporter.terminalStdoutFDForTesting = stdoutPipe[1]
        exporter.terminalStderrFDForTesting = stderrPipe[1]
        exporter.terminalOutputGraceSecondsForTesting = 0.5
        exporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvLimited": true],
            evaluationError: nil,
            byteTruncated: true,
            languagePreference: "en"
        )
        DispatchQueue.global(qos: .userInitiated).async {
            exporter.finishSuccessForTesting()
        }

        wait(for: [exited], timeout: 3.0)
        Darwin.close(stdoutPipe[1]); stdoutPipe[1] = -1
        Darwin.close(stderrPipe[1]); stderrPipe[1] = -1
        XCTAssertEqual(stdoutReadDone.wait(timeout: .now() + 2.0), .success)

        let stdoutStr = String(decoding: capturedStdout, as: UTF8.self)
        XCTAssertTrue(stdoutStr.hasPrefix("[LIMITED PREVIEW] "),
                      "H24-36: First stdout record must start with [LIMITED PREVIEW] marker; got: \(stdoutStr)")
        XCTAssertEqual(exitCode, 74, "H24-36: Partial stdout delivery on limited TSV must exit non-zero (74)")
    }

    // MARK: - H24-37 (P3): External-editor nonzero exit preserves safe code without leaking document path

    @MainActor
    func testH24_37_ExternalEditorNonzeroExitCapturesSafeErrorCodeWithoutDocumentPath() throws {
        let secretDir = isolation.rootDirectory.appendingPathComponent("PRIVATE_SECRET_FOLDER", isDirectory: true)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
        let mdURL = secretDir.appendingPathComponent("secret-doc.md")
        try "# Secret".write(to: mdURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Secret", fileURL: mdURL, appearanceMode: .light, resolvedTheme: "light")

        coord.externalEditorRunnerForTesting = { _, completion in
            completion(42, nil)
            return nil
        }
        coord.performOpenInExternalEditor()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !webView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty })
        let notice = try XCTUnwrap(webView.subviews.compactMap({ $0 as? IncidentNotice }).last)
        XCTAssertEqual(notice.draftForTesting.incident.stage, "external-editor")
        let capturedCode = try XCTUnwrap(notice.draftForTesting.incident.codes.first)
        XCTAssertEqual(capturedCode.code, 42, "H24-37: Nonzero launcher exit status must be preserved in incident")
        XCTAssertEqual(capturedCode.domain, "com.xykong.Markdown.ExternalEditor")
        let summary = notice.draftForTesting.report
        XCTAssertFalse(summary.contains("PRIVATE_SECRET_FOLDER"), "H24-37: Document path must never leak into incident summary")
    }

    // MARK: - H24-38 (P3): Context-menu Find targets source web view window, not another active window

    @MainActor
    func testH24_38_ContextMenuFindTargetsSourceWebViewWindowOnly() {
        let winA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let winB = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(contentsOf: [winA, winB])

        let webA = ResizableWKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200), configuration: WKWebViewConfiguration())
        winA.contentView?.addSubview(webA)

        var receivedObjects: [AnyObject?] = []
        let observer = NotificationCenter.default.addObserver(forName: .toggleSearch, object: nil, queue: .main) { note in
            receivedObjects.append(note.object as AnyObject?)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        webA.triggerSearch()
        XCTAssertEqual(receivedObjects.count, 1)
        XCTAssertTrue((receivedObjects.first ?? nil) === winA, "H24-38: Context menu Find must post source web view's window A")

        // Detached web view must drop Find instead of broadcasting nil!
        webA.removeFromSuperview()
        receivedObjects.removeAll()
        webA.triggerSearch()
        XCTAssertTrue(receivedObjects.isEmpty, "H24-38: Detached web view must drop Find event")
    }

    // MARK: - H24-39 (P3): Previous window A's settlement timer never enables frame saving for rebound window B

    @MainActor
    func testH24_39_PreviousWindowTimerCancelledOnRebindToWindowB() {
        WindowAccessor.startupPersistenceSettlementDelayForTesting = 0.08
        let winA = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 600, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let winB = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 620, height: 420), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        openedWindows.append(contentsOf: [winA, winB])

        let coordinator = WindowAccessor.Coordinator()
        coordinator.monitor(window: winA, startupPhase: .applyingDefault)
        // Rebind to B before A's 80ms timer fires!
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        coordinator.monitor(window: winB, startupPhase: .applyingDefault)

        // Advance past A's original 80ms deadline (now ~90ms from A, only ~60ms from B!)
        RunLoop.main.run(until: Date().addingTimeInterval(0.055))
        XCTAssertFalse(coordinator.isStartupSettledForTesting,
                       "H24-39: Window A's cancelled settlement timer must NOT mark rebound window B settled early")

        // Wait past B's own 80ms deadline -> B now settles cleanly!
        XCTAssertTrue(waitUntil(timeout: 0.5) { coordinator.isStartupSettledForTesting })
        coordinator.stopMonitoring()
    }

    // MARK: - H24-40 (P3): Opening reply B retires stale issue notification owned by B without redelivering A

    @MainActor
    func testH24_40_OpeningReplyBRetiresStaleNotificationOwnedByBWithoutRedeliveringA() async throws {
        let storeFile = isolation.rootDirectory.appendingPathComponent("h24-40.json")
        let inc = UUID()
        var st = FeedbackFollowUpState()
        st.register(incident: inc, date: Date(timeIntervalSince1970: 1_700_000_000))
        let issue = FeedbackIssue(number: 440, title: "Issue 440", body: "", author: "u", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        try st.associate(incident: inc, candidates: [issue], manual: true)
        let replyA = FeedbackReply(id: 1001, author: "m", body: "First", createdAt: Date(timeIntervalSince1970: 1_700_000_010))
        let replyB = FeedbackReply(id: 1002, author: "m", body: "Second", createdAt: Date(timeIntervalSince1970: 1_700_000_020))
        st.merge(number: 440, replies: [replyA, replyB], compact: false)
        try st.save(to: storeFile)

        // Mark reply A (1001) as already notified, then deliver OS notification for newest reply B (1002)!
        isolation.defaults.set(["440:1001"], forKey: "feedback.notifiedReplies")

        var removedIDs: [String] = []
        var postedReplyIDs: [String] = []
        let controller = FeedbackFollowUpController(
            file: storeFile,
            openURL: { _ in true },
            defaults: isolation.defaults
        )
        controller.notificationRemover = { removedIDs.append(contentsOf: $0) }
        controller.notificationAdder = { req, done in
            let rid = req.content.userInfo["reply"] as? String ?? ""
            postedReplyIDs.append(rid)
            done(nil)
        }

        // Deliver notification for B (1002) making B the active OS notification owner for issue 440!
        controller.notifyNewReplies()
        let bNotified = await waitUntilAsync {
            (self.isolation.defaults.stringArray(forKey: "feedback.notifiedReplies") ?? []).contains("440:1002")
        }
        XCTAssertTrue(bNotified)

        removedIDs.removeAll()
        postedReplyIDs.removeAll()
        let unreadB = try XCTUnwrap(controller.state.unread.first(where: { $0.reply.id == 1002 }))
        XCTAssertTrue(controller.open(unreadB))

        XCTAssertTrue(removedIDs.contains("issue-440"),
                      "H24-40: Opening reply B must retire its stale OS notification even while earlier reply A stays unread; removed=\(removedIDs)")
        XCTAssertTrue(postedReplyIDs.isEmpty, "H24-40: Already-notified earlier reply A must not be redelivered")
    }

    // MARK: - H24-41 (P3): Oversized 300 KiB legacy v2 committed ledger retires cleanly with no system commands

    func testH24_41_Oversized300KiBCommittedLegacyV2LedgerRetiresCleanly() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h24-41-legacy.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = isolation.rootDirectory.appendingPathComponent("h24-41.lock")

        let txID = UUID().uuidString
        let padding = String(repeating: "P", count: 310 * 1024)
        let payload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": txID,
            "transactionState": "committed",
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "editorsRestored": true,
            "legacyNote": padding,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        XCTAssertGreaterThan(data.count, 300 * 1024)
        try data.write(to: ledgerURL, options: .atomic)

        var commandInvocations = 0
        let resolved = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in
                commandInvocations += 1
                return RegistrationCommandResult(status: 0, output: "")
            },
            setRoleHandlerProvider: { _, _, _ in
                commandInvocations += 1
                return noErr
            }
        )
        XCTAssertTrue(resolved, "H24-41: Valid committed 300 KiB v2 ledger must resolve cleanly")
        XCTAssertEqual(commandInvocations, 0, "H24-41: Committed legacy ledger must run zero system commands")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path),
                       "H24-41: Committed 300 KiB legacy ledger must be retired from disk after ID verification")
    }

    // MARK: - H24-42 (P3): Update panel collapsed disclosure icon matches after toggle in RTL/Arabic

    @MainActor
    func testH24_42_UpdatePanelCollapsedDisclosureIconConsistentInArabicRTL() {
        LocalizationManager.apply(languageCode: "ar")
        let incident = ErrorIncident(kind: .update, source: .app, stage: "h24-42")
        let panel = UpdateRecoveryPanel(
            draft: IncidentDraft(incident),
            languagePreference: "ar"
        )
        let initialCollapsedIcon = panel.disclosureSymbolNameForTesting
        panel.toggleDetailsForTesting()
        let expandedIcon = panel.disclosureSymbolNameForTesting
        panel.toggleDetailsForTesting()
        let reCollapsedIcon = panel.disclosureSymbolNameForTesting

        XCTAssertEqual(initialCollapsedIcon, reCollapsedIcon,
                       "H24-42: Initial collapsed disclosure icon must match collapsed icon after expand/collapse in RTL")
        XCTAssertNotEqual(initialCollapsedIcon, expandedIcon)
        XCTAssertEqual(initialCollapsedIcon, "chevron.backward")
    }

    // MARK: - H24-43 (P3): Expired promotion request never prompts after delayed lookup or confirmation

    @MainActor
    func testH24_43_DelayedPromotionLookupOrConfirmationExpiresAt600Seconds() {
        var currentNow = Date(timeIntervalSince1970: 1_000_000)
        let controller = PromotionAttributionController.shared
        controller.nowProviderForTesting = { currentNow }

        var promptCount = 0
        var redeemCount = 0
        var failureErrors: [PromotionClaimError] = []
        var lookupCompletion: ((UsageTelemetry.AvailabilityState) -> Void)?
        controller.availabilityLookupForTesting = { completion in
            lookupCompletion = completion
        }
        controller.confirmationModalRunnerForTesting = { _, _ in
            promptCount += 1
            // Advance clock past 600s DURING the modal confirmation!
            currentNow = currentNow.addingTimeInterval(610)
            return true
        }
        controller.redeemExecutorForTesting = { _, _ in
            redeemCount += 1
        }
        controller.failurePresenterForTesting = { err, _ in
            failureErrors.append(err)
        }

        // Case 1: Clock expires DURING async availability lookup -> prompt MUST NOT fire!
        let url1 = URL(string: "markdownpreview://attribution?code=\(String(repeating: "a", count: 64))")!
        XCTAssertTrue(controller.receive(url1))
        XCTAssertTrue(waitUntil { lookupCompletion != nil })
        currentNow = currentNow.addingTimeInterval(601)
        let cb1 = lookupCompletion
        lookupCompletion = nil
        cb1?(.enabled(installationID: "inst-24", disclosed: true))
        XCTAssertEqual(promptCount, 0, "H24-43: Expired lookup must NOT present sharing confirmation modal")
        XCTAssertEqual(redeemCount, 0)
        XCTAssertEqual(failureErrors.last, .expired)

        // Case 2: Lookup returns before expiry, but clock expires WHILE modal is open -> redeem MUST NOT execute!
        let url2 = URL(string: "markdownpreview://attribution?code=\(String(repeating: "b", count: 64))")!
        XCTAssertTrue(controller.receive(url2))
        XCTAssertTrue(waitUntil { lookupCompletion != nil })
        let cb2 = lookupCompletion
        lookupCompletion = nil
        cb2?(.enabled(installationID: "inst-24", disclosed: true))
        XCTAssertEqual(promptCount, 1)
        XCTAssertEqual(redeemCount, 0, "H24-43: Confirmation completed after 600s expiry must NOT redeem stale claim")
        XCTAssertEqual(failureErrors.last, .expired)
    }
}
