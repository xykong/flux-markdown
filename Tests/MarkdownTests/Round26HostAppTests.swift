import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class R26MockURLProtocol: URLProtocol {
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

/// Regression tests covering ALL 22 Round 26 Host App & CLI findings (`H26-01..H26-22`).
final class Round26HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round26-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R26MockURLProtocol.handler = nil
        resetAllStaticHooks()
        // Never allow any test in this suite to block on a modal NSAlert.
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in }
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R26MockURLProtocol.handler = nil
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
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = nil
        DestinationPublicationQueue.shared.expectationCaptureTimeoutForTesting = nil
        WebRendererHost.beforePDFDestinationProbeHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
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
        FeedbackMaterialWindow.beforeDiscardCommitPointHookForTesting = nil
        FeedbackMaterialWindow.afterDiscardCommitPointHookForTesting = nil
        FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = nil
        FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = nil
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
        DocumentPositionStore.shared.resetHighWaterForTesting()
        DocumentPositionStore.searchRequests.resetHighWaterForTesting()
        DocumentWindowPlacementStore.shared.resetHighWaterForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.preferenceProvider = { AppearancePreference.shared }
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
            GeneralFeedbackDraftStore.failedSaveLockTimeoutForTesting = nil
            GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            GeneralFeedbackDraftStore.discardOperationTimeoutForTesting = nil
            GeneralFeedbackDraftStore.shared.resetRecoveryPersistenceForTesting()
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R26MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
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

    private func drainSpillQueue() {
        let dir = FeedbackMaterialWindow.spillDirectoryForTesting ?? isolation.rootDirectory
        var done = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsAsync(in: dir) {
            done = true
        }
        _ = waitUntil(timeout: 5.0) { done }
    }

    // MARK: - H26-01 (P1): Save Report enforces destination expectation and rejects timed-out capture

    @MainActor
    func testH26_01_SaveReportEnforcesDestinationExpectationAndRejectsTimedOutCapture() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let dest = isolation.rootDirectory.appendingPathComponent("h26-01-report.md")
        let holdEntered = DispatchSemaphore(value: 0)
        let releaseHold = DispatchSemaphore(value: 0)
        let holdTicket = DestinationPublicationQueue.shared.reserveTicket(expectation: .allowOverwrite)
        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: holdTicket, to: dest) { _, _, _, done in
            holdEntered.signal()
            _ = releaseHold.wait(timeout: .now() + 5.0)
            done(.cancelled, nil)
        }
        XCTAssertEqual(holdEntered.wait(timeout: .now() + 2.0), .success)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "REPORT_PAYLOAD_H26_01"
        var saveResult: Bool?
        // Call default production wrapper WITHOUT custom writer: must capture `.mustNotExist` and use `writeAtomicWithExpectation`!
        store.saveReportAsync(to: dest) { ok in
            saveResult = ok
        }
        // Wait briefly for off-main `.mustNotExist` capture, then create independent sentinel bytes at `dest`.
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let sentinel = "INDEPENDENT_SENTINEL_H26_01"
        try sentinel.write(to: dest, atomically: true, encoding: .utf8)
        releaseHold.signal()

        XCTAssertTrue(waitUntil { saveResult != nil })
        XCTAssertEqual(saveResult, false, "H26-01: Save Report must fail rather than overwrite sentinel created after confirmation")
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), sentinel, "H26-01: Sentinel bytes must remain intact")
        XCTAssertEqual(store.failedReportSaves.count, 1, "H26-01: Failed report snapshot must remain recoverable")

        // Part 2: Timed-out destination capture must reject BEFORE invoking even a custom writer and before queue drain reports idle!
        let timeoutDest = isolation.rootDirectory.appendingPathComponent("h26-01-timeout.md")
        let captureBlock = DispatchSemaphore(value: 0)
        DestinationPublicationQueue.shared.expectationCaptureTimeoutForTesting = 0.06
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = { _ in
            _ = captureBlock.wait(timeout: .now() + 2.0)
            return .mustNotExist
        }
        defer { captureBlock.signal() }

        var writerCalled = false
        var timeoutSaveOK: Bool?
        store.saveReportAsync(
            to: timeoutDest,
            writer: { _, _ in writerCalled = true }
        ) { ok in
            timeoutSaveOK = ok
        }
        var drained = false
        DestinationPublicationQueue.shared.flushPendingWritesAsync(timeout: 2.0) { _ in
            drained = true
        }
        XCTAssertTrue(waitUntil { timeoutSaveOK != nil && drained })
        XCTAssertEqual(timeoutSaveOK, false, "H26-01: Timed-out capture must fail save")
        XCTAssertFalse(writerCalled, "H26-01: Writer must NOT execute when expectation capture timed out")
        XCTAssertFalse(FileManager.default.fileExists(atPath: timeoutDest.path))
    }

    // MARK: - H26-02 (P1): ZIP compression and detached retry enforce destination revision checks

    @MainActor
    func testH26_02_ZIPCompressionAndDetachedRetryEnforceDestinationExpectation() throws {
        let workDir = isolation.rootDirectory.appendingPathComponent("h26-02", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // Create a gated fake compressor script that signals entry and waits for a gate file before producing archive bytes.
        let enteredFlag = workDir.appendingPathComponent("compressor.entered")
        let gateFlag = workDir.appendingPathComponent("compressor.go")
        let fakeCompressor = workDir.appendingPathComponent("fake-ditto.sh")
        let script = """
        #!/bin/sh
        out=""
        for arg in "$@"; do out="$arg"; done
        touch "\(enteredFlag.path)"
        i=0
        while [ ! -f "\(gateFlag.path)" ] && [ $i -lt 300 ]; do
          /bin/sleep 0.02
          i=$((i + 1))
        done
        printf 'PK_FAKE_ARCHIVE_FROM_COMPRESSOR' > "$out"
        exit 0
        """
        try script.write(to: fakeCompressor, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCompressor.path)

        let incident = ErrorFeedback.capture(.general, stage: "h26-02")
        let draft = IncidentDraft(incident)
        let window = FeedbackMaterialWindow(draft)
        window.compressorURL = fakeCompressor
        let pkg = try FeedbackReproduction.prepare(
            source: "# Sample",
            mode: "sample",
            diagnostics: "",
            incident: incident.id,
            originalURL: nil,
            resources: [],
            provenance: "test"
        )

        // Part 1: Initial ZIP save — create independent ZIP at destination while compressor is paused!
        let dest1 = workDir.appendingPathComponent("initial.zip")
        var initialResult: Result<URL, Error>?
        window.writePackageAsync(to: dest1, package: pkg) { res in
            initialResult = res
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { FileManager.default.fileExists(atPath: enteredFlag.path) },
                      "Fake compressor must start after destination expectation capture")
        let sentinel1 = Data("INDEPENDENT_ZIP_ONE".utf8)
        try sentinel1.write(to: dest1, options: .atomic)
        try Data().write(to: gateFlag)

        XCTAssertTrue(waitUntil(timeout: 5.0) { initialResult != nil })
        if case .success = initialResult {
            XCTFail("H26-02: Initial ZIP save must fail instead of replacing independent ZIP created during compression")
        }
        XCTAssertEqual(try Data(contentsOf: dest1), sentinel1, "H26-02: Independent ZIP must survive initial save race")

        // Part 2: Detached retry after window close — create independent ZIP at retry destination while compressor runs!
        try? FileManager.default.removeItem(at: enteredFlag)
        try? FileManager.default.removeItem(at: gateFlag)
        let brokenDest = workDir.appendingPathComponent("missing-dir/detached.zip")
        let retryDest = workDir.appendingPathComponent("detached-retry.zip")
        var capturedRetryAction: (() -> Void)?
        var detachedRetryFailures = 0
        window.detachedZIPSaveFailurePresenterForTesting = { _, _, _, retryAction in
            detachedRetryFailures += 1
            if detachedRetryFailures == 1 {
                capturedRetryAction = retryAction
            }
        }
        FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = { retryDest }
        var retryResult: Result<URL, Error>?
        FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = { res in
            retryResult = res
        }
        // Fail initial write into an uncreatable file path (make parent a regular file) AFTER closing window so detached presenter runs!
        let blockerFile = workDir.appendingPathComponent("missing-dir")
        try Data("file-not-dir".utf8).write(to: blockerFile)
        try Data().write(to: gateFlag)
        var initialDetachedDone = false
        window.writePackageAsync(to: brokenDest, package: pkg) { _ in
            initialDetachedDone = true
        }
        window.window?.close()
        XCTAssertTrue(waitUntil(timeout: 5.0) { initialDetachedDone && capturedRetryAction != nil },
                      "Detached failure presenter must supply retry action after window closes")

        // Reset compressor gate and invoke detached retry!
        try? FileManager.default.removeItem(at: enteredFlag)
        try? FileManager.default.removeItem(at: gateFlag)
        capturedRetryAction?()
        XCTAssertTrue(waitUntil(timeout: 4.0) { FileManager.default.fileExists(atPath: enteredFlag.path) })
        let sentinel2 = Data("INDEPENDENT_ZIP_TWO".utf8)
        try sentinel2.write(to: retryDest, options: .atomic)
        try Data().write(to: gateFlag)

        XCTAssertTrue(waitUntil(timeout: 5.0) { retryResult != nil })
        if case .success = retryResult {
            XCTFail("H26-02: Detached ZIP retry must fail instead of replacing independent ZIP created during compression")
        }
        XCTAssertEqual(try Data(contentsOf: retryDest), sentinel2, "H26-02: Independent ZIP must survive detached retry race")
        XCTAssertGreaterThanOrEqual(detachedRetryFailures, 2, "H26-02: Failed detached retry must surface recoverable failure again")
    }

    // MARK: - H26-03 (P1): Saving oldest draft preserves new sibling added after assembly and before retry

    @MainActor
    func testH26_03_SavingOldestDraftPreservesNewSiblingAfterAssemblyAndBeforeCleanupRetry() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-03-spill", isDirectory: true)
        let failedSpillDir = isolation.rootDirectory.appendingPathComponent("h26-03-failed", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: failedSpillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedSpillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        // Create 10 archived drafts + 1 active draft so eviction triggers on oldest (draft #1).
        store.notes = "OLDEST_DRAFT_NOTES"
        let oldestID = store.trackingIncident.id
        let origSpill = try writeSpillFixture(in: spillDir, filename: "\(oldestID.uuidString).json", sampleText: "ORIGINAL_MATERIAL_V1")
        // Register that oldestID has disk materials by running a quick export supplement scan.
        let seeded = expectation(description: "seed oldest disk material awareness")
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID, forceDiskScan: true) { _ in seeded.fulfill() }
        wait(for: [seeded], timeout: 3.0)

        for i in 2...11 {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "DRAFT_\(i)"
        }
        XCTAssertEqual(store.oldestEvictableDraftIfStartingNewReport?.id, oldestID)

        // Part 1: Insert a new sibling AFTER material assembly, right before report write!
        let exportURL = isolation.rootDirectory.appendingPathComponent("h26-03-export.md")
        var addedSiblingURL: URL?
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL }
        GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = { _ in
            addedSiblingURL = try? self.writeSpillFixture(
                in: spillDir,
                filename: "\(oldestID.uuidString).draft-9999999999999999-00000001-sibling.json",
                sampleText: "CONCURRENT_SIBLING_V2_DO_NOT_DELETE"
            )
        }

        var exportDone = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { _ in
            exportDone = true
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { exportDone && !store.archivedMaterialCleanupFailures.isEmpty })
        let exportedText = try String(contentsOf: exportURL, encoding: .utf8)
        XCTAssertTrue(exportedText.contains("ORIGINAL_MATERIAL_V1"))
        XCTAssertFalse(exportedText.contains("CONCURRENT_SIBLING_V2_DO_NOT_DELETE"),
                       "H26-03: Exported report does not contain the sibling written after assembly")
        let sibURL = try XCTUnwrap(addedSiblingURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibURL.path),
                      "H26-03: Concurrent sibling absent from export MUST survive automatic cleanup")
        XCTAssertTrue(FileManager.default.fileExists(atPath: origSpill.path),
                      "H26-03: Archive must be preserved when inventory diverges")
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == oldestID }),
                      "H26-03: Oldest draft must stay recoverable for review after inventory divergence")
        XCTAssertEqual(store.archivedMaterialCleanupFailures.first?.inventoryChanged, true)

        // Part 2: Insert a new sibling BETWEEN a failed initial cleanup and `retryArchivedMaterialCleanup`!
        GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store2.notes = "OLDEST_RETRY_NOTES"
        let oldestID2 = store2.trackingIncident.id
        _ = try writeSpillFixture(in: spillDir, filename: "\(oldestID2.uuidString).json", sampleText: "RETRY_MATERIAL_V1")
        let seeded2 = expectation(description: "seed oldest2")
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID2, forceDiskScan: true) { _ in seeded2.fulfill() }
        wait(for: [seeded2], timeout: 3.0)
        for i in 2...11 {
            store2.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store2.notes = "RETRY_DRAFT_\(i)"
        }
        let exportURL2 = isolation.rootDirectory.appendingPathComponent("h26-03-export2.md")
        store2.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store2.saveArchivedDraftDestinationProviderForTesting = { _ in exportURL2 }
        // Fail initial cleanup unlink once!
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        var export2Done = false
        store2.startNewReportWithEvictionCheck(preserveCurrent: true) { _ in export2Done = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { export2Done && store2.archivedMaterialCleanupFailures.contains(where: { $0.id == oldestID2 }) })

        // Now restore normal unlink, insert a NEW sibling on disk, and retry cleanup!
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = nil
        let lateSibling = try writeSpillFixture(
            in: spillDir,
            filename: "\(oldestID2.uuidString).draft-9999999999999999-00000002-late.json",
            sampleText: "LATE_SIBLING_BEFORE_RETRY"
        )
        var retryOK: Bool?
        store2.retryArchivedMaterialCleanup(oldestID2) { ok in retryOK = ok }
        XCTAssertTrue(waitUntil(timeout: 5.0) { retryOK != nil })
        XCTAssertEqual(retryOK, false, "H26-03: Cleanup retry must reject deletion when a new sibling appeared after export")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lateSibling.path),
                      "H26-03: Late sibling inserted before cleanup retry MUST survive")
        XCTAssertTrue(store2.previousDrafts.contains(where: { $0.id == oldestID2 }))
    }

    // MARK: - H26-04 (P1): Restore duplicate cleanup verifies survivor and each duplicate under lock

    @MainActor
    func testH26_04_RestoreDuplicateCleanupProtectsChangedDuplicateAndMissingSurvivor() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-04-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Case A: Two identical files A and B; during conflict prompt, B is replaced with unique edits!
        let incA = ErrorFeedback.capture(.general, stage: "h26-04-a")
        let fileA = try writeSpillFixture(in: spillDir, filename: "\(incA.id.uuidString).json", sampleText: "DUPLICATE_BODY")
        let fileB = try writeSpillFixture(in: spillDir, filename: "\(incA.id.uuidString).draft-1.json", sampleText: "DUPLICATE_BODY")

        let winA = FeedbackMaterialWindow(IncidentDraft(incA))
        XCTAssertTrue(waitUntil(timeout: 4.0) { winA.hasCompletedInitialSpillProbeForTesting })
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in
            _ = try? self.writeSpillFixture(
                in: spillDir,
                filename: fileB.lastPathComponent,
                sampleText: "UNIQUE_NEW_EDITS_AT_B"
            )
            return .useRestored
        }
        winA.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { !winA.isSpillRestoreInFlightForTesting })
        drainSpillQueue()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path), "Survivor A must exist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path),
                      "H26-04: Replaced duplicate B MUST NOT be deleted by stale pathname")
        let bContent = try String(contentsOf: fileB, encoding: .utf8)
        XCTAssertTrue(bContent.contains("UNIQUE_NEW_EDITS_AT_B"))

        // Case B: Two identical files C and D; during conflict prompt, survivor C disappears -> D must survive!
        let incB = ErrorFeedback.capture(.general, stage: "h26-04-b")
        let fileC = try writeSpillFixture(in: spillDir, filename: "\(incB.id.uuidString).json", sampleText: "LAST_COPY_BODY")
        let fileD = try writeSpillFixture(in: spillDir, filename: "\(incB.id.uuidString).draft-1.json", sampleText: "LAST_COPY_BODY")

        let winB = FeedbackMaterialWindow(IncidentDraft(incB))
        XCTAssertTrue(waitUntil(timeout: 4.0) { winB.hasCompletedInitialSpillProbeForTesting })
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in
            try? FileManager.default.removeItem(at: fileC)
            return .useRestored
        }
        winB.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { !winB.isSpillRestoreInFlightForTesting })
        drainSpillQueue()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileC.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileD.path),
                      "H26-04: Unchanged duplicate D MUST survive when survivor C disappears before removal")
    }

    // MARK: - H26-05 (P1): Single disk conflict protects small live edits on quit and close

    @MainActor
    func testH26_05_SingleDiskConflictProtectsSmallLiveEditsAtQuitAndClose() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-05-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Part 1: Quit after single disk conflict without choosing a version!
        let inc1 = ErrorFeedback.capture(.general, stage: "h26-05-quit")
        let origFile1 = try writeSpillFixture(in: spillDir, filename: "\(inc1.id.uuidString).json", sampleText: "OLDER_DISK_VERSION_1")

        let probeEntered1 = DispatchSemaphore(value: 0)
        let releaseProbe1 = DispatchSemaphore(value: 0)
        let signaledLock1 = NSLock()
        var didSignal1 = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url.lastPathComponent == origFile1.lastPathComponent {
                signaledLock1.lock()
                let first = !didSignal1
                didSignal1 = true
                signaledLock1.unlock()
                if first {
                    probeEntered1.signal()
                    _ = releaseProbe1.wait(timeout: .now() + 4.0)
                }
            }
            return try Data(contentsOf: url)
        }
        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        FeedbackMaterialWindow.registerRetainedForTesting(win1)
        XCTAssertEqual(probeEntered1.wait(timeout: .now() + 2.0), .success)
        win1.setSourceTextForTesting("SMALL_UNIQUE_LIVE_EDIT_QUIT")
        releaseProbe1.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { win1.hasCompletedInitialSpillProbeForTesting && win1.hasSpillConflictForTesting })
        FeedbackMaterialWindow.spillFileReaderForTesting = nil

        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchID, "H26-05: Termination must start a durable spill save for small live edits after single disk conflict")
        var flushedOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 4.0) { ok in flushedOK = ok }
        XCTAssertTrue(waitUntil(timeout: 5.0) { flushedOK != nil })
        XCTAssertEqual(flushedOK, true)

        let files1 = spillJSONFiles(in: spillDir, for: inc1.id)
        XCTAssertGreaterThanOrEqual(files1.count, 2, "H26-05: Both older disk file and new live edit sibling must exist on disk")
        let contents1 = try files1.map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(contents1.contains(where: { $0.contains("OLDER_DISK_VERSION_1") }))
        XCTAssertTrue(contents1.contains(where: { $0.contains("SMALL_UNIQUE_LIVE_EDIT_QUIT") }))

        // Part 2: Normal window close after single disk conflict must also write a durable sibling!
        let inc2 = ErrorFeedback.capture(.general, stage: "h26-05-close")
        let origFile2 = try writeSpillFixture(in: spillDir, filename: "\(inc2.id.uuidString).json", sampleText: "OLDER_DISK_VERSION_2")
        let probeEntered2 = DispatchSemaphore(value: 0)
        let releaseProbe2 = DispatchSemaphore(value: 0)
        let signaledLock2 = NSLock()
        var didSignal2 = false
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url.lastPathComponent == origFile2.lastPathComponent {
                signaledLock2.lock()
                let first = !didSignal2
                didSignal2 = true
                signaledLock2.unlock()
                if first {
                    probeEntered2.signal()
                    _ = releaseProbe2.wait(timeout: .now() + 4.0)
                }
            }
            return try Data(contentsOf: url)
        }
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        XCTAssertEqual(probeEntered2.wait(timeout: .now() + 2.0), .success)
        win2.setSourceTextForTesting("SMALL_UNIQUE_LIVE_EDIT_CLOSE")
        releaseProbe2.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { win2.hasCompletedInitialSpillProbeForTesting && win2.hasSpillConflictForTesting })
        FeedbackMaterialWindow.spillFileReaderForTesting = nil

        let nsWin2 = try XCTUnwrap(win2.window)
        let allowedImmediateClose = win2.windowShouldClose(nsWin2)
        XCTAssertFalse(allowedImmediateClose, "H26-05: Window close must persist small conflicting live edit asynchronously first")
        XCTAssertTrue(waitUntil(timeout: 5.0) { self.spillJSONFiles(in: spillDir, for: inc2.id).count >= 2 })
        let contents2 = try spillJSONFiles(in: spillDir, for: inc2.id).map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(contents2.contains(where: { $0.contains("OLDER_DISK_VERSION_2") }))
        XCTAssertTrue(contents2.contains(where: { $0.contains("SMALL_UNIQUE_LIVE_EDIT_CLOSE") }))
    }

    // MARK: - H26-06 (P1): Transient recovery read error preserves report across dismissals and relaunch

    @MainActor
    func testH26_06_TransientPayloadAndIndexReadErrorsPreserveReportsOnNextLaunch() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-06-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        // Seed two valid spilled failed reports A and B.
        let seedStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        seedStore.notes = "REPORT_ALPHA_H26_06"
        var s1 = false
        seedStore.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("a.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in s1 = true }
        XCTAssertTrue(waitUntil { s1 && seedStore.failedReportSaves.first?.spilledSnapshotURL != nil })
        let idA = try XCTUnwrap(seedStore.failedReportSaves.first?.id)
        let urlA = try XCTUnwrap(seedStore.failedReportSaves.first?.spilledSnapshotURL)

        seedStore.startNewReport(preserveCurrent: false)
        seedStore.notes = "REPORT_BETA_H26_06"
        var s2 = false
        seedStore.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("b.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in s2 = true }
        XCTAssertTrue(waitUntil { s2 && seedStore.failedReportSaves.count == 2 && seedStore.failedReportSaves.allSatisfy { $0.spilledSnapshotURL != nil } })
        let idB = try XCTUnwrap(seedStore.failedReportSaves.first(where: { $0.id != idA })?.id)

        // Launch 2: Inject a one-shot I/O error reading A; B restores; dismiss B and drain!
        var failedAOnce = false
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            if url.lastPathComponent == urlA.lastPathComponent && !failedAOnce {
                failedAOnce = true
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try Data(contentsOf: url)
        }
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rec2 = false
        store2.reconcilePersistedFailedSavesOnLaunch { rec2 = true }
        XCTAssertTrue(waitUntil { rec2 })
        XCTAssertTrue(store2.hasIncompleteFailedSaveInventory)
        XCTAssertEqual(store2.failedReportSaves.map(\.id), [idB])

        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
        var dismissedB = false
        store2.dismissFailedReportSave(idB) { dismissedB = true }
        XCTAssertTrue(waitUntil { dismissedB })

        // Launch 3 (healthy storage): A MUST STILL BE INDEXED AND RESTORED BYTE-FOR-BYTE!
        let store3 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rec3 = false
        store3.reconcilePersistedFailedSavesOnLaunch { rec3 = true }
        XCTAssertTrue(waitUntil { rec3 })
        XCTAssertEqual(store3.failedReportSaves.map(\.id), [idA],
                       "H26-06: Transiently unreadable report A must survive dismissing B and restore on healthy launch")
        var copiedA: String?
        _ = store3.copyFailedReportSnapshot(idA, using: { text in copiedA = text; return true }) { _ in }
        XCTAssertTrue(waitUntil { copiedA != nil })
        XCTAssertTrue(copiedA?.contains("REPORT_ALPHA_H26_06") == true)

        // Part 2: First whole-index read fails transiently, then unrelated new save C fails -> BOTH A and C survive!
        var failedIndexOnce = false
        GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = { url in
            if !failedIndexOnce {
                failedIndexOnce = true
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try Data(contentsOf: url)
        }
        let store4 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rec4 = false
        store4.reconcilePersistedFailedSavesOnLaunch { rec4 = true }
        XCTAssertTrue(waitUntil { rec4 })
        XCTAssertTrue(store4.hasIncompleteFailedSaveInventory)

        GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
        store4.notes = "REPORT_GAMMA_H26_06"
        var s3 = false
        store4.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("c.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in s3 = true }
        XCTAssertTrue(waitUntil { s3 && store4.failedReportSaves.first?.spilledSnapshotURL != nil })
        let idC = try XCTUnwrap(store4.failedReportSaves.first?.id)

        let store5 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rec5 = false
        store5.reconcilePersistedFailedSavesOnLaunch { rec5 = true }
        XCTAssertTrue(waitUntil { rec5 })
        XCTAssertEqual(Set(store5.failedReportSaves.map(\.id)), Set([idA, idC]),
                       "H26-06: Saving unrelated C after a transient index error must merge with and preserve A")
    }

    // MARK: - H26-07 (P1): Two app instances merge recovery index and protect in-flight spills

    @MainActor
    func testH26_07_TwoInstancesMergeRecoveryIndexAndReconcileProtectsInFlightSpill() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-07-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        // Both stores load the empty baseline before either writes.
        let storeA = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let storeB = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rA = false, rB = false
        storeA.reconcilePersistedFailedSavesOnLaunch { rA = true }
        storeB.reconcilePersistedFailedSavesOnLaunch { rB = true }
        XCTAssertTrue(waitUntil { rA && rB })

        // Persist report A in storeA, then report B in storeB.
        storeA.notes = "INSTANCE_A_REPORT"
        var doneA = false
        storeA.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("a.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in doneA = true }
        XCTAssertTrue(waitUntil { doneA && storeA.failedReportSaves.first?.spilledSnapshotURL != nil })
        let idA = try XCTUnwrap(storeA.failedReportSaves.first?.id)

        storeB.notes = "INSTANCE_B_REPORT"
        var doneB = false
        storeB.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("b.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in doneB = true }
        XCTAssertTrue(waitUntil { doneB && storeB.failedReportSaves.first?.spilledSnapshotURL != nil })
        let idB = try XCTUnwrap(storeB.failedReportSaves.first?.id)

        let storeC = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rC = false
        storeC.reconcilePersistedFailedSavesOnLaunch { rC = true }
        XCTAssertTrue(waitUntil { rC })
        XCTAssertEqual(Set(storeC.failedReportSaves.map(\.id)), Set([idA, idB]),
                       "H26-07: Second instance must merge rather than erase first instance's recovery index entry")

        // Part 2: Pause writer 1 between payload write and index publish while store 2 reconciles!
        let pauseLock = NSLock()
        var enteredPublishPause = false
        let releasePublishPause = DispatchSemaphore(value: 0)
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = { _ in
            pauseLock.lock()
            enteredPublishPause = true
            pauseLock.unlock()
            _ = releasePublishPause.wait(timeout: .now() + 4.0)
        }
        let storeD = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        storeD.notes = "IN_FLIGHT_UNINDEXED_REPORT"
        var doneD = false
        storeD.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("d.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in doneD = true }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            pauseLock.lock(); defer { pauseLock.unlock() }
            return enteredPublishPause
        }, "H26-07: Writer 1 must reach pre-index-publish pause")
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil

        let storeReconcile = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rConcurrent = false
        storeReconcile.reconcilePersistedFailedSavesOnLaunch { rConcurrent = true }
        releasePublishPause.signal()
        XCTAssertTrue(waitUntil { doneD && rConcurrent })
        let idD = try XCTUnwrap(storeD.failedReportSaves.first?.id)
        let urlD = try XCTUnwrap(storeD.failedReportSaves.first?.spilledSnapshotURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urlD.path),
                      "H26-07: Concurrent reconciliation must not delete an in-flight writer's spill payload")

        let verifyStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rVerify = false
        verifyStore.reconcilePersistedFailedSavesOnLaunch { rVerify = true }
        XCTAssertTrue(waitUntil { rVerify })
        XCTAssertEqual(Set(verifyStore.failedReportSaves.map(\.id)), Set([idA, idB, idD]))
    }

    // MARK: - H26-08 (P2): Repeating a failed save preserves the sole spilled disk copy

    @MainActor
    func testH26_08_RepeatingFailedSavePreservesOnlySpilledDiskCopy() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-08-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 8 * 1024

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let body1 = String(repeating: "A", count: 6 * 1024)
        let body2 = String(repeating: "B", count: 5 * 1024)
        store.notes = body1
        let inc1 = store.trackingIncident
        var s1 = false
        store.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("r1.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in s1 = true }
        XCTAssertTrue(waitUntil { s1 && store.failedReportSaves.count == 1 })
        let row1ID = try XCTUnwrap(store.failedReportSaves.first?.id)

        store.startNewReport(preserveCurrent: true)
        store.notes = body2
        var s2 = false
        store.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("r2.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in s2 = true }
        XCTAssertTrue(waitUntil { s2 && store.failedReportSaves.first(where: { $0.id == row1ID })?.spilledSnapshotURL != nil })
        let row2ID = try XCTUnwrap(store.failedReportSaves.first(where: { $0.id != row1ID })?.id)

        // Dismiss row 2 so resident memory now fits under 8 KiB, restore incident 1, and repeat identical save failure!
        var d2 = false
        store.dismissFailedReportSave(row2ID) { d2 = true }
        XCTAssertTrue(waitUntil { d2 })
        XCTAssertTrue(store.restorePreviousDraft(inc1.id))

        var sRepeat = false
        store.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("r1-again.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in sRepeat = true }
        XCTAssertTrue(waitUntil { sRepeat })
        var waited = false
        store.waitForPendingRecoveryPersistenceAsync(timeout: 3.0) { _ in waited = true }
        XCTAssertTrue(waitUntil { waited })

        // Reconcile in a fresh store: row 1 MUST still exist on disk and load cleanly!
        let freshStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var recFresh = false
        freshStore.reconcilePersistedFailedSavesOnLaunch { recFresh = true }
        XCTAssertTrue(waitUntil { recFresh })
        XCTAssertEqual(freshStore.failedReportSaves.map(\.id), [row1ID],
                       "H26-08: Repeating a failed save must reuse/preserve the spilled disk copy instead of deleting it")
        var loadedText: String?
        _ = freshStore.copyFailedReportSnapshot(row1ID, using: { t in loadedText = t; return true }) { _ in }
        XCTAssertTrue(waitUntil { loadedText != nil })
        XCTAssertTrue(loadedText?.contains(body1) == true)
    }

    // MARK: - H26-09 (P2): CLI export rejects newer PDF created while older export renders

    @MainActor
    func testH26_09_CLIExportPreservesNewerPDFCreatedDuringRenderAndAllowsUnchangedControl() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h26-09", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inputURL = dir.appendingPathComponent("notes.md")
        try "# H26-09 CLI Export Test\n\nHello world.".write(to: inputURL, atomically: true, encoding: .utf8)

        let hostAppURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        let hostBundle = try XCTUnwrap(Bundle(url: hostAppURL), "FluxMarkdown.app bundle must exist alongside test bundle")

        // Case 1: Default output PDF absent at start, then independent newer PDF appears before final probe!
        let newerPDFURL = dir.appendingPathComponent("notes.pdf")
        let newerBytes = Data("%PDF-1.7\n%NEWER_EXPORT_SENTINEL\n".utf8)
        WebRendererHost.beforePDFDestinationProbeHook = {
            try? newerBytes.write(to: newerPDFURL, options: .atomic)
        }
        var exitCode1: Int32?
        let exp1 = CLIExporter(
            rawInputURL: inputURL,
            outputURL: newerPDFURL,
            timeoutSeconds: 20,
            exitHandler: { code in exitCode1 = code }
        )
        exp1.rendererBundleForTesting = hostBundle
        exp1.renderingPreferencesProvider = { WebRendererHost.RenderingPreferences() }
        exp1.run()
        XCTAssertTrue(waitUntil(timeout: 20.0) { exitCode1 != nil }, "CLI export 1 must settle")
        WebRendererHost.beforePDFDestinationProbeHook = nil
        XCTAssertNotEqual(exitCode1, 0, "H26-09: Stale CLI export must fail with nonzero exit when destination appeared during render")
        XCTAssertEqual(try Data(contentsOf: newerPDFURL), newerBytes,
                       "H26-09: Newer PDF created while older export rendered must survive untouched")

        // Case 2 (control): Pre-existing output PDF left unchanged during render MUST succeed and replace it!
        let existingPDFURL = dir.appendingPathComponent("existing.pdf")
        let oldBytes = Data("%PDF-1.4\n%OLD_PREEXISTING\n".utf8)
        try oldBytes.write(to: existingPDFURL, options: .atomic)
        var exitCode2: Int32?
        let exp2 = CLIExporter(
            rawInputURL: inputURL,
            outputURL: existingPDFURL,
            timeoutSeconds: 20,
            exitHandler: { code in exitCode2 = code }
        )
        exp2.rendererBundleForTesting = hostBundle
        exp2.renderingPreferencesProvider = { WebRendererHost.RenderingPreferences() }
        exp2.run()
        XCTAssertTrue(waitUntil(timeout: 20.0) { exitCode2 != nil }, "CLI export 2 must settle")
        XCTAssertEqual(exitCode2, 0, "H26-09: Control export targeting an unchanged pre-existing PDF must succeed")
        let replacedBytes = try Data(contentsOf: existingPDFURL)
        XCTAssertNotEqual(replacedBytes, oldBytes)
        XCTAssertTrue(replacedBytes.starts(with: Data("%PDF-".utf8)))
    }

    // MARK: - H26-10 (P2): Delayed combined search request cannot reopen or reposition after newer plain open

    @MainActor
    func testH26_10_DelayedCombinedSearchRequestSupersededByNewerPlainOpen() throws {
        let appDelegate = AppDelegate()
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()
        let docURL = isolation.rootDirectory.appendingPathComponent("h26-10.md")
        try "# H26-10".write(to: docURL, atomically: true, encoding: .utf8)
        let aliasURL = isolation.rootDirectory.appendingPathComponent("h26-10-alias.md")

        let encodedAlias = aliasURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let encodedDoc = docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let combinedReq = try XCTUnwrap(DocumentOpenRequest(
            url: URL(string: "markdownpreview://open?path=\(encodedAlias)&line=42&find=1&frame=10,20,600,400&screen=1")!
        ))
        let plainReq = try XCTUnwrap(DocumentOpenRequest(
            url: URL(string: "markdownpreview://open?path=\(encodedDoc)")!
        ))

        var resolveCombined: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var resolvePlain: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var openCount = 0
        var supersededCount = 0
        var notificationCount = 0
        let obs = NotificationCenter.default.addObserver(
            forName: DocumentPositionStore.notification,
            object: nil,
            queue: .main
        ) { note in
            if (note.userInfo?["canonicalPath"] as? String) == docURL.path {
                notificationCount += 1
            }
        }
        defer { NotificationCenter.default.removeObserver(obs) }

        appDelegate.handleDocumentOpenRequest(
            combinedReq,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { _, cb in resolveCombined = cb },
            openDocument: { _, cb in openCount += 1; cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        appDelegate.handleDocumentOpenRequest(
            plainReq,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { _, cb in resolvePlain = cb },
            openDocument: { _, cb in openCount += 1; cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )

        // Newer plain open resolves FIRST, then delayed combined (line + find + frame) resolves SECOND!
        resolvePlain?(.success((url: docURL, canonicalPath: docURL.path)))
        resolveCombined?(.success((url: docURL, canonicalPath: docURL.path)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertEqual(openCount, 1, "H26-10: Superseded delayed combined search request must NOT open a second time")
        XCTAssertEqual(supersededCount, 1)
        XCTAssertEqual(notificationCount, 1, "H26-10: Superseded request must NOT post a second view notification")
        XCTAssertNil(posStore.consume(for: docURL, canonicalPath: docURL.path))
        XCTAssertNil(searchStore.consume(for: docURL, canonicalPath: docURL.path),
                     "H26-10: No stale pending Find request may survive after newer plain open")
        XCTAssertNil(placementStore.consume(for: docURL, canonicalPath: docURL.path),
                     "H26-10: No stale pending window frame may survive after newer plain open")
    }

    // MARK: - H26-11 (P2): Fresh TSV preview preserves native reading history, documentId, and Back navigation

    @MainActor
    func testH26_11_FreshTSVPreviewReceivesDocumentIDReadingStateAndNativeBackHistory() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h26-11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let firstDoc = dir.appendingPathComponent("first.md")
        let tsvURL = dir.appendingPathComponent("fresh.tsv")
        try "# First".write(to: firstDoc, atomically: true, encoding: .utf8)
        try "a\tb\n1\t2\n".write(to: tsvURL, atomically: true, encoding: .utf8)
        let canonicalTSV = ReadingJourneyStore.path(tsvURL)
        let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: canonicalTSV)

        // Preload stored reading state & native Back history (first.md -> fresh.tsv) in shared ReadingJourneyStore.
        let prevState = ReadingSnapshot(id: "sec1", hash: "", index: 0, top: 0, scrollY: 120, zoom: 1.25)
        ReadingJourneyStore.shared.save(prevState, for: tsvURL, canonicalPath: canonicalTSV)
        ReadingJourneyStore.shared.followedLink(
            from: firstDoc,
            state: .initial,
            to: tsvURL,
            originCanonicalPath: ReadingJourneyStore.path(firstDoc),
            targetCanonicalPath: canonicalTSV
        )
        XCTAssertTrue(ReadingJourneyStore.shared.canBack)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView

        var capturedJS: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            capturedJS.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()
        coord.render(
            webView: webView,
            content: "a\tb\n1\t2\n",
            fileURL: tsvURL,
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
        XCTAssertTrue(waitUntil(timeout: 3.0) { !capturedJS.isEmpty })
        let js = try XCTUnwrap(capturedJS.last)
        XCTAssertTrue(js.contains("\"documentId\":\"\(expectedDocID)\""),
                      "H26-11: Fresh TSV preview must pass non-empty canonical documentId in render options")
        XCTAssertTrue(js.contains("\"readingState\""),
                      "H26-11: Fresh TSV preview must pass initial native readingState in render options")
        // Verify native save and Back navigation accept the exact canonical documentId emitted to the TSV renderer!
        let genMatch = try XCTUnwrap(js.range(of: "\"documentGeneration\":\""))
        let genRest = js[genMatch.upperBound...]
        let genEnd = try XCTUnwrap(genRest.firstIndex(of: "\""))
        let docGen = String(genRest[..<genEnd])
        let updatedSnapshot = ReadingSnapshot(id: "sec2", hash: "", index: 1, top: 10, scrollY: 240, zoom: 1.5)
        ReadingJourneyBridge.handleBody(
            ["action": "save", "generation": docGen, "documentId": expectedDocID, "state": updatedSnapshot.object],
            webView: webView,
            url: tsvURL,
            canonicalPath: canonicalTSV,
            generation: docGen,
            allowNavigation: true,
            allowSave: true
        )
        XCTAssertEqual(ReadingJourneyStore.shared.state(canonicalPath: canonicalTSV)?.scrollY, 240,
                       "H26-11: Native reading state save must succeed for fresh TSV documentId")
        let prevBack = ReadingJourneyStore.shared.canBack
        XCTAssertTrue(prevBack)
        let stepped = ReadingJourneyStore.shared.step(-1, from: tsvURL, state: updatedSnapshot, canonicalPath: canonicalTSV)
        XCTAssertEqual(stepped?.path, ReadingJourneyStore.path(firstDoc),
                       "H26-11: Native Back navigation from fresh TSV must step back to previous document")
    }

    // MARK: - H26-12 (P2): Retrying unreadable draft preserves explicit session diagnostics opt-out

    @MainActor
    func testH26_12_SingleCopyUnreadableRetryPreservesLiveDiagnosticsOptOut() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-12-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incident = ErrorFeedback.capture(.general, stage: "h26-12")
        let spillFile = try writeSpillFixture(
            in: spillDir,
            filename: "\(incident.id.uuidString).json",
            sampleText: "RESTORED_BODY_HIGH_DIAG_REV",
            includeDiagnostics: true,
            diagnosticsEditRevision: 20,
            explicitDiagnosticsChoice: true
        )

        // Fail initial probe once.
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url.lastPathComponent == spillFile.lastPathComponent {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            throw CocoaError(.fileReadNoSuchFile)
        }
        let draft = IncidentDraft(incident)
        let window = FeedbackMaterialWindow(draft)
        XCTAssertTrue(waitUntil(timeout: 4.0) { window.hasCompletedInitialSpillProbeForTesting })

        // User explicitly turns diagnostics OFF in this session without editing material text!
        window.setIncludeDiagnosticsForTesting(false)
        XCTAssertFalse(window.draft.includeDiagnostics)
        XCTAssertFalse(window.includeDiagnosticsStateForTesting)

        // Restore readability and retry!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        window.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            !window.isSpillRestoreInFlightForTesting && window.sampleTextForTesting == "RESTORED_BODY_HIGH_DIAG_REV"
        })

        XCTAssertFalse(window.draft.includeDiagnostics,
                       "H26-12: Single-copy unreadable retry must NOT reverse an explicit session diagnostics opt-out")
        XCTAssertFalse(window.includeDiagnosticsStateForTesting)
        XCTAssertGreaterThan(window.draft.diagnosticsEditRevision, 20,
                             "H26-12: Live opt-out revision must be rebased above restored disk revision")
        // Verify ZIP prepared from this draft contains empty diagnostics.txt when opt-out was preserved!
        let pkg = try FeedbackReproduction.prepare(
            source: window.sampleTextForTesting,
            mode: "sample",
            diagnostics: window.draft.includeDiagnostics ? window.draft.report : "",
            incident: incident.id,
            originalURL: nil,
            resources: [],
            provenance: "test"
        )
        let diagEntry = pkg.entries.first(where: { $0.name == "diagnostics.txt" })
        XCTAssertTrue(diagEntry == nil || diagEntry?.data.isEmpty == true,
                      "H26-12: ZIP diagnostics.txt must be empty when opt-out was preserved")
    }

    // MARK: - H26-13 (P2): Failed report diagnostics opt-out persists across relaunch

    @MainActor
    func testH26_13_FailedReportDiagnosticsOptOutPersistsAcrossRelaunch() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-13-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store1.notes = "DIAG_OPTOUT_PERSIST_REPORT"
        var saved1 = false
        store1.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("r.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in saved1 = true }
        XCTAssertTrue(waitUntil { saved1 && store1.failedReportSaves.first?.spilledSnapshotURL != nil })
        let rowID = try XCTUnwrap(store1.failedReportSaves.first?.id)
        XCTAssertEqual(store1.failedReportSaves.first?.includeFailureDiagnostics, true)

        // Toggle opt-out OFF through the exact UI binding without any other list mutation!
        let binding = store1.failedReportSaveDiagnosticsBinding(for: rowID)
        binding.wrappedValue = false
        var flushed = false
        store1.waitForPendingRecoveryPersistenceAsync(timeout: 3.0) { ok in flushed = ok }
        XCTAssertTrue(waitUntil { flushed })

        // Reopen in a fresh store and capture the reporting draft!
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var rec2 = false
        store2.reconcilePersistedFailedSavesOnLaunch { rec2 = true }
        XCTAssertTrue(waitUntil { rec2 })
        XCTAssertEqual(store2.failedReportSaves.first(where: { $0.id == rowID })?.includeFailureDiagnostics, false,
                       "H26-13: Diagnostics opt-out must persist in recovery index across relaunch")

        var capturedDraft: IncidentDraft?
        store2.discardFailureReportHandlerForTesting = { draft, _ in capturedDraft = draft }
        store2.reportFailedReportSave(rowID, review: false)
        XCTAssertEqual(capturedDraft?.includeDiagnostics, false,
                       "H26-13: Reporting restored failure must honor persisted diagnostics opt-out")
    }

    // MARK: - H26-14 (P2): Copy This Snapshot & Save Elsewhere gate unverifiable material baselines

    @MainActor
    func testH26_14_UnverifiableMaterialBaselineRequiresApprovalBeforeCopyOrSave() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-14-spill", isDirectory: true)
        let failedSpillDir = isolation.rootDirectory.appendingPathComponent("h26-14-failed", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: failedSpillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = failedSpillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "BASE_OLDEST_REPORT"
        let oldestID = store.trackingIncident.id
        let spillFile = try writeSpillFixture(in: spillDir, filename: "\(oldestID.uuidString).json", sampleText: "INITIAL_UNREADABLE_TEXT")
        let seeded = expectation(description: "seed oldest awareness")
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(for: oldestID, forceDiskScan: true) { _ in seeded.fulfill() }
        wait(for: [seeded], timeout: 3.0)

        for i in 2...11 {
            store.startNewReport(preserveCurrent: true, allowEvictingOldest: false)
            store.notes = "DRAFT_\(i)"
        }

        // First material read FAILS -> unverifiable baseline!
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if url.lastPathComponent == spillFile.lastPathComponent {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            throw CocoaError(.fileReadNoSuchFile)
        }
        store.confirmOldestDraftEvictionForTesting = { _ in .saveAndDiscardOldest }
        store.saveArchivedDraftDestinationProviderForTesting = { _ in self.isolation.rootDirectory.appendingPathComponent("h26-14-evict.md") }
        var evictSettled = false
        store.startNewReportWithEvictionCheck(preserveCurrent: true) { _ in evictSettled = true }
        XCTAssertTrue(waitUntil { evictSettled && store.failedReportSaves.first?.spilledSnapshotURL != nil })
        let failedID = try XCTUnwrap(store.failedReportSaves.first?.id)
        XCTAssertEqual(store.failedReportSaves.first?.unverifiableMaterialBaseline, true)

        // Replace disk material with different text while local edit counter is unchanged!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        _ = try writeSpillFixture(in: spillDir, filename: spillFile.lastPathComponent, sampleText: "LATER_PRIVATE_DOCUMENT_TEXT")

        // Copy This Snapshot (without explicit approval) MUST NOT write clipboard bytes!
        var copiedBytes: String?
        var copyResult: Bool?
        _ = store.copyFailedReportSnapshot(failedID, allowChangedMaterials: false, using: { text in
            copiedBytes = text
            return true
        }) { ok in copyResult = ok }
        XCTAssertTrue(waitUntil { copyResult != nil })
        XCTAssertEqual(copyResult, false, "H26-14: Copy This Snapshot must block when baseline was unverifiable")
        XCTAssertNil(copiedBytes, "H26-14: Clipboard must NOT receive later disk text without explicit approval")
        XCTAssertEqual(store.failedReportSaves.first(where: { $0.id == failedID })?.materialsDriftDetected, true,
                       "H26-14: Current-version review controls must be activated")

        // Save Elsewhere (without explicit approval) MUST NOT write file bytes!
        let retryURL = isolation.rootDirectory.appendingPathComponent("h26-14-retry.md")
        var retryResult: Bool?
        store.retrySaveFailedReportSnapshot(failedID, to: retryURL, allowChangedMaterials: false) { ok in
            retryResult = ok
        }
        XCTAssertTrue(waitUntil { retryResult != nil })
        XCTAssertEqual(retryResult, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: retryURL.path))

        // Persist across restart and confirm unverifiable baseline STILL blocks until approved!
        var drained = false
        store.waitForPendingRecoveryPersistenceAsync(timeout: 3.0) { _ in drained = true }
        XCTAssertTrue(waitUntil { drained })

        let freshStore = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var recFresh = false
        freshStore.reconcilePersistedFailedSavesOnLaunch { recFresh = true }
        XCTAssertTrue(waitUntil { recFresh })
        let restoredRow = try XCTUnwrap(freshStore.failedReportSaves.first(where: { $0.id == failedID }))
        XCTAssertTrue(restoredRow.unverifiableMaterialBaseline)
        XCTAssertTrue(restoredRow.materialsDriftDetected)

        // H29-11 & H30-02: When the original parent draft no longer exists after restart, first explicit
        // Current Version activation identifies that ONLY the frozen report snapshot remains; second
        // activation exports ONLY that stored frozen snapshot (never later-read disk text, even if
        // disk materials change again between clicks!).
        var firstReviewOK: Bool?
        _ = freshStore.copyFailedReportSnapshot(failedID, allowChangedMaterials: true, using: { _ in
            XCTFail("Missing-parent frozen report review must occur before clipboard copy")
            return true
        }) { ok in firstReviewOK = ok }
        XCTAssertTrue(waitUntil { firstReviewOK != nil })
        XCTAssertEqual(firstReviewOK, false)
        XCTAssertEqual(freshStore.failedReportSaves.first(where: { $0.id == failedID })?.frozenReportExportReviewed, true)

        // Mutate disk materials AGAIN between click 1 and click 2; frozen export must still emit ONLY the promised frozen snapshot!
        _ = try writeSpillFixture(in: spillDir, filename: spillFile.lastPathComponent, sampleText: "BETWEEN_CLICKS_PRIVATE_TEXT")

        var approvedCopy: String?
        var approvedOK: Bool?
        _ = freshStore.copyFailedReportSnapshot(failedID, allowChangedMaterials: true, using: { text in
            approvedCopy = text
            return true
        }) { ok in approvedOK = ok }
        XCTAssertTrue(waitUntil { approvedOK != nil })
        XCTAssertEqual(approvedOK, true)
        XCTAssertFalse(approvedCopy?.contains("LATER_PRIVATE_DOCUMENT_TEXT") == true,
                       "H30-02: Frozen-snapshot confirmation must NOT append later-read disk document text")
        XCTAssertFalse(approvedCopy?.contains("BETWEEN_CLICKS_PRIVATE_TEXT") == true,
                       "H30-02: Frozen-snapshot confirmation must NOT append text changed between clicks")
        XCTAssertTrue(approvedCopy?.contains(oldestID.uuidString) == true,
                      "H30-02: Frozen snapshot must contain the stored base report")
    }

    // MARK: - H26-15 (P2): Relinking same Issue during unlink persistence survives and persists

    @MainActor
    func testH26_15_RelinkingSameIssueDuringUnlinkPersistenceSurvivesAndPersists() async throws {
        let stateFile = isolation.rootDirectory.appendingPathComponent("h26-15-followup.json")
        let incident = ErrorFeedback.capture(.general, stage: "h26-15")
        let issueURL = URL(string: "https://github.com/xykong/flux-markdown/issues/77")!
        let issue77 = FeedbackIssue(number: 77, title: "Tracked issue 77", body: "", author: "reporter", createdAt: Date())

        var seed = FeedbackFollowUpState()
        seed.register(incident: incident.id, date: incident.date)
        try seed.associate(incident: incident.id, candidates: [issue77], manual: true, allowExcluded: true)
        try seed.save(to: stateFile)

        let session = makeMockSession()
        R26MockURLProtocol.handler = { req in
            let body = try JSONSerialization.data(withJSONObject: [
                "number": 77,
                "title": "Tracked issue 77",
                "html_url": issueURL.absoluteString,
                "body": "Incident: \(incident.id.uuidString)",
                "user": ["login": "reporter"],
                "created_at": "2026-12-24T00:00:00Z",
            ])
            return (200, req.url, ["Content-Type": "application/json"], body)
        }

        let ctrl = FeedbackFollowUpController(
            file: stateFile,
            session: session,
            openURL: { _ in true },
            defaults: isolation.defaults
        )
        ctrl.start()
        let loaded = await waitUntilAsync { ctrl.state.reports.first(where: { $0.incident == incident.id })?.issue?.number == 77 }
        XCTAssertTrue(loaded)

        // Hold the unlink write at `beforePersistWriteHook`!
        let unlinkEntered = DispatchSemaphore(value: 0)
        let releaseUnlink = DispatchSemaphore(value: 0)
        let hookLock = NSLock()
        var blockedOnce = false
        ctrl.beforePersistWriteHook = {
            hookLock.lock()
            let shouldBlock = !blockedOnce
            blockedOnce = true
            hookLock.unlock()
            if shouldBlock {
                unlinkEntered.signal()
                _ = releaseUnlink.wait(timeout: .now() + 5.0)
            }
        }
        ctrl.confirmUnlinkIssueForTesting = { _, _ in true }
        ctrl.unlinkIssue(for: incident.id, expectedIssueNumber: 77)
        XCTAssertEqual(unlinkEntered.wait(timeout: .now() + 2.0), .success)

        // Manually relink Issue #77 BEFORE the unlink write finishes!
        ctrl.link(issueURL.absoluteString, incident: incident.id)
        let relinkedLocally = await waitUntilAsync {
            ctrl.state.reports.first(where: { $0.incident == incident.id })?.issue?.number == 77
        }
        XCTAssertTrue(relinkedLocally, "Manual relink verification must finish while unlink write is still blocked")

        // Release the blocked unlink write and drain ALL pending persistence writes!
        releaseUnlink.signal()
        await ctrl.waitForPersistenceForTesting()
        let settledOnDisk = await waitUntilAsync {
            (try? FeedbackFollowUpState.loadIfPresent(from: stateFile))?.reports
                .first(where: { $0.incident == incident.id })?.issue?.number == 77
        }
        XCTAssertTrue(settledOnDisk, "H26-15: Relinking Issue #77 during unlink persistence must survive rebase and persist")
        let diskFinal = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: stateFile))
        let diskReport = try XCTUnwrap(diskFinal.reports.first(where: { $0.incident == incident.id }))
        XCTAssertEqual(diskReport.issue?.number, 77)
        XCTAssertFalse(diskReport.effectiveExcludedIssueNumbers.contains(77),
                       "H26-15: Relinked Issue #77 must be removed from excludedIssueNumbers on disk")

        // Control: Stale second window without manual relinking MUST NOT resurrect an unlinked Issue!
        let staleCtrl = FeedbackFollowUpController(
            file: stateFile,
            session: session,
            openURL: { _ in true },
            defaults: isolation.defaults
        )
        staleCtrl.start()
        let staleLoaded = await waitUntilAsync {
            staleCtrl.state.reports.first(where: { $0.incident == incident.id })?.issue?.number == 77
        }
        XCTAssertTrue(staleLoaded)

        // Unlink externally on disk.
        _ = try FeedbackFollowUpState.updateAtomically(at: stateFile) { disk in
            _ = disk.unlinkIssue(incident: incident.id, expectedIssueNumber: 77)
        }
        // Trigger an unrelated write in `staleCtrl` (register a new incident) -> must preserve disk unlink!
        staleCtrl.register(ErrorFeedback.capture(.general, stage: "h26-15-control"))
        await staleCtrl.waitForPersistenceForTesting()
        let controlDisk = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: stateFile))
        XCTAssertNil(controlDisk.reports.first(where: { $0.incident == incident.id })?.issue,
                     "H26-15 control: Stale copy without manual relink must preserve disk unlink")
    }

    // MARK: - H26-16 (P2): Resolving final failed save clears quit warning while remaining failure keeps blocking

    @MainActor
    func testH26_16_ResolvingFinalFailedSaveClearsQuitWarningWhileOtherFailureStillBlocks() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-16-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        // Case 1: Spill succeeds, index write fails once; restore storage, save row elsewhere -> quit warning clears!
        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store1.notes = "INDEX_FAIL_ONCE_REPORT"
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        var s1 = false
        store1.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("fail.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in s1 = true }
        XCTAssertTrue(waitUntil { s1 })
        XCTAssertTrue(store1.hasPendingRecoveryPersistence, "Failed index write must block clean quit")
        let row1ID = try XCTUnwrap(store1.failedReportSaves.first?.id)

        // Restore healthy index writer and save row elsewhere!
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
        let recoveredDest = isolation.rootDirectory.appendingPathComponent("recovered.md")
        var retryOK: Bool?
        store1.retrySaveFailedReportSnapshot(row1ID, to: recoveredDest) { ok in retryOK = ok }
        XCTAssertTrue(waitUntil { retryOK == true && !store1.hasPendingRecoveryPersistence })
        var waiterOK: Bool?
        store1.waitForPendingRecoveryPersistenceAsync(timeout: 2.0) { ok in waiterOK = ok }
        XCTAssertTrue(waitUntil { waiterOK != nil })
        XCTAssertEqual(waiterOK, true, "H26-16: Resolving final failed save must clear recovery quit warning")

        // Case 2: Row A fails payload spill, then Row B is added & dismissed -> Row A MUST still block clean quit!
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store2.notes = "SPILL_FAIL_ROW_A"
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        var sA = false
        store2.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("failA.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in sA = true }
        XCTAssertTrue(waitUntil { sA })
        XCTAssertTrue(store2.hasPendingRecoveryPersistence)
        let rowAID = try XCTUnwrap(store2.failedReportSaves.first?.id)

        // Keep Row A's spill file failing while allowing Row B to spill & be dismissed cleanly!
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = { data, dest in
            if dest.lastPathComponent.contains(rowAID.uuidString) {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PrivateFileWriter.writeAtomic(data, to: dest)
        }
        store2.startNewReport(preserveCurrent: false)
        store2.notes = "SPILL_OK_ROW_B"
        var sB = false
        store2.saveReportAsync(to: isolation.rootDirectory.appendingPathComponent("failB.md"), writer: { _, _ in throw CocoaError(.fileWriteUnknown) }) { _ in sB = true }
        XCTAssertTrue(waitUntil { sB && store2.failedReportSaves.count == 2 })
        let rowBID = try XCTUnwrap(store2.failedReportSaves.first(where: { $0.id != rowAID })?.id)
        var dB = false
        store2.dismissFailedReportSave(rowBID) { dB = true }
        XCTAssertTrue(waitUntil { dB })

        XCTAssertTrue(store2.hasPendingRecoveryPersistence,
                      "H26-16: Unresolved spill failure for Row A must keep blocking clean quit after Row B is dismissed")
        var waiter2OK: Bool?
        store2.waitForPendingRecoveryPersistenceAsync(timeout: 2.0) { ok in waiter2OK = ok }
        XCTAssertTrue(waitUntil { waiter2OK != nil })
        XCTAssertEqual(waiter2OK, false)
    }

    // MARK: - H26-17 (P2): Late unwound discard clears its stale quit marker while preserving newer failure

    @MainActor
    func testH26_17_LateUnwoundDiscardClearsStaleQuitMarkerAndPreservesNewerFailure() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-17-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Case 1: Late unlink succeeds after unwind -> both banner and unresolved quit failure clear!
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let incID = store.trackingIncident.id
        _ = try writeSpillFixture(in: spillDir, filename: "\(incID.uuidString).json", sampleText: "DISCARD_ME_LATE")
        let unlinkEntered = DispatchSemaphore(value: 0)
        let releaseUnlink = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = { url in
            unlinkEntered.signal()
            _ = releaseUnlink.wait(timeout: .now() + 5.0)
            try FileManager.default.removeItem(at: url)
        }
        var discardDone = false
        store.discardCurrentDraft { _ in discardDone = true }
        XCTAssertEqual(unlinkEntered.wait(timeout: .now() + 2.0), .success)

        // Cancel quit / thaw while unlink is already past cancellation check!
        store.thawAfterCancelledTermination()
        XCTAssertTrue(waitUntil { discardDone })
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures, "Unwound discard initially records failure")
        XCTAssertNotNil(store.discardMaterialsFailure)

        // Release final unlink -> succeeds late!
        releaseUnlink.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            store.discardMaterialsFailure == nil && !FeedbackMaterialWindow.hasUnresolvedSpillFailures
        }, "H26-17: Late unwound discard success with no newer edits must clear both banner and unresolved quit failure")

        // Case 2: A newer independent failure for the same incident MUST survive the late discard completion!
        let inc2 = ErrorFeedback.capture(.general, stage: "h26-17-case2").id
        _ = try writeSpillFixture(in: spillDir, filename: "\(inc2.uuidString).json", sampleText: "DISCARD_CASE2")
        let entered2 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = { url in
            entered2.signal()
            _ = release2.wait(timeout: .now() + 5.0)
            try FileManager.default.removeItem(at: url)
        }
        let workerID2 = FeedbackMaterialWindow.discardArchivedMaterials(for: inc2) { _, _ in }
        XCTAssertEqual(entered2.wait(timeout: .now() + 2.0), .success)
        FeedbackMaterialWindow.unwindStalledDiscard(for: inc2, workerID: workerID2)
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures)

        // Trigger a newer independent discard failure on the rotated queue for `inc2` (bounded lock timeout)!
        FeedbackMaterialWindow.productionDiscardUnlinkForTesting = nil
        FeedbackMaterialWindow.spillLockTimeoutForTesting = 0.08
        var newerFailed = false
        FeedbackMaterialWindow.discardArchivedMaterials(for: inc2) { ok, _ in
            XCTAssertFalse(ok)
            newerFailed = true
        }
        XCTAssertTrue(waitUntil(timeout: 4.0) { newerFailed })
        FeedbackMaterialWindow.spillLockTimeoutForTesting = nil

        // Now release the OLD unwound discard's unlink -> newer independent failure MUST survive!
        release2.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                      "H26-17: Newer independent failure for the same incident must NOT be cleared by an older unwound discard")
    }

    // MARK: - H26-18 (P2): Keep Open preserves missing-backing prompt on next close and allows clean quit after save

    @MainActor
    func testH26_18_KeepOpenPreservesMissingBackingDivergencePromptAndQuitSave() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-18-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // Case 1: Restore small file, delete externally, close -> Keep Open -> close again -> Save Current Copy -> clean quit!
        let inc1 = ErrorFeedback.capture(.general, stage: "h26-18-save")
        let file1 = try writeSpillFixture(in: spillDir, filename: "\(inc1.id.uuidString).json", sampleText: "SMALL_RESTORED_H26_18")
        let win1 = FeedbackMaterialWindow(IncidentDraft(inc1))
        FeedbackMaterialWindow.registerRetainedForTesting(win1)
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            win1.hasCompletedInitialSpillProbeForTesting && win1.sampleTextForTesting == "SMALL_RESTORED_H26_18"
        })
        try FileManager.default.removeItem(at: file1)

        var promptCount = 0
        FeedbackMaterialWindow.confirmBackingFileDivergenceForTesting = { _, _ in
            promptCount += 1
            return promptCount == 1 ? .keepOpen : .saveCurrentCopy
        }
        let nsWin1 = try XCTUnwrap(win1.window)
        XCTAssertFalse(win1.windowShouldClose(nsWin1))
        XCTAssertTrue(waitUntil(timeout: 4.0) { promptCount == 1 })
        XCTAssertFalse(win1.isClosedForTesting, "Keep Open must leave window open")

        // Second close MUST re-prompt instead of silently caching only in RAM!
        XCTAssertFalse(win1.windowShouldClose(nsWin1),
                       "H26-18: Second close after Keep Open must re-prompt instead of silently dropping to RAM")
        XCTAssertEqual(promptCount, 2, "H26-18: Reconciliation prompt must fire again on second close")
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            win1.isClosedForTesting && !self.spillJSONFiles(in: spillDir, for: inc1.id).isEmpty
        }, "H26-18: Choosing Save Current Copy must write a surviving spill file and close")
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                       "H26-18: Ordinary quit must succeed after saving a fresh replacement")

        // Case 2: Explicit Accept External Deletion on second close NEVER recreates old file!
        let inc2 = ErrorFeedback.capture(.general, stage: "h26-18-accept")
        let file2 = try writeSpillFixture(in: spillDir, filename: "\(inc2.id.uuidString).json", sampleText: "DELETE_ACCEPTED_H26_18")
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            win2.hasCompletedInitialSpillProbeForTesting && win2.sampleTextForTesting == "DELETE_ACCEPTED_H26_18"
        })
        try FileManager.default.removeItem(at: file2)

        var promptCount2 = 0
        FeedbackMaterialWindow.confirmBackingFileDivergenceForTesting = { _, _ in
            promptCount2 += 1
            return promptCount2 == 1 ? .keepOpen : .acceptExternalDeletion
        }
        let nsWin2 = try XCTUnwrap(win2.window)
        XCTAssertFalse(win2.windowShouldClose(nsWin2))
        XCTAssertTrue(waitUntil(timeout: 4.0) { promptCount2 == 1 })
        XCTAssertFalse(win2.windowShouldClose(nsWin2))
        XCTAssertTrue(waitUntil(timeout: 4.0) { win2.isClosedForTesting })
        drainSpillQueue()
        XCTAssertTrue(spillJSONFiles(in: spillDir, for: inc2.id).isEmpty,
                      "H26-18: Accepting external deletion must NOT recreate the removed file")
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures)
    }

    // MARK: - H26-19 (P2): Interrupted discard transactions recover pre-commit drafts and clean post-commit staged files

    @MainActor
    func testH26_19_InterruptedDiscardRecoveryAndQuotaAccounting() throws {
        let liveDir = isolation.rootDirectory.appendingPathComponent("h26-19-live", isDirectory: true)
        let preCommitDir = isolation.rootDirectory.appendingPathComponent("h26-19-precommit", isDirectory: true)
        let postCommitDir = isolation.rootDirectory.appendingPathComponent("h26-19-postcommit", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: preCommitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: postCommitDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = liveDir

        let incID = ErrorFeedback.capture(.general, stage: "h26-19").id
        let origName = "\(incID.uuidString).json"
        _ = try writeSpillFixture(in: liveDir, filename: origName, sampleText: "STAGED_DRAFT_H26_19")

        func snapshotDirectory(from src: URL, to dst: URL) {
            let items = (try? FileManager.default.contentsOfDirectory(at: src, includingPropertiesForKeys: nil)) ?? []
            for item in items where item.lastPathComponent != ".spill.lock" {
                try? FileManager.default.copyItem(at: item, to: dst.appendingPathComponent(item.lastPathComponent))
            }
        }

        // Snapshot exact directory state RIGHT BEFORE and RIGHT AFTER commit point!
        FeedbackMaterialWindow.beforeDiscardCommitPointHookForTesting = { _ in
            snapshotDirectory(from: liveDir, to: preCommitDir)
        }
        FeedbackMaterialWindow.afterDiscardCommitPointHookForTesting = { _ in
            snapshotDirectory(from: liveDir, to: postCommitDir)
        }
        var discardOK: Bool?
        FeedbackMaterialWindow.discardArchivedMaterials(for: incID) { ok, _ in discardOK = ok }
        XCTAssertTrue(waitUntil(timeout: 4.0) { discardOK == true })
        FeedbackMaterialWindow.beforeDiscardCommitPointHookForTesting = nil
        FeedbackMaterialWindow.afterDiscardCommitPointHookForTesting = nil

        // Subcase A: Pre-commit crash recovery MUST restore the exact draft JSON and leave zero staged/tx files!
        var preDone = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsAsync(in: preCommitDir) { preDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { preDone })
        let restoredFile = preCommitDir.appendingPathComponent(origName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: restoredFile.path),
                      "H26-19: Uncommitted interrupted discard must restore exact original draft on startup")
        XCTAssertTrue(try String(contentsOf: restoredFile, encoding: .utf8).contains("STAGED_DRAFT_H26_19"))
        let preLeftovers = try FileManager.default.contentsOfDirectory(at: preCommitDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".flux-discard-") }
        XCTAssertTrue(preLeftovers.isEmpty, "H26-19: Zero staged/journal files may remain after pre-commit recovery")

        // Subcase B: Post-commit crash recovery MUST finish deleting staged files and leave zero unaccounted bytes!
        var postDone = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsAsync(in: postCommitDir) { postDone = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { postDone })
        let postLeftovers = try FileManager.default.contentsOfDirectory(at: postCommitDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != ".spill.lock" }
        XCTAssertTrue(postLeftovers.isEmpty,
                      "H26-19: Committed interrupted discard must remove staged private drafts and journal on startup")

        // Subcase C: Pending staged `.flux-discard-stage-*.tmp` bytes MUST count toward spill quota!
        let quotaDir = isolation.rootDirectory.appendingPathComponent("h26-19-quota", isDirectory: true)
        try FileManager.default.createDirectory(at: quotaDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = quotaDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 16
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 4096
        let activeStage = quotaDir.appendingPathComponent(".flux-discard-stage-\(UUID().uuidString).tmp")
        try Data(repeating: 0x41, count: 3800).write(to: activeStage)

        let incQ = ErrorFeedback.capture(.general, stage: "h26-19-quota")
        let winQ = FeedbackMaterialWindow(IncidentDraft(incQ))
        FeedbackMaterialWindow.registerRetainedForTesting(winQ)
        XCTAssertTrue(waitUntil(timeout: 4.0) { winQ.hasCompletedInitialSpillProbeForTesting })
        winQ.setSourceTextForTesting(String(repeating: "Q", count: 500))
        let batchQ = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchQ)
        var quotaSaveOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchQ, timeout: 4.0) { ok in quotaSaveOK = ok }
        XCTAssertTrue(waitUntil(timeout: 4.0) { quotaSaveOK != nil })
        XCTAssertEqual(quotaSaveOK, false, "H26-19: Pending staged discard bytes must count toward spill total quota")
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeStage.path),
                      "H26-19: Active staged discard file must NOT be deleted by quota eviction")
    }

    // MARK: - H26-20 (P2): Spill watchdogs and quit cancellation never call lstat on main thread

    @MainActor
    func testH26_20_SpillWatchdogsAndQuitThawNeverCallLstatOnMainThread() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h26-20-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 16
        FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08

        let mainThreadLstatLock = NSLock()
        var mainThreadLstatCount = 0
        PrivateFileWriter.lstatRevisionProviderForTesting = { url in
            if Thread.isMainThread {
                mainThreadLstatLock.lock()
                mainThreadLstatCount += 1
                mainThreadLstatLock.unlock()
            }
            var st = stat()
            let rc = url.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return -1 }
                return Darwin.lstat(p, &st)
            }
            guard rc == 0 else { return nil }
            return BoundedFileReader.FileRevisionSnapshot(st)
        }

        // Helper that holds predecessor retirement AFTER exclusive commit has already happened!
        func exerciseBlockedPostCommit(mode: String) throws {
            let inc = ErrorFeedback.capture(.general, stage: "h26-20-\(mode)")
            _ = try writeSpillFixture(in: spillDir, filename: "\(inc.id.uuidString).json", sampleText: "INITIAL_\(mode)_TEXT")
            FeedbackMaterialWindow.spillFileRemoverForTesting = nil
            let win = FeedbackMaterialWindow(IncidentDraft(inc))
            FeedbackMaterialWindow.registerRetainedForTesting(win)
            XCTAssertTrue(waitUntil(timeout: 4.0) {
                win.hasCompletedInitialSpillProbeForTesting && win.sampleTextForTesting == "INITIAL_\(mode)_TEXT"
            })
            win.setSourceTextForTesting("UPDATED_OVERSIZED_\(mode)_PAYLOAD_0123456789")

            let removeEntered = DispatchSemaphore(value: 0)
            let releaseRemove = DispatchSemaphore(value: 0)
            let removeLock = NSLock()
            var didBlockRemove = false
            FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
                removeLock.lock()
                let first = !didBlockRemove
                didBlockRemove = true
                removeLock.unlock()
                if first {
                    removeEntered.signal()
                    _ = releaseRemove.wait(timeout: .now() + 4.0)
                }
                try FileManager.default.removeItem(at: url)
            }

            if mode == "close" {
                let nsWin = try XCTUnwrap(win.window)
                XCTAssertFalse(win.windowShouldClose(nsWin))
                XCTAssertEqual(removeEntered.wait(timeout: .now() + 2.0), .success)
                // Wait for close watchdog while storage removal is still blocked!
                var mainCallbackRan = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { mainCallbackRan = true }
                XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillSaveInFlightForTesting && mainCallbackRan })
            } else if mode == "termination" {
                _ = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
                XCTAssertEqual(removeEntered.wait(timeout: .now() + 2.0), .success)
                var mainCallbackRan = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { mainCallbackRan = true }
                XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isSpillSaveInFlightForTesting && mainCallbackRan })
            } else if mode == "thaw" {
                FeedbackMaterialWindow.busyOperationTimeoutForTesting = 5.0
                _ = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
                XCTAssertEqual(removeEntered.wait(timeout: .now() + 2.0), .success)
                FeedbackMaterialWindow.thawAfterCancelledTermination()
                var mainCallbackRan = false
                DispatchQueue.main.async { mainCallbackRan = true }
                XCTAssertTrue(waitUntil(timeout: 1.0) { !win.isSpillSaveInFlightForTesting && mainCallbackRan })
                FeedbackMaterialWindow.busyOperationTimeoutForTesting = 0.08
            }

            // Release blocked predecessor removal and reset hook BEFORE closing window so the next
            // iteration starts on a completely clean spill worker!
            releaseRemove.signal()
            FeedbackMaterialWindow.spillFileRemoverForTesting = nil
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            win.window?.close()
            drainSpillQueue()
        }

        try exerciseBlockedPostCommit(mode: "close")
        try exerciseBlockedPostCommit(mode: "termination")
        try exerciseBlockedPostCommit(mode: "thaw")

        // Also cover the `Keep Both` merge watchdog path!
        let incMerge = ErrorFeedback.capture(.general, stage: "h26-20-merge")
        _ = try writeSpillFixture(in: spillDir, filename: "\(incMerge.id.uuidString).json", sampleText: "MERGE_DISK_A")
        _ = try writeSpillFixture(in: spillDir, filename: "\(incMerge.id.uuidString).draft-1.json", sampleText: "MERGE_DISK_B")
        let winMerge = FeedbackMaterialWindow(IncidentDraft(incMerge))
        FeedbackMaterialWindow.registerRetainedForTesting(winMerge)
        XCTAssertTrue(waitUntil(timeout: 4.0) { winMerge.hasCompletedInitialSpillProbeForTesting && winMerge.hasSpillConflictForTesting })
        let releaseMergeRemove = DispatchSemaphore(value: 0)
        let mergeLock = NSLock()
        var mergeBlockedOnce = false
        var mergeEnteredFlag = false
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        FeedbackMaterialWindow.spillFileRemoverForTesting = { url in
            mergeLock.lock()
            let first = !mergeBlockedOnce
            mergeBlockedOnce = true
            if first { mergeEnteredFlag = true }
            mergeLock.unlock()
            if first {
                _ = releaseMergeRemove.wait(timeout: .now() + 4.0)
            }
            try FileManager.default.removeItem(at: url)
        }
        winMerge.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            mergeLock.lock(); defer { mergeLock.unlock() }
            return mergeEnteredFlag
        }, "H26-20: Keep Both merge must reach post-commit predecessor removal")
        var mergeMainCallbackRan = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { mergeMainCallbackRan = true }
        XCTAssertTrue(waitUntil(timeout: 2.0) { !winMerge.isSpillSaveInFlightForTesting && mergeMainCallbackRan })
        releaseMergeRemove.signal()
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        winMerge.window?.close()
        drainSpillQueue()

        mainThreadLstatLock.lock()
        let observedMainLstats = mainThreadLstatCount
        mainThreadLstatLock.unlock()
        XCTAssertEqual(observedMainLstats, 0,
                       "H26-20: Spill watchdogs and quit cancellation thaw must NEVER call PrivateFileWriter.lstatRevision on the main thread")
    }

    // MARK: - H26-21 (P2): Quick Look rollback rejects contradictory writtenUserHasOrdered values

    func testH26_21_QuickLookRollbackRejectsContradictoryWrittenUserHasOrdered() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h26-21", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func makeBaseV2Ledger(writtenUserHasOrdered: Any?) -> [String: Any] {
            var dict: [String: Any] = [
                "schemaVersion": 2,
                "transactionID": UUID().uuidString,
                "transactionState": "active",
                "editorsRestored": true,
                "hasPreDisplayOrder": false,
                "hasPreUserHasOrdered": false,
                "wroteDisplayOrder": false,
                "displayOrderIntent": false,
                "wroteUserHasOrdered": true,
                "userHasOrderedIntent": true,
                "wrotePluginElection": false,
                "pluginElectionRollbackState": "not-needed",
            ]
            if let writtenUserHasOrdered {
                dict["writtenUserHasOrdered"] = writtenUserHasOrdered
            }
            return dict
        }

        let badCases: [(label: String, value: Any?)] = [
            ("false", false),
            ("missing", nil),
            ("string", "true"),
            ("int-1", 1),
        ]

        for bad in badCases {
            let ledgerURL = dir.appendingPathComponent("bad-\(bad.label).json")
            let data = try JSONSerialization.data(withJSONObject: makeBaseV2Ledger(writtenUserHasOrdered: bad.value), options: [.sortedKeys])
            try data.write(to: ledgerURL, options: .atomic)

            var commands: [[String]] = []
            let ok = QuickLookRegistration.reconcileInterruptedGUILedger(
                at: ledgerURL,
                runner: { exe, args in
                    commands.append([exe] + args)
                    return RegistrationCommandResult(status: 0, output: "")
                },
                orderSnapshotProvider: {
                    QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .valid(true))
                }
            )
            XCTAssertFalse(ok, "H26-21: Contradictory/malformed writtenUserHasOrdered=\(bad.label) must fail reconciliation")
            XCTAssertTrue(commands.isEmpty, "H26-21: Must issue ZERO defaults mutations when writtenUserHasOrdered=\(bad.label)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path),
                          "H26-21: Ledger must remain intact when writtenUserHasOrdered=\(bad.label)")
        }

        // Control: Consistent `writtenUserHasOrdered: true` (CFBoolean) rolls back cleanly and retires ledger!
        let goodURL = dir.appendingPathComponent("good-true.json")
        let goodData = try JSONSerialization.data(withJSONObject: makeBaseV2Ledger(writtenUserHasOrdered: true), options: [.sortedKeys])
        try goodData.write(to: goodURL, options: .atomic)
        var liveUserHasOrdered: QuickLookRegistration.SavedBoolState = .valid(true)
        var goodCommands: [[String]] = []
        let goodOK = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: goodURL,
            runner: { exe, args in
                goodCommands.append([exe] + args)
                if args.contains("delete") && args.contains("userHasOrdered") {
                    liveUserHasOrdered = .absent
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: liveUserHasOrdered)
            }
        )
        XCTAssertTrue(goodOK, "H26-21 control: Valid schema-2 ledger with writtenUserHasOrdered=true must reconcile cleanly")
        XCTAssertEqual(goodCommands.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: goodURL.path))
    }

    // MARK: - H26-22 (P3): Four recovery strings localized in all six host catalogs

    @MainActor
    func testH26_22_AllFourRecoveryStringsLocalizedInAllSixCatalogs() throws {
        let requiredKeys = [
            "Save As…",
            "Open in Editor",
            "View Source",
            "Could not save recovery metadata for failed reports. Keep this window open and save a copy.",
            "Reproduction materials changed on disk after export. The draft and newer files were kept for review.",
            "Retry Loading Saved Reports",
        ]
        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let hostResourcesDir = repoRoot.appendingPathComponent("Sources/Markdown", isDirectory: true)

        for locale in locales {
            let stringsURL = hostResourcesDir.appendingPathComponent("\(locale).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: stringsURL) as? [String: String],
                                     "Catalog \(locale) must load cleanly")
            for key in requiredKeys {
                let value = try XCTUnwrap(dict[key], "H26-22: Missing key '\(key)' in \(locale).lproj/Localizable.strings")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if locale != "en" {
                    XCTAssertNotEqual(value, key,
                                      "H26-22: Key '\(key)' in non-English locale \(locale) must be translated, not English fallback")
                }
            }
        }

        // Verify runtime resolution in Chinese (`zh-Hans`) returns translated text for both ErrorFeedback.text and GeneralFeedbackDraftStore!
        LocalizationManager.apply(languageCode: "zh-Hans")
        XCTAssertNotEqual(ErrorFeedback.text("Save As…"), "Save As…")
        XCTAssertNotEqual(ErrorFeedback.text("Open in Editor"), "Open in Editor")
        XCTAssertNotEqual(ErrorFeedback.text("View Source"), "View Source")
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "zh-Hans" })
        store.setManagedStatusKey("Could not save recovery metadata for failed reports. Keep this window open and save a copy.")
        XCTAssertNotEqual(store.localizedStatus, "Could not save recovery metadata for failed reports. Keep this window open and save a copy.")
    }
}
