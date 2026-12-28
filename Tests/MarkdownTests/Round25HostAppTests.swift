import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class R25MockURLProtocol: URLProtocol {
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

/// Regression tests covering ALL 25 Round 25 Host App & CLI findings (`H25-01..H25-25`).
final class Round25HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round25-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R25MockURLProtocol.handler = nil
        resetAllStaticHooks()
        // Never allow any test in this suite to block on a modal NSAlert!
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in }
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R25MockURLProtocol.handler = nil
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
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = nil
        FeedbackMaterialWindow.productionDiscardLstatForTesting = nil
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = nil
        FeedbackMaterialWindow.spillLockTimeoutForTesting = nil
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
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        AppDelegate.terminationPrefFlusherForTesting = nil
        AppDelegate.terminationPrefDetailedFlusherForTesting = nil
        AppDelegate.terminationFollowUpFlusherForTesting = nil
        AppDelegate.terminationTelemetryFlusherForTesting = nil
        AppDelegate.terminationPublicationFlusherForTesting = nil
        AppDelegate.terminationQuickLookRepairFlusherForTesting = nil
        AppDelegate.terminationErrorHistoryClearFlusherForTesting = nil
        AppDelegate.terminationMaterialSpillFlusherForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsQuickLookRepairFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsErrorHistoryClearFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsMaterialSpillFlushOverrideForTesting = nil
        AppDelegate.terminationWarningAlertPresenterForTesting = nil
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            GeneralFeedbackDraftStore.discardOperationTimeoutForTesting = nil
            GeneralFeedbackDraftStore.shared.resetRecoveryPersistenceForTesting()
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R25MockURLProtocol.self]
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
        stateVersion: UUID = UUID(),
        notes: String = "",
        textEditRevision: UInt64 = 0,
        includeDiagnostics: Bool = true,
        diagnosticsEditRevision: UInt64 = 0,
        explicitDiagnosticsChoice: Bool = false
    ) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "stateVersion": stateVersion.uuidString,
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
            "explicitDiagnosticsChoice": explicitDiagnosticsChoice,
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

    // MARK: - H25-01 (P1): Startup skips deleting saved reports when index is unreadable/oversized or payload read transiently fails

    @MainActor
    func testH25_01_StartupSkipsCleanupWhenIndexUnreadableOversizedOrPayloadReadFails() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-01", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        // Seed two valid spilled reports via a first store.
        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store1.notes = "VALID_REPORT_ONE"
        let s1 = expectation(description: "spill 1")
        store1.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail1.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _ in s1.fulfill() }
        )
        wait(for: [s1], timeout: 3.0)
        store1.notes = "VALID_REPORT_TWO"
        let s2 = expectation(description: "spill 2")
        store1.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail2.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _ in s2.fulfill() }
        )
        wait(for: [s2], timeout: 3.0)
        let savedSpills = store1.allFailedReportSaves.compactMap(\.spilledSnapshotURL)
        XCTAssertEqual(savedSpills.count, 2)
        let indexURL = spillDir.appendingPathComponent("failed-saves-index.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))

        // Case A: Oversized index -> fresh store reconciliation MUST preserve both payload files!
        GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = 16
        let storeOversized = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let reconA = expectation(description: "reconcile oversized index")
        storeOversized.reconcilePersistedFailedSavesOnLaunch { reconA.fulfill() }
        wait(for: [reconA], timeout: 3.0)
        for url in savedSpills {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "H25-01: Oversized index must NOT delete \(url.lastPathComponent)")
        }

        // Case B: Temporarily unreadable index -> fresh store MUST preserve both payload files!
        GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = nil
        GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        let storeUnreadableIdx = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let reconB = expectation(description: "reconcile unreadable index")
        storeUnreadableIdx.reconcilePersistedFailedSavesOnLaunch { reconB.fulfill() }
        wait(for: [reconB], timeout: 3.0)
        for url in savedSpills {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "H25-01: Unreadable index must NOT delete \(url.lastPathComponent)")
        }
        GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil

        // Case C: Readable index + transient I/O error on one payload -> BOTH payloads must survive!
        let targetName = savedSpills[0].lastPathComponent
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            if url.lastPathComponent == targetName {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try Data(contentsOf: url)
        }
        let storeTransientPayload = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let reconC = expectation(description: "reconcile transient payload error")
        storeTransientPayload.reconcilePersistedFailedSavesOnLaunch { reconC.fulfill() }
        wait(for: [reconC], timeout: 3.0)
        for url in savedSpills {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "H25-01: Transient payload error must NOT delete \(url.lastPathComponent)")
        }
    }

    // MARK: - H25-02 (P1): Timed-out discard never deletes replacement draft saved after recovery

    @MainActor
    func testH25_02_TimedOutDiscardNeverDeletesReplacementSavedOnRotatedQueue() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-02", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-02")
        let draftA = "DRAFT_A_ORIGINAL_" + String(repeating: "A", count: 300)
        let draftB = "DRAFT_B_REPLACEMENT_" + String(repeating: "B", count: 300)
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: draftA)

        // Hold the first discard worker right before enumeration!
        let workerBlocked = DispatchSemaphore(value: 0)
        let releaseOldWorker = DispatchSemaphore(value: 0)
        var blockedOnce = false
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = { _ in
            if !blockedOnce {
                blockedOnce = true
                workerBlocked.signal()
                _ = releaseOldWorker.wait(timeout: .now() + 4.0)
            }
        }

        var oldDiscardCompleted = false
        var oldDiscardOK = true
        let stalledWorkerID = FeedbackMaterialWindow.discardArchivedMaterials(for: inc.id) { ok, _ in
            oldDiscardOK = ok
            oldDiscardCompleted = true
        }
        XCTAssertEqual(workerBlocked.wait(timeout: .now() + 3.0), .success)

        // Unwind the stalled discard (simulating timeout / cancelled quit -> rotates queue & cancels handle)!
        FeedbackMaterialWindow.unwindStalledDiscard(for: inc.id, workerID: stalledWorkerID)
        FeedbackMaterialWindow.beforeDiscardEnumerationHookForTesting = nil

        // Reopen retained incident and save replacement draft B on the rotated queue!
        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setSourceTextForTesting(draftB)
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isSpillSaveInFlightForTesting && win.isClosedForTesting })

        let filesBeforeRelease = spillJSONFiles(in: spillDir, for: inc.id)
        XCTAssertTrue(filesBeforeRelease.contains(where: { (try? String(contentsOf: $0, encoding: .utf8))?.contains("DRAFT_B_REPLACEMENT_") == true }))

        // Release the old stalled discard worker now!
        releaseOldWorker.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { oldDiscardCompleted })
        XCTAssertFalse(oldDiscardOK, "H25-02: Cancelled stale discard must not report success")

        let filesAfterRelease = spillJSONFiles(in: spillDir, for: inc.id)
        let textsAfter = filesAfterRelease.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(textsAfter.contains(where: { $0.contains("DRAFT_B_REPLACEMENT_") }),
                      "H25-02: Stale timed-out discard MUST NOT delete replacement draft B")
    }

    // MARK: - H25-03 (P1): Saving edited restored draft preserves newer replacement C at the same path

    @MainActor
    func testH25_03_SavingEditedRestoredDraftPreservesExternalReplacementAtSamePath() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-03", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-03")
        let bodyA = "VERSION_A_INITIAL_" + String(repeating: "A", count: 300)
        let bodyB = "VERSION_B_EDITED_LOCAL_" + String(repeating: "B", count: 300)
        let bodyC = "VERSION_C_CONCURRENT_SAME_PATH_" + String(repeating: "C", count: 300)
        let primaryPath = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: bodyA)

        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.sampleTextForTesting == bodyA })

        // Edit locally to B, while another writer replaces A with C at the EXACT same filename!
        win.setSourceTextForTesting(bodyB)
        _ = try writeSpillFixture(in: spillDir, filename: primaryPath.lastPathComponent, sampleText: bodyC)

        // Close window -> saves B, MUST NOT delete C, and MUST expose conflict!
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isSpillSaveInFlightForTesting })

        XCTAssertTrue(win.hasSpillConflictForTesting, "H25-03: Diverged file at adopted path must surface conflict")
        let texts = spillJSONFiles(in: spillDir, for: inc.id).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(texts.contains(where: { $0.contains("VERSION_B_EDITED_LOCAL_") }), "H25-03: Edited draft B must be saved")
        XCTAssertTrue(texts.contains(where: { $0.contains("VERSION_C_CONCURRENT_SAME_PATH_") }), "H25-03: Newer replacement C at same path must NOT be deleted")
    }

    // MARK: - H25-04 (P1): Queued HTML exports, report saves, and plain-text rescues never overwrite a concurrent file

    @MainActor
    func testH25_04_QueuedHTMLExportReportSaveAndPlainTextRescuePreserveConcurrentSentinel() throws {
        // 1. Attached & detached HTML exports preserve concurrently created sentinel files.
        let docURL = isolation.rootDirectory.appendingPathComponent("h25-04-doc.md")
        try "# Doc".write(to: docURL, atomically: true, encoding: .utf8)
        let htmlOut = isolation.rootDirectory.appendingPathComponent("h25-04-attached.html")
        let sentinelHTML = "SENTINEL_EXTERNAL_HTML_DO_NOT_OVERWRITE"

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(webView: webView, content: "# Doc", fileURL: docURL, appearanceMode: .light, resolvedTheme: "light")
        coord.beforeHTMLWriteHookForTesting = { url in
            if !FileManager.default.fileExists(atPath: url.path) {
                try? sentinelHTML.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html><body>EXPORTED</body></html>",
            to: htmlOut,
            defaultFilename: "h25-04-attached.html",
            frozenScope: coord.currentScopeForTesting,
            frozenFileURL: docURL,
            frozenSettings: [:],
            attemptSequence: 1,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            !webView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty
        }, "H25-04: Attached HTML export must surface conflict notice instead of overwriting sentinel")
        XCTAssertEqual(try String(contentsOf: htmlOut, encoding: .utf8), sentinelHTML,
                       "H25-04: Attached HTML export must preserve concurrently created sentinel file")

        // 1b. Detached HTML export also preserves concurrently created sentinel file.
        let detachedOut = isolation.rootDirectory.appendingPathComponent("h25-04-detached.html")
        let sentinelDetached = "SENTINEL_EXTERNAL_DETACHED_HTML"
        var detachedFailurePresented = false
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in
            detachedFailurePresented = true
        }
        MarkdownWebView.Coordinator.writeDetachedFrozenHTMLSnapshot(
            htmlString: "<html><body>DETACHED</body></html>",
            to: detachedOut,
            defaultFilename: "h25-04-detached.html",
            frozenScope: UUID(),
            frozenSettings: [:],
            beforeWriteHook: { url in
                if !FileManager.default.fileExists(atPath: url.path) {
                    try? sentinelDetached.write(to: url, atomically: true, encoding: .utf8)
                }
            }
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { detachedFailurePresented },
                      "H25-04: Detached HTML export must surface failure when target is created after confirmation")
        XCTAssertEqual(try String(contentsOf: detachedOut, encoding: .utf8), sentinelDetached)

        // 2. General report save preserves concurrently created sentinel file.
        let reportOut = isolation.rootDirectory.appendingPathComponent("h25-04-report.md")
        let sentinelReport = "SENTINEL_EXTERNAL_REPORT"
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "MY_REPORT_NOTES"
        GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = { url in
            if !FileManager.default.fileExists(atPath: url.path) {
                try? sentinelReport.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        let repDone = expectation(description: "report save conflicted cleanly")
        var repSaved = true
        store.saveReportAsyncDetailed(to: reportOut) { ok, _ in
            repSaved = ok
            repDone.fulfill()
        }
        wait(for: [repDone], timeout: 3.0)
        XCTAssertFalse(repSaved, "H25-04: Report save must refuse overwriting file created after confirmation")
        XCTAssertEqual(try String(contentsOf: reportOut, encoding: .utf8), sentinelReport)
        GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil

        // 3. Plain-text material rescue preserves concurrently created sentinel file.
        let rescueOut = isolation.rootDirectory.appendingPathComponent("h25-04-rescue.md")
        let sentinelRescue = "SENTINEL_EXTERNAL_RESCUE"
        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-04-rescue")
        let matWin = FeedbackMaterialWindow(IncidentDraft(inc))
        openedWindows.append(matWin.window!)
        XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })
        matWin.setSourceTextForTesting("MY_RESCUE_TEXT")
        matWin.savePlainTextDestinationProviderForTesting = { rescueOut }
        matWin.beforePlainTextWriteHookForTesting = { url in
            if !FileManager.default.fileExists(atPath: url.path) {
                try? sentinelRescue.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        let rescueDone = expectation(description: "plain text rescue conflicted cleanly")
        var rescueSaved = true
        matWin.savePlainTextDraftForTesting { ok in
            rescueSaved = ok
            rescueDone.fulfill()
        }
        wait(for: [rescueDone], timeout: 3.0)
        XCTAssertFalse(rescueSaved, "H25-04: Plain-text rescue must refuse overwriting sentinel created after confirmation")
        XCTAssertEqual(try String(contentsOf: rescueOut, encoding: .utf8), sentinelRescue)
    }

    // MARK: - H25-05 (P2): Production multi-file discard restores earlier version byte-for-byte on second unlink failure

    @MainActor
    func testH25_05_ProductionMultiFileDiscardRestoresEarlierVersionOnSecondUnlinkFailure() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-05", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-05")
        let file1 = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: "PRODUCTION_V1_BYTES")
        let file2 = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).new-draft.json", sampleText: "PRODUCTION_V2_BYTES")
        let raw1 = try Data(contentsOf: file1)
        let raw2 = try Data(contentsOf: file2)

        // Keep reader/writer/remover/enumerator nil so we exercise the REAL production staging branch!
        var unlinkCalls = 0
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = { stagedURL in
            unlinkCalls += 1
            if unlinkCalls == 2 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            try FileManager.default.removeItem(at: stagedURL)
        }

        let done = expectation(description: "production multi-file discard failed cleanly")
        var okResult = true
        FeedbackMaterialWindow.discardArchivedMaterials(for: inc.id) { ok, _ in
            okResult = ok
            done.fulfill()
        }
        wait(for: [done], timeout: 3.0)
        XCTAssertFalse(okResult)
        XCTAssertEqual(unlinkCalls, 2)
        XCTAssertEqual(try Data(contentsOf: file1), raw1, "H25-05: First draft version must be restored byte-for-byte after second unlink fails")
        XCTAssertEqual(try Data(contentsOf: file2), raw2, "H25-05: Second draft version must be restored byte-for-byte after unlink fails")
    }

    // MARK: - H25-06 (P2): Production discard propagates lstat I/O errors instead of skipping existing draft

    @MainActor
    func testH25_06_ProductionDiscardFailsOnLstatIOErrorAndSucceedsOnGenuineENOENT() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-06", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-06")
        let existingFile = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: "MUST_NOT_BE_SKIPPED")

        // Inject EIO from lstat on the real production staging branch!
        FeedbackMaterialWindow.productionDiscardLstatForTesting = { url in
            if url.lastPathComponent == existingFile.lastPathComponent {
                return EIO
            }
            return ENOENT
        }
        let failExp = expectation(description: "discard failed on lstat EIO")
        var okOnEIO = true
        var errOnEIO: Error?
        FeedbackMaterialWindow.discardArchivedMaterials(for: inc.id) { ok, err in
            okOnEIO = ok
            errOnEIO = err
            failExp.fulfill()
        }
        wait(for: [failExp], timeout: 3.0)
        XCTAssertFalse(okOnEIO, "H25-06: Production discard must fail on non-ENOENT lstat error")
        XCTAssertNotNil(errOnEIO)
        XCTAssertTrue(FileManager.default.fileExists(atPath: existingFile.path))

        // Control: genuinely absent incident (all ENOENT) succeeds cleanly!
        FeedbackMaterialWindow.productionDiscardLstatForTesting = nil
        let absentInc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-06-absent")
        let okExp = expectation(description: "absent discard succeeds")
        var okOnAbsent = false
        FeedbackMaterialWindow.discardArchivedMaterials(for: absentInc.id) { ok, err in
            okOnAbsent = ok && err == nil
            okExp.fulfill()
        }
        wait(for: [okExp], timeout: 3.0)
        XCTAssertTrue(okOnAbsent, "H25-06: Confirmed ENOENT must still succeed cleanly")
    }

    // MARK: - H25-07 (P2): Production save and discard fail closed when interprocess lock cannot open

    @MainActor
    func testH25_07_ProductionSaveAndDiscardFailClosedWhenSpillLockUnopenable() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-07", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 64
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-07")
        let existingFile = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: "ORIGINAL_BEFORE_LOCK_ERROR")
        let rawBefore = try Data(contentsOf: existingFile)

        // Make `.spill.lock` an unopenable directory (EISDIR on O_RDWR) inside a writable spillDir!
        let lockPath = spillDir.appendingPathComponent(".spill.lock")
        try FileManager.default.createDirectory(at: lockPath, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockPath) }

        // 1. Discard MUST fail visibly without touching `existingFile`!
        let discardDone = expectation(description: "discard failed on unopenable lock")
        var discardOK = true
        FeedbackMaterialWindow.discardArchivedMaterials(for: inc.id) { ok, _ in
            discardOK = ok
            discardDone.fulfill()
        }
        wait(for: [discardDone], timeout: 3.0)
        XCTAssertFalse(discardOK, "H25-07: Discard must fail closed when .spill.lock cannot open")
        XCTAssertEqual(try Data(contentsOf: existingFile), rawBefore, "H25-07: Existing draft must remain untouched on lock failure")

        // 2. Oversized close save MUST fail visibly without mutating disk!
        let inc2 = ErrorIncident(kind: .renderer, source: .app, stage: "h25-07-save")
        let win = FeedbackMaterialWindow(IncidentDraft(inc2))
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        var recoveryShown = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            recoveryShown = true
            return .keepOpen
        }
        win.setSourceTextForTesting("NEW_DRAFT_" + String(repeating: "Z", count: 200))
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isSpillSaveInFlightForTesting && recoveryShown },
                      "H25-07: Save must fail closed and show recovery when .spill.lock cannot open")
        XCTAssertTrue(spillJSONFiles(in: spillDir, for: inc2.id).isEmpty)

        // Restore lock path -> retry succeeds cleanly!
        try FileManager.default.removeItem(at: lockPath)
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isSpillSaveInFlightForTesting && win.isClosedForTesting })
        XCTAssertEqual(spillJSONFiles(in: spillDir, for: inc2.id).count, 1)
    }

    // MARK: - H25-08 (P2): Keep Current Edits persists small edits to a restored draft on direct quit and close+quit

    @MainActor
    func testH25_08_KeepCurrentEditsPersistsSmallRestoredDraftEditsOnQuitAndClose() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-08", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024 * 1024 // large RAM budget (> small draft)
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        // Part A: Direct quit after Keep Current Edits
        let incQuit = ErrorIncident(kind: .renderer, source: .app, stage: "h25-08-quit")
        _ = try writeSpillFixture(in: spillDir, filename: "\(incQuit.id.uuidString).json", sampleText: "SMALL_DISK_V1")
        _ = try writeSpillFixture(in: spillDir, filename: "\(incQuit.id.uuidString).new-draft.json", sampleText: "SMALL_DISK_V2")

        let winQ = FeedbackMaterialWindow(IncidentDraft(incQuit))
        FeedbackMaterialWindow.registerRetainedForTesting(winQ)
        openedWindows.append(winQ.window!)
        XCTAssertTrue(waitUntil { winQ.hasCompletedInitialSpillProbeForTesting && winQ.hasSpillConflictForTesting })

        winQ.setSourceTextForTesting("UNIQUE_SMALL_EDIT_V3_QUIT")
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepCurrent }
        winQ.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !winQ.isSpillRestoreInFlightForTesting })

        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchID, "H25-08: Direct quit after Keep Current Edits must schedule durable spill save")
        let qDone = expectation(description: "direct quit saved edit")
        var qOK = false
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 4.0) { ok in
            qOK = ok
            qDone.fulfill()
        }
        wait(for: [qDone], timeout: 5.0)
        XCTAssertTrue(qOK)
        let qTexts = spillJSONFiles(in: spillDir, for: incQuit.id).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(qTexts.contains(where: { $0.contains("SMALL_DISK_V1") }))
        XCTAssertTrue(qTexts.contains(where: { $0.contains("SMALL_DISK_V2") }))
        XCTAssertTrue(qTexts.contains(where: { $0.contains("UNIQUE_SMALL_EDIT_V3_QUIT") }),
                      "H25-08: Small edit after Keep Current Edits must survive direct quit on disk")

        // Part B: Close editor first, then restart -> all 3 distinct versions must survive on disk!
        let incClose = ErrorIncident(kind: .renderer, source: .app, stage: "h25-08-close")
        _ = try writeSpillFixture(in: spillDir, filename: "\(incClose.id.uuidString).json", sampleText: "CLOSE_DISK_V1")
        _ = try writeSpillFixture(in: spillDir, filename: "\(incClose.id.uuidString).new-draft.json", sampleText: "CLOSE_DISK_V2")

        let winC = FeedbackMaterialWindow(IncidentDraft(incClose))
        openedWindows.append(winC.window!)
        XCTAssertTrue(waitUntil { winC.hasCompletedInitialSpillProbeForTesting && winC.hasSpillConflictForTesting })
        winC.setSourceTextForTesting("UNIQUE_SMALL_EDIT_V3_CLOSE")
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepCurrent }
        winC.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil { !winC.isSpillRestoreInFlightForTesting })

        XCTAssertFalse(winC.windowShouldClose(winC.window!))
        XCTAssertTrue(waitUntil(timeout: 3.0) { !winC.isSpillSaveInFlightForTesting && winC.isClosedForTesting })
        let cTexts = spillJSONFiles(in: spillDir, for: incClose.id).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(cTexts.contains(where: { $0.contains("CLOSE_DISK_V1") }))
        XCTAssertTrue(cTexts.contains(where: { $0.contains("CLOSE_DISK_V2") }))
        XCTAssertTrue(cTexts.contains(where: { $0.contains("UNIQUE_SMALL_EDIT_V3_CLOSE") }),
                      "H25-08: Small edit after Keep Current Edits must persist on close so quit never loses it")
    }

    // MARK: - H25-09 (P2): Restoring a draft never reverses a fresh choice to exclude diagnostics

    @MainActor
    func testH25_09_RestoringDraftPreservesFreshDiagnosticsExclusionDuringProbeAndKeepBoth() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-09", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        // Case 1: Single-file probe finishes AFTER user opts out of diagnostics during probe!
        let inc1 = ErrorIncident(kind: .renderer, source: .app, stage: "h25-09-probe")
        _ = try writeSpillFixture(
            in: spillDir,
            filename: "\(inc1.id.uuidString).json",
            sampleText: "RESTORED_SAMPLE_H25_09",
            includeDiagnostics: true,
            diagnosticsEditRevision: 5,
            explicitDiagnosticsChoice: true
        )
        let enteredRead = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        var gatedOnce = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if !gatedOnce {
                gatedOnce = true
                enteredRead.signal()
                _ = releaseRead.wait(timeout: .now() + 3.0)
            }
            return try Data(contentsOf: url)
        }

        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        openedWindows.append(win1.window!)
        XCTAssertEqual(enteredRead.wait(timeout: .now() + 3.0), .success)

        // Fresh user opt-out (produces process-local revision 1 < disk revision 5!)
        win1.setIncludeDiagnosticsForTesting(false)
        XCTAssertFalse(win1.includeDiagnosticsStateForTesting)

        releaseRead.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { win1.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(win1.sampleTextForTesting, "RESTORED_SAMPLE_H25_09")
        XCTAssertFalse(win1.includeDiagnosticsStateForTesting, "H25-09: Restoring disk spill (rev 5) must NOT reverse fresh opt-out")
        XCTAssertFalse(win1.draft.includeDiagnostics)
        XCTAssertGreaterThan(win1.draft.diagnosticsEditRevision, 5)
        FeedbackMaterialWindow.spillFileReaderForTesting = nil

        // Case 2: Distinct local sample + Keep Both against higher-revision disk spill with diagnostics ON -> opt-out survives!
        let inc2 = ErrorIncident(kind: .renderer, source: .app, stage: "h25-09-keepboth")
        _ = try writeSpillFixture(
            in: spillDir,
            filename: "\(inc2.id.uuidString).json",
            sampleText: "DISK_DISTINCT_BODY",
            includeDiagnostics: true,
            diagnosticsEditRevision: 9,
            explicitDiagnosticsChoice: true
        )
        let entered2 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        var gated2 = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if !gated2 {
                gated2 = true
                entered2.signal()
                _ = release2.wait(timeout: .now() + 3.0)
            }
            return try Data(contentsOf: url)
        }
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        openedWindows.append(win2.window!)
        XCTAssertEqual(entered2.wait(timeout: .now() + 3.0), .success)
        win2.setSourceTextForTesting("LOCAL_DISTINCT_BODY")
        win2.setIncludeDiagnosticsForTesting(false)
        release2.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { win2.hasCompletedInitialSpillProbeForTesting && win2.hasSpillConflictForTesting })

        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win2.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win2.isSpillRestoreInFlightForTesting && !win2.isSpillSaveInFlightForTesting && !win2.hasSpillConflictForTesting })
        XCTAssertFalse(win2.draft.includeDiagnostics, "H25-09: Keep Both must preserve fresh session opt-out against higher-revision disk spill")
        XCTAssertFalse(win2.includeDiagnosticsStateForTesting)
    }

    // MARK: - H25-10 (P2): Archive export preserves Markdown indentation distinguishing two notes

    @MainActor
    func testH25_10_ArchiveExportPreservesIndentedAndFlushLeftNotesWhileDeduplicatingIdenticalCopies() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-10", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-10")
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: "SHARED_SAMPLE", notes: "    example")
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).new-draft.json", sampleText: "SHARED_SAMPLE", notes: "example")
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).draft-dup.json", sampleText: "SHARED_SAMPLE", notes: "    example")

        let exp = expectation(description: "supplement built")
        var markdown: String?
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(
            for: inc.id,
            parentNotes: "example",
            parentIncludeDiagnostics: false,
            forceDiskScan: true
        ) { result in
            if case .success(let supp) = result {
                markdown = supp.markdown
            }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 3.0)
        let md = try XCTUnwrap(markdown)
        XCTAssertTrue(md.contains("\n\n    example"), "H25-10: Indented Markdown note must be preserved distinctly from flush-left parent note")
        // Verify identical duplicate "    example" only appeared once!
        let occurrences = md.components(separatedBy: "\n\n    example").count - 1
        XCTAssertEqual(occurrences, 1, "H25-10: Identical indented copies must still deduplicate")
    }

    // MARK: - H25-11 (P2): Quit tracks in-progress close verification batch and settles promptly on match or failure

    @MainActor
    func testH25_11_QuitTracksInProgressCloseVerificationBeforeAndAfterPriorBatch() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-11", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 128
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 64 * 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 256 * 1024

        // Part 1: No prior batch — hold backing read during close, request quit, release matching bytes -> prompt clean approval!
        let inc1 = ErrorIncident(kind: .renderer, source: .app, stage: "h25-11-match")
        let body1 = "VERIFY_MATCH_" + String(repeating: "V", count: 250)
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc1.id.uuidString).json", sampleText: body1)
        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        FeedbackMaterialWindow.registerRetainedForTesting(win1)
        openedWindows.append(win1.window!)
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting && win1.sampleTextForTesting == body1 })

        let enteredVerify1 = DispatchSemaphore(value: 0)
        let releaseVerify1 = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            enteredVerify1.signal()
            _ = releaseVerify1.wait(timeout: .now() + 3.0)
            return try Data(contentsOf: url)
        }
        XCTAssertFalse(win1.windowShouldClose(win1.window!))
        XCTAssertEqual(enteredVerify1.wait(timeout: .now() + 3.0), .success)

        let batch1 = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batch1)
        var quit1Settled = false
        var quit1OK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batch1, timeout: 2.0) { ok in
            quit1OK = ok
            quit1Settled = true
        }
        // Must NOT approve quit while backing read is still pending!
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(quit1Settled, "H25-11: Quit must wait until close verification finishes")

        releaseVerify1.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { quit1Settled })
        XCTAssertEqual(quit1OK, true, "H25-11: Matching close verification must settle quit waiter promptly with true")
        FeedbackMaterialWindow.spillFileReaderForTesting = nil

        // Part 2: After a prior successful batch — delete backing file before releasing verification -> quit MUST NOT approve!
        let inc2 = ErrorIncident(kind: .renderer, source: .app, stage: "h25-11-missing")
        let body2 = "VERIFY_MISSING_" + String(repeating: "M", count: 250)
        let file2 = try writeSpillFixture(in: spillDir, filename: "\(inc2.id.uuidString).json", sampleText: body2)
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        openedWindows.append(win2.window!)
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting && win2.sampleTextForTesting == body2 })

        let enteredVerify2 = DispatchSemaphore(value: 0)
        let releaseVerify2 = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            enteredVerify2.signal()
            _ = releaseVerify2.wait(timeout: .now() + 3.0)
            throw CocoaError(.fileReadNoSuchFile)
        }
        FeedbackMaterialWindow.confirmBackingFileDivergenceForTesting = { _, _ in .keepOpen }
        XCTAssertFalse(win2.windowShouldClose(win2.window!))
        XCTAssertEqual(enteredVerify2.wait(timeout: .now() + 3.0), .success)
        try FileManager.default.removeItem(at: file2)

        let batch2 = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batch2)
        var quit2Settled = false
        var quit2OK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batch2, timeout: 2.0) { ok in
            quit2OK = ok
            quit2Settled = true
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(quit2Settled, "H25-11: Prior successful batch must NOT let quit approve before verification finishes")

        releaseVerify2.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { quit2Settled })
        XCTAssertEqual(quit2OK, false, "H25-11: Missing backing file must fail quit verification")
    }

    // MARK: - H25-12 (P2): Canceling quit during empty draft lookup does not leave a persistent save warning

    @MainActor
    func testH25_12_CancelingQuitDuringEmptyLookupClearsWithoutStuckWarningWhilePreservingRealFailure() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-12", isDirectory: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let enteredEnum = DispatchSemaphore(value: 0)
        let releaseEnum = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            enteredEnum.signal()
            _ = releaseEnum.wait(timeout: .now() + 3.0)
            return []
        }

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-12-empty")
        let win = FeedbackMaterialWindow(IncidentDraft(inc))
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertEqual(enteredEnum.wait(timeout: .now() + 3.0), .success)

        // Start quit while empty lookup is in flight, then cancel quit (thaw)!
        let batch1 = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batch1)
        FeedbackMaterialWindow.thawAfterCancelledTermination()

        // Finish empty probe -> NO unresolved spill failure should exist!
        releaseEnum.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { win.hasCompletedInitialSpillProbeForTesting })
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                       "H25-12: Canceling quit during empty lookup must NOT leave a persistent save warning")
        XCTAssertNil(FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination(),
                     "H25-12: Next quit after empty lookup finishes must require zero spill waits/warnings")

        // Case 2: Real write failure on same incident MUST survive a subsequent probe-wait completion!
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 64
        FeedbackMaterialWindow.spillFileWriterForTesting = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        win.setSourceTextForTesting("FAILING_WRITE_" + String(repeating: "F", count: 200))
        let failBatch = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        let failExp = expectation(description: "real write failed")
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: failBatch, timeout: 3.0) { ok in
            XCTAssertFalse(ok)
            failExp.fulfill()
        }
        wait(for: [failExp], timeout: 4.0)
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures)

        // Now trigger a retry probe while real failure is outstanding -> probe completing MUST NOT erase it!
        let probeExp = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            probeExp.signal()
            _ = releaseProbe.wait(timeout: .now() + 3.0)
            return []
        }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertEqual(probeExp.wait(timeout: .now() + 3.0), .success)
        _ = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        releaseProbe.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { !win.isSpillRestoreInFlightForTesting })
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                      "H25-12: Completing an empty probe wait must NEVER erase an unrelated real write failure")
    }

    // MARK: - H25-13 (P2): Quit defers while failed-report payload spill and index commit are pending

    @MainActor
    func testH25_13_QuitDefersAcrossFailedReportPayloadAndIndexWrites() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-13", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let flagLock = NSLock()
        var payloadEnteredFlag = false
        let releasePayload = DispatchSemaphore(value: 0)
        var indexEnteredFlag = false
        let releaseIndex = DispatchSemaphore(value: 0)

        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = { data, dest in
            flagLock.withLock { payloadEnteredFlag = true }
            _ = releasePayload.wait(timeout: .now() + 4.0)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest, options: .atomic)
        }
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { data, dest in
            flagLock.withLock { indexEnteredFlag = true }
            _ = releaseIndex.wait(timeout: .now() + 4.0)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest, options: .atomic)
        }

        let store = GeneralFeedbackDraftStore.shared
        store.reset()
        store.notes = "ONLY_RECOVERY_COPY_H25_13"
        let expected = store.fullReport

        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("dest-fail.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: nil
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { flagLock.withLock { payloadEnteredFlag } })
        XCTAssertTrue(store.hasPendingRecoveryPersistence, "H25-13: Recovery persistence must be pending during payload write")

        // Quit waiter MUST NOT settle while payload write is held!
        var waitSettled = false
        var waitOK: Bool?
        store.waitForPendingRecoveryPersistenceAsync(timeout: 3.0) { ok in
            waitOK = ok
            waitSettled = true
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(waitSettled, "H25-13: Quit must defer while payload spill is in flight")

        // Release payload write -> index write starts, quit MUST STILL defer!
        releasePayload.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { flagLock.withLock { indexEnteredFlag } })
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(waitSettled, "H25-13: Quit must stay deferred until recovery index commit finishes")

        // Release index write -> quit settles with true and fresh store reloads the exact report!
        releaseIndex.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { waitSettled })
        XCTAssertEqual(waitOK, true)
        XCTAssertFalse(store.hasPendingRecoveryPersistence)

        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
        let reloaded = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let recon = expectation(description: "reloaded after commit")
        reloaded.reconcilePersistedFailedSavesOnLaunch { recon.fulfill() }
        wait(for: [recon], timeout: 3.0)
        let entry = try XCTUnwrap(reloaded.failedReportSaves.first)
        var copied: String?
        let copyExp = expectation(description: "copied reloaded report")
        _ = reloaded.copyFailedReportSnapshot(entry.id, using: { copied = $0; return true }) { ok in
            XCTAssertTrue(ok)
            copyExp.fulfill()
        }
        wait(for: [copyExp], timeout: 3.0)
        XCTAssertEqual(copied, expected)
    }

    // MARK: - H25-14 (P2): Retrying a failed report after relaunch scans disk and includes saved materials

    @MainActor
    func testH25_14_RetryingRecoveredReportAfterRelaunchIncludesSavedReproductionMaterials() throws {
        let reportSpillDir = isolation.rootDirectory.appendingPathComponent("h25-14-report-spill", isDirectory: true)
        let matSpillDir = isolation.rootDirectory.appendingPathComponent("h25-14-mat-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: reportSpillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = reportSpillDir
        FeedbackMaterialWindow.spillDirectoryForTesting = matSpillDir

        let originID = UUID()
        let entryID = UUID()
        _ = try writeSpillFixture(in: matSpillDir, filename: "\(originID.uuidString).json", sampleText: "RECOVERED_REPRO_MATERIAL_H25_14")

        // Capture the verified persistent material digest as recorded at original failure time,
        // then clear all in-memory material registries to simulate a cold relaunch.
        let digestExp = expectation(description: "compute verified material digest")
        var expectedDigest: String?
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: originID, forceDiskScan: true) { res in
            if case .success(let sup) = res {
                expectedDigest = sup.persistentMaterialVersionDigest
            }
            digestExp.fulfill()
        }
        wait(for: [digestExp], timeout: 3.0)
        let verifiedDigest = try XCTUnwrap(expectedDigest)
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

        // Write a persisted failed-save payload + index simulating a relaunched app with empty process-local material sets!
        let payloadName = "failed-save-\(entryID.uuidString).md"
        try Data("BASE_REPORT_BODY_H25_14".utf8).write(to: reportSpillDir.appendingPathComponent(payloadName), options: .atomic)
        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": entryID.uuidString,
                "originIncidentID": originID.uuidString,
                "originNotesRevision": 1,
                "originDiagnosticsRevision": 0,
                "originDiagnosticsContentRevision": 0,
                "originSaveRequestID": 0,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(Data("BASE_REPORT_BODY_H25_14".utf8)),
                "snapshotByteSize": Data("BASE_REPORT_BODY_H25_14".utf8).count,
                "spilledFilename": payloadName,
                "defaultFilename": "report.md",
                "isArchivedOldestDraft": true,
                "needsMaterialReassembly": true,
                "expectedMaterialEditRevision": 1,
                "expectedPersistentMaterialVersionDigest": verifiedDigest,
                "unverifiableMaterialBaseline": false,
                "parentNotesAtFailure": "small note",
                "parentIncludeDiagnosticsAtFailure": false,
                "materialsDriftDetected": false,
                "includeFailureDiagnostics": false,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: indexObj).write(
            to: reportSpillDir.appendingPathComponent("failed-saves-index.json"),
            options: .atomic
        )

        // Fresh store with zero open FeedbackMaterialWindow and empty process-local sets!
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let recon = expectation(description: "reconciled")
        store.reconcilePersistedFailedSavesOnLaunch { recon.fulfill() }
        wait(for: [recon], timeout: 3.0)
        XCTAssertEqual(store.failedReportSaves.count, 1)

        // Retrying a failed report after relaunch with matching verified material digest MUST scan
        // disk (`forceDiskScan: true`) and include the saved reproduction materials directly!
        let outURL = isolation.rootDirectory.appendingPathComponent("h25-14-retried.md")
        let saveExp = expectation(description: "retried save succeeded with verified disk materials")
        var saveOK = false
        store.retrySaveFailedReportSnapshot(entryID, to: outURL, allowChangedMaterials: false) { ok in
            saveOK = ok
            saveExp.fulfill()
        }
        wait(for: [saveExp], timeout: 3.0)
        XCTAssertTrue(saveOK)
        let savedText = try String(contentsOf: outURL, encoding: .utf8)
        XCTAssertTrue(savedText.contains("BASE_REPORT_BODY_H25_14"))
        XCTAssertTrue(savedText.contains("RECOVERED_REPRO_MATERIAL_H25_14"),
                      "H25-14: Retrying recovered report after relaunch MUST scan disk and include saved materials")
    }

    // MARK: - H25-15 (P2): Restoring a failed save does not record a new error event in history

    @MainActor
    func testH25_15_RestoringFailedSavePreservesHistoryCountAndOriginalIncident() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-15-spill", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store1.notes = "FAILED_SAVE_H25_15"
        let failExp = expectation(description: "initial save failed")
        store1.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail15.md"),
            writer: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) },
            completion: { _ in failExp.fulfill() }
        )
        wait(for: [failExp], timeout: 3.0)
        let originalIncident = try XCTUnwrap(store1.failedReportSaves.first?.failureDraft.incident)

        // Record a real unrelated incident as latest in ErrorFeedback.store.
        _ = ErrorFeedback.capture(.renderer, reason: .operationFailed, stage: "real-latest-h25-15")
        let incidentsBefore = ErrorFeedback.store.incidents
        let countBefore = incidentsBefore.count
        let firstBefore = incidentsBefore.first?.id
        let lastBefore = incidentsBefore.last?.id

        // Reconcile into TWO fresh stores (simulating two relaunches) -> history MUST remain unchanged!
        for _ in 0..<2 {
            let fresh = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
            let recon = expectation(description: "reconciled launch")
            fresh.reconcilePersistedFailedSavesOnLaunch { recon.fulfill() }
            wait(for: [recon], timeout: 3.0)
            let restored = try XCTUnwrap(fresh.failedReportSaves.first)
            XCTAssertEqual(restored.failureDraft.incident.id, originalIncident.id,
                           "H25-15: Restored failed save must retain original failure incident identity")
            XCTAssertEqual(restored.failureDraft.incident.codes, originalIncident.codes)
            XCTAssertEqual(ErrorFeedback.store.incidents.count, countBefore,
                           "H25-15: Restoring failed save on launch must NOT record a new incident in history")
            XCTAssertEqual(ErrorFeedback.store.incidents.first?.id, firstBefore)
            XCTAssertEqual(ErrorFeedback.store.incidents.last?.id, lastBefore,
                           "H25-15: Review Last Error must stay on real latest incident")
        }
    }

    // MARK: - H25-16 (P2): Delayed failed-save copy cannot overwrite a link copied more recently

    @MainActor
    func testH25_16_DelayedSnapshotCopyCannotOverwriteMoreRecentCopyLink() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h25-16-spill", isDirectory: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "PRIVATE_OLD_REPORT_H25_16"
        let failExp = expectation(description: "spilled failed save")
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("fail16.md"),
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _ in failExp.fulfill() }
        )
        wait(for: [failExp], timeout: 3.0)
        let entryID = try XCTUnwrap(store.failedReportSaves.first?.id)

        // Also trigger a browser-open failure so Copy Link is active on the same store!
        let followUp = FeedbackFollowUpController(
            file: isolation.rootDirectory.appendingPathComponent("h25-16-fu.json"),
            openURL: { _ in false },
            defaults: isolation.defaults
        )
        XCTAssertFalse(store.openGitHubReport(followUp: followUp, using: { _ in false }))

        // Gate the failed-save payload reader!
        let readerEntered = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            readerEntered.signal()
            _ = releaseReader.wait(timeout: .now() + 3.0)
            return try Data(contentsOf: url)
        }

        var pasteboardWrites: [String] = []
        let copySnapshotDone = expectation(description: "delayed snapshot copy settled")
        var snapshotCopied = true
        _ = store.copyFailedReportSnapshot(entryID, using: { text in
            pasteboardWrites.append(text)
            return true
        }, completion: { ok in
            snapshotCopied = ok
            copySnapshotDone.fulfill()
        })
        XCTAssertEqual(readerEntered.wait(timeout: .now() + 3.0), .success)

        // User now clicks Copy Link BEFORE the delayed snapshot read completes!
        XCTAssertTrue(store.copyOperationActionFailureLink(using: { urlText in
            pasteboardWrites.append(urlText)
            return true
        }))

        // Release the delayed snapshot read -> MUST NOT write to pasteboard!
        releaseReader.signal()
        wait(for: [copySnapshotDone], timeout: 3.0)
        XCTAssertFalse(snapshotCopied, "H25-16: Superseded delayed snapshot copy must not report success")
        XCTAssertEqual(pasteboardWrites.count, 1, "H25-16: Only Copy Link must have written to pasteboard")
        XCTAssertTrue(pasteboardWrites[0].hasPrefix("https://github.com/xykong/flux-markdown/issues/new"))
    }

    // MARK: - H25-17 (P2): Temporarily unreadable attachment is suspended (not declared missing) during deletion recovery

    @MainActor
    func testH25_17_TemporarilyUnreadableAttachmentSuspendsDeletionRecoveryWithoutMissingBanner() async throws {
        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "h25-17")
        let key = String(repeating: "c", count: 64)
        let job = FeedbackAttachmentJob(
            incident: inc, notes: "n", includeDiagnostics: false, document: "doc",
            displayName: "sample.md", fingerprint: String(repeating: "1", count: 64),
            key: key, receipt: nil, sharePublic: false
        )

        var currentScan = FeedbackAttachmentMetadataScanResult(jobs: [job], unreadableIncidentIDs: [], corruptIncidentIDs: [])
        let controller = FeedbackFollowUpController(
            file: isolation.rootDirectory.appendingPathComponent("h25-17.json"),
            openURL: { _ in true },
            defaults: isolation.defaults,
            attachmentScanProvider: { currentScan }
        )
        controller.revokeAttachmentProviderForTesting = { _, _, _ in .pendingConfirmation }
        XCTAssertEqual(controller.attachmentJobs.count, 1)

        // Trigger pendingConfirmation delete failure -> creates .retryDeleteAttachment
        controller.deleteAttachmentJob(job)
        let hasRetryDelete = await waitUntilAsync {
            controller.scopedFailures[.attachmentDelete(inc.id, key)]?.primaryAction == .retryDeleteAttachment
        }
        XCTAssertTrue(hasRetryDelete)

        // Simulate transient local metadata read failure (incident in unavailableAttachmentIncidentIDs)!
        currentScan = FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [inc.id], corruptIncidentIDs: [])
        controller.reloadAttachmentJobs(explicitRefresh: true)
        let unreadableObserved = await waitUntilAsync { controller.unavailableAttachmentIncidentIDs.contains(inc.id) }
        XCTAssertTrue(unreadableObserved)
        XCTAssertFalse(controller.orderedBannerFailures.contains(where: { $0.primaryAction == .openGitHubIssuesPage }),
                       "H25-17: Unreadable metadata must NOT fabricate a missing-record Open GitHub Issues banner")
        XCTAssertEqual(controller.scopedFailures[.attachmentDelete(inc.id, key)]?.primaryAction, .retryDeleteAttachment,
                       "H25-17: Pending delete retry must be preserved while metadata is temporarily unreadable")

        // When metadata becomes readable again -> pending delete retry is STILL active!
        currentScan = FeedbackAttachmentMetadataScanResult(jobs: [job], unreadableIncidentIDs: [], corruptIncidentIDs: [])
        controller.reloadAttachmentJobs(explicitRefresh: true)
        let recovered = await waitUntilAsync { controller.attachmentJobs.count == 1 && controller.unavailableAttachmentIncidentIDs.isEmpty }
        XCTAssertTrue(recovered)
        XCTAssertEqual(controller.scopedFailures[.attachmentDelete(inc.id, key)]?.primaryAction, .retryDeleteAttachment,
                       "H25-17: Recovered metadata must retain the unresolved delete retry action")
    }

    // MARK: - H25-18 (P2): Automatic discovery respects Unlink Issue exclusion until explicit manual relink

    @MainActor
    func testH25_18_AutomaticDiscoveryRespectsUnlinkExclusionUntilExplicitManualRelink() async throws {
        let storeFile = isolation.rootDirectory.appendingPathComponent("h25-18.json")
        let inc = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var seed = FeedbackFollowUpState()
        seed.register(incident: inc, date: baseDate)
        let issue = FeedbackIssue(number: 518, title: "Tracked issue", body: "", author: "reporter", createdAt: baseDate)
        try seed.associate(incident: inc, candidates: [issue], manual: true)
        let reply = FeedbackReply(id: 51801, author: "maintainer", body: "Fixed", createdAt: baseDate.addingTimeInterval(60))
        seed.merge(number: 518, replies: [reply], compact: false)
        let unreadItem = try XCTUnwrap(seed.unread.first)
        XCTAssertTrue(seed.activate(unreadItem, open: { _ in true }))
        XCTAssertTrue(seed.unread.isEmpty)
        try seed.save(to: storeFile)

        isolation.defaults.set(true, forKey: "feedback.followReplies")
        let controller1 = FeedbackFollowUpController(
            file: storeFile,
            session: makeMockSession(),
            openURL: { _ in true },
            defaults: isolation.defaults
        )
        controller1.confirmUnlinkIssueForTesting = { _, _ in true }
        let unlinkedExp = expectation(description: "unlinked and saved")
        controller1.unlinkIssue(for: inc, expectedIssueNumber: 518) { ok in
            XCTAssertTrue(ok)
            unlinkedExp.fulfill()
        }
        await fulfillment(of: [unlinkedExp], timeout: 3.0)
        let savedExp = expectation(description: "flush after unlink")
        controller1.flushPendingPersistenceForTermination(timeout: 3.0) { ok in
            XCTAssertTrue(ok)
            savedExp.fulfill()
        }
        await fulfillment(of: [savedExp], timeout: 4.0)

        // Feed the exact same Issue #518 (containing the original Incident: marker) and reply into a FRESH controller!
        let isoDate = "2023-11-14T22:13:20Z"
        let issuesJSON = """
        [{"number":518,"title":"Tracked issue","body":"Incident: \(inc.uuidString)","user":{"login":"reporter"},"created_at":"\(isoDate)","updated_at":"\(isoDate)"}]
        """
        let commentsJSON = """
        [{"id":51801,"body":"Fixed","user":{"login":"maintainer"},"created_at":"2023-11-14T22:14:20Z","updated_at":"2023-11-14T22:14:20Z"}]
        """
        var discoveryRequests = 0
        R25MockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues") {
                discoveryRequests += 1
                return (200, req.url, ["Content-Type": "application/json"], Data(issuesJSON.utf8))
            }
            if path.contains("/issues/518/comments") {
                return (200, req.url, ["Content-Type": "application/json"], Data(commentsJSON.utf8))
            }
            return (200, req.url, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let controller2 = FeedbackFollowUpController(
            file: storeFile,
            session: makeMockSession(),
            openURL: { _ in true },
            defaults: isolation.defaults
        )
        controller2.refresh(force: true)
        let synced = await waitUntilAsync { discoveryRequests >= 1 && !controller2.isRefreshingForTesting }
        XCTAssertTrue(synced)
        let reportAfter = try XCTUnwrap(controller2.state.reports.first(where: { $0.incident == inc }))
        XCTAssertNil(reportAfter.issue, "H25-18: Automatic discovery must NOT relink an explicitly unlinked Issue")
        XCTAssertTrue(controller2.state.unread.isEmpty, "H25-18: Acknowledged replies must NOT reopen after unlink")
        XCTAssertTrue(reportAfter.effectiveExcludedIssueNumbers.contains(518))

        // Explicit manual relink clears exclusion and associates cleanly!
        var manualState = controller2.state
        try manualState.associate(incident: inc, candidates: [issue], manual: true, allowExcluded: true)
        let manualReport = try XCTUnwrap(manualState.reports.first(where: { $0.incident == inc }))
        XCTAssertEqual(manualReport.issue?.number, 518)
        XCTAssertFalse(manualReport.effectiveExcludedIssueNumbers.contains(518))
    }

    // MARK: - H25-19 (P2): Quick Look keeps pending ledger when LaunchServices returns nil for saved editor role

    func testH25_19_QuickLookKeepsPendingLedgerWhenCurrentHandlerIsNilThenRestoresOnRecovery() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h25-19-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = isolation.rootDirectory.appendingPathComponent("h25-19.lock")

        let fluxID = "com.xykong.Markdown"
        let savedEditor = "com.example.ThirdPartyEditor"
        let uti = "net.daringfireball.markdown"
        let ledgerPayload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "editorsRestored": false,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed",
            "priorPluginElection": "absent",
            "preEditorRoles": [uti: ["editor": savedEditor]],
        ]
        try JSONSerialization.data(withJSONObject: ledgerPayload).write(to: ledgerURL, options: .atomic)

        // Pass 1: LaunchServices returns nil for the role and aggregate handler -> MUST NOT retire ledger!
        var setCalls1 = 0
        let resolved1 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in nil },
            roleHandlersProvider: { _ in QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { _, _, _ in setCalls1 += 1; return noErr }
        )
        XCTAssertFalse(resolved1, "H25-19: Nil LaunchServices handler lookup must leave reconciliation pending")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path), "H25-19: Ledger must stay on disk while current handler is unknown")
        XCTAssertEqual(setCalls1, 0)

        // Pass 2: LaunchServices recovers and reports FluxMarkdown -> restores savedEditor and retires ledger!
        var liveEditor = fluxID
        var restoredTargets: [String] = []
        let resolved2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in liveEditor },
            roleHandlersProvider: { _ in QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: liveEditor) },
            setRoleHandlerProvider: { _, _, target in
                restoredTargets.append(target)
                liveEditor = target
                return noErr
            }
        )
        XCTAssertTrue(resolved2, "H25-19: Once LaunchServices reports FluxMarkdown, reconciliation must restore and settle")
        XCTAssertEqual(restoredTargets, [savedEditor])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path), "H25-19: Ledger must retire after verified restoration")
    }

    // MARK: - H25-20 (P2): Reopening Appearance mid-write exits loading on both write success and failure

    @MainActor
    func testH25_20_ReopenedTelemetryControllerExitsLoadingOnWriteSuccessAndFailure() async {
        // Case A: Write succeeds while controller B is open
        do {
            let telemetry = UsageTelemetry(directory: isolation.rootDirectory.appendingPathComponent("h25-20-ok", isDirectory: true))
            var completeWrite: ((Bool) -> Void)?
            let ctrlA = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .resolved(.enabled(installationID: "inst-25", disclosed: true)),
                writeCoordinator: .shared,
                readAvailability: { cb in cb(.disabled) },
                writeEnabled: { _, cb in completeWrite = cb },
                presentFailure: { _, _ in }
            )
            ctrlA.applyEnabled(false)

            let ctrlB = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .loading,
                writeCoordinator: .shared,
                readAvailability: { cb in cb(.disabled) },
                presentFailure: { _, _ in }
            )
            ctrlB.refreshAvailability()
            XCTAssertTrue(ctrlB.isUpdating)

            completeWrite?(true)
            let bExited = await waitUntilAsync { !ctrlB.isUpdating && ctrlB.loadState == .resolved(.disabled) }
            XCTAssertTrue(bExited, "H25-20: Reopened controller B must exit loading on write success")
        }

        // Case B: Write fails while controller B is open
        do {
            let telemetry = UsageTelemetry(directory: isolation.rootDirectory.appendingPathComponent("h25-20-fail", isDirectory: true))
            var completeWrite: ((Bool) -> Void)?
            let ctrlA = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .resolved(.enabled(installationID: "inst-25b", disclosed: true)),
                writeCoordinator: .shared,
                readAvailability: { cb in cb(.enabled(installationID: "inst-25b", disclosed: true)) },
                writeEnabled: { _, cb in completeWrite = cb },
                presentFailure: { _, _ in }
            )
            ctrlA.applyEnabled(false)

            let ctrlB = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .loading,
                writeCoordinator: .shared,
                readAvailability: { cb in cb(.enabled(installationID: "inst-25b", disclosed: true)) },
                presentFailure: { _, _ in }
            )
            ctrlB.refreshAvailability()
            XCTAssertTrue(ctrlB.isUpdating)

            completeWrite?(false)
            let bRecovered = await waitUntilAsync {
                !ctrlB.isUpdating && ctrlB.lastFailedWrite?.requestedEnabled == false
            }
            XCTAssertTrue(bRecovered, "H25-20: Reopened controller B must exit loading and expose failure state on write failure")
        }
    }

    // MARK: - H25-21 (P2): Delayed line jump cannot override a newer plain open (and vice versa)

    @MainActor
    func testH25_21_DelayedLineJumpCannotOverrideNewerPlainOpenAndViceVersa() throws {
        let appDelegate = AppDelegate()
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()
        let docURL = isolation.rootDirectory.appendingPathComponent("h25-21.md")
        try "# Line test".write(to: docURL, atomically: true, encoding: .utf8)
        let aliasURL = isolation.rootDirectory.appendingPathComponent("h25-21-alias.md")

        // Case 1: Slow line=80 request arrives FIRST, plain open arrives SECOND and finishes FIRST!
        var resolve1: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var resolve2: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var openCount = 0
        var supersededCount = 0

        let req1 = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(aliasURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)&line=80")!))
        let req2 = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)")!))

        appDelegate.handleDocumentOpenRequest(
            req1, positionStore: posStore, searchStore: searchStore, placementStore: placementStore,
            resolveCanonical: { _, cb in resolve1 = cb },
            openDocument: { _, cb in openCount += 1; cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        appDelegate.handleDocumentOpenRequest(
            req2, positionStore: posStore, searchStore: searchStore, placementStore: placementStore,
            resolveCanonical: { _, cb in resolve2 = cb },
            openDocument: { _, cb in openCount += 1; cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )

        // Newer plain open finishes FIRST, then older line=80 finishes SECOND!
        resolve2?(.success((url: docURL, canonicalPath: docURL.path)))
        resolve1?(.success((url: docURL, canonicalPath: docURL.path)))
        XCTAssertEqual(openCount, 1, "H25-21: Superseded delayed line jump must not run a second open")
        XCTAssertEqual(supersededCount, 1)
        XCTAssertNil(posStore.consume(for: docURL, canonicalPath: docURL.path), "H25-21: No pending jump should remain after newer plain open")

        // Case 2 (reverse): Older plain open arrives FIRST, newer line=42 arrives SECOND and finishes FIRST!
        let posStore2 = DocumentPositionStore()
        var revResolve1: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var revResolve2: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var revOpens = 0
        var revSuperseded = 0

        let plainOld = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(aliasURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)")!))
        let jumpNew = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)&line=42")!))

        appDelegate.handleDocumentOpenRequest(
            plainOld, positionStore: posStore2, searchStore: searchStore, placementStore: placementStore,
            resolveCanonical: { _, cb in revResolve1 = cb },
            openDocument: { _, cb in revOpens += 1; cb(nil, false, nil) },
            onSuperseded: { revSuperseded += 1 }
        )
        appDelegate.handleDocumentOpenRequest(
            jumpNew, positionStore: posStore2, searchStore: searchStore, placementStore: placementStore,
            resolveCanonical: { _, cb in revResolve2 = cb },
            openDocument: { _, cb in revOpens += 1; cb(nil, false, nil) },
            onSuperseded: { revSuperseded += 1 }
        )

        revResolve2?(.success((url: docURL, canonicalPath: docURL.path)))
        revResolve1?(.success((url: docURL, canonicalPath: docURL.path)))
        XCTAssertEqual(revOpens, 1)
        XCTAssertEqual(revSuperseded, 1)
        XCTAssertEqual(posStore2.consume(for: docURL, canonicalPath: docURL.path), .line(42),
                       "H25-21: Delayed older plain open must NOT erase newer line=42 intent")
    }

    // MARK: - H25-22 (P2): Find notification matches TSV opened through a symlinked directory

    @MainActor
    func testH25_22_FindNotificationMatchesTSVOpenedThroughSymlinkedDirectory() throws {
        let physicalDir = isolation.rootDirectory.appendingPathComponent("real-tsv-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: physicalDir, withIntermediateDirectories: true)
        let physicalFile = physicalDir.appendingPathComponent("data.tsv")
        try "col1\tcol2\n1\t2\n".write(to: physicalFile, atomically: true, encoding: .utf8)

        let symlinkDir = isolation.rootDirectory.appendingPathComponent("link-tsv-dir", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: physicalDir)
        let logicalURL = symlinkDir.appendingPathComponent("data.tsv")
        let physicalCanonical = physicalFile.resolvingSymlinksInPath().standardizedFileURL.path

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView

        var executedJS: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            executedJS.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()
        coord.render(
            webView: webView,
            content: "col1\tcol2\n1\t2\n",
            fileURL: logicalURL,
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
        XCTAssertTrue(waitUntil { !executedJS.isEmpty })

        // Seed search request under physical canonical path and post the matching notification!
        let seq = DocumentPositionStore.nextArrivalSequence()
        _ = DocumentPositionStore.searchRequests.setIfNewer(.search, for: logicalURL, canonicalPath: physicalCanonical, arrivalSequence: seq)
        NotificationCenter.default.post(
            name: DocumentPositionStore.notification,
            object: logicalURL,
            userInfo: ["canonicalPath": physicalCanonical, "arrivalSequence": seq]
        )

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            DocumentPositionStore.searchRequests.consume(for: logicalURL, canonicalPath: physicalCanonical) == nil
        }, "H25-22: TSV rendered under symlinked parent must consume matching physical-path Find notification")
    }

    // MARK: - H25-23 (P2): Delayed Quick Look placement handoff cannot undo a subsequent manual window move

    @MainActor
    func testH25_23_DelayedQuickLookHandoffCannotUndoSubsequentManualWindowMove() throws {
        let appDelegate = AppDelegate()
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()
        let docURL = isolation.rootDirectory.appendingPathComponent("h25-23.md")
        try "# Placement".write(to: docURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 600, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        openedWindows.append(win)
        let manualFrame = NSRect(x: 220, y: 180, width: 640, height: 420)
        win.setFrame(manualFrame, display: false)

        // 1. Incoming Find handoff with window frame arrives, resolver held!
        var resolveDelayed: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        let incomingPlacement = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 50, y: 60, width: 700, height: 500), displayID: 1))
        let delayedURL = try XCTUnwrap(DocumentOpenRequest.searchURL(for: docURL, placement: incomingPlacement))
        let delayedReq = try XCTUnwrap(DocumentOpenRequest(url: delayedURL))
        appDelegate.handleDocumentOpenRequest(
            delayedReq,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { _, cb in resolveDelayed = cb },
            openDocument: { _, cb in cb(nil, true, nil) }
        )

        // 2. User manually moves/resizes the window BEFORE delayed resolution completes!
        WindowAccessor.recordUserPlacementInteraction(for: win, stores: [placementStore])

        // 3. Delayed resolution finishes now -> applying pending placement MUST NOT snap window back!
        resolveDelayed?(.success((url: docURL, canonicalPath: docURL.path)))
        WindowAccessor.applyPendingSearchPlacement(to: win, for: docURL, canonicalPath: docURL.path, store: placementStore)
        XCTAssertEqual(win.frame.origin.x, manualFrame.origin.x, accuracy: 1.0,
                       "H25-23: Delayed Quick Look handoff arriving before manual move must NOT override window frame")
        XCTAssertEqual(win.frame.size.width, manualFrame.size.width, accuracy: 1.0)

        // 4. A NEW subsequent request AFTER manual move MUST still be eligible!
        let newSeq = DocumentPositionStore.nextArrivalSequence()
        let newFrame = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 310, y: 210, width: 720, height: 480), displayID: 1))
        _ = placementStore.setIfNewer(newFrame, for: docURL, canonicalPath: docURL.path, arrivalSequence: newSeq)
        let consumed = placementStore.consume(for: docURL, canonicalPath: docURL.path)
        XCTAssertEqual(consumed, newFrame, "H25-23: Subsequent request after manual move must remain valid")
    }

    // MARK: - H25-24 (P3): All six locales emit [COMPLETENESS UNKNOWN] vs [LIMITED PREVIEW] from enum status

    func testH25_24_AllSixLocalesEmitCorrectTSVStdoutMarkerFromCompletenessEnum() throws {
        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        for lang in locales {
            for isUnknown in [true, false] {
                var stdoutPipe: [Int32] = [-1, -1]
                var stderrPipe: [Int32] = [-1, -1]
                XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
                XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
                defer {
                    for fd in [stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] where fd >= 0 {
                        Darwin.close(fd)
                    }
                }
                var capturedStdout = Data()
                let readDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let n = Darwin.read(stdoutPipe[0], &buf, buf.count)
                        if n > 0 { capturedStdout.append(buf, count: n) } else { break }
                    }
                    readDone.signal()
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while Darwin.read(stderrPipe[0], &buf, buf.count) > 0 {}
                }

                let inURL = isolation.rootDirectory.appendingPathComponent("h25-24-\(lang)-\(isUnknown).tsv")
                let outURL = isolation.rootDirectory.appendingPathComponent("h25-24-\(lang)-\(isUnknown).pdf")
                try "a\tb\n1\t2\n".write(to: inURL, atomically: true, encoding: .utf8)

                let exited = expectation(description: "tsv export \(lang) unknown=\(isUnknown)")
                let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { _ in exited.fulfill() })
                exporter.terminalStdoutFDForTesting = stdoutPipe[1]
                exporter.terminalStderrFDForTesting = stderrPipe[1]
                exporter.terminalOutputGraceSecondsForTesting = 0.5
                exporter.recordTSVCompletenessStatusForTesting(
                    statusValue: isUnknown ? nil : ["status": "completed", "tsvLimited": true],
                    evaluationError: nil,
                    byteTruncated: false,
                    languagePreference: lang
                )
                DispatchQueue.global(qos: .userInitiated).async { exporter.finishSuccessForTesting() }
                wait(for: [exited], timeout: 3.0)
                Darwin.close(stdoutPipe[1]); stdoutPipe[1] = -1
                Darwin.close(stderrPipe[1]); stderrPipe[1] = -1
                XCTAssertEqual(readDone.wait(timeout: .now() + 2.0), .success)

                let stdoutText = String(decoding: capturedStdout, as: UTF8.self)
                let expectedPrefix = isUnknown ? "[COMPLETENESS UNKNOWN] " : "[LIMITED PREVIEW] "
                XCTAssertTrue(stdoutText.hasPrefix(expectedPrefix),
                              "H25-24: Locale \(lang) (unknown=\(isUnknown)) must start with \(expectedPrefix); got \(stdoutText)")
            }
        }
    }

    // MARK: - H25-25 (P3): Check Now chains discovery immediately after draining first pending Quick Look registration

    @MainActor
    func testH25_25_CheckNowChainsDiscoveryImmediatelyAfterDrainingFirstQuickLookRegistration() async throws {
        let storeFile = isolation.rootDirectory.appendingPathComponent("h25-25.json")
        let regDir = isolation.rootDirectory.appendingPathComponent("h25-25-direct-regs", isDirectory: true)
        try FileManager.default.createDirectory(at: regDir, withIntermediateDirectories: true)
        isolation.defaults.set(true, forKey: "feedback.followReplies")

        let incID = UUID()
        let reg = PendingDirectFeedbackRegistration(incidentID: incID, date: Date(timeIntervalSince1970: 1_700_000_000), createdAt: Date())
        try reg.persist(in: regDir)

        var discoveryCalls = 0
        R25MockURLProtocol.handler = { req in
            if (req.url?.path ?? "").hasSuffix("/issues") {
                discoveryCalls += 1
            }
            return (200, req.url, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let controller = FeedbackFollowUpController(
            file: storeFile,
            session: makeMockSession(),
            openURL: { _ in true },
            defaults: isolation.defaults,
            directRegistrationDirectory: regDir
        )
        XCTAssertTrue(controller.state.reports.isEmpty)

        // Single forced Check Now on an empty store with 1 pending Quick Look registration!
        controller.refresh(force: true)
        let discovered = await waitUntilAsync(timeout: 4.0) {
            controller.state.reports.contains(where: { $0.incident == incID }) && discoveryCalls >= 1
        }
        XCTAssertTrue(discovered, "H25-25: Check Now must chain discovery immediately after draining the first pending Quick Look registration")
    }
}
