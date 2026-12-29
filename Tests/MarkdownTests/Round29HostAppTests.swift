import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round29MockGitHubProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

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
        let (status, headers, data) = h(request)
        if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 29 Wave R29-3 (Host App & CLI: H29-01..H29-25).
final class Round29HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r29-host")
        Round29MockGitHubProtocol.lock.lock()
        Round29MockGitHubProtocol.handler = nil
        Round29MockGitHubProtocol.lock.unlock()
        AppDelegate.presentOpenFailureForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        WindowAccessor.startupPersistenceSettlementDelayForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: Round29HostAppTests.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        MainActor.assumeIsolated {
            Self.resetMainActorTestHooks()
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            Self.resetMainActorTestHooks()
        }
        Round29MockGitHubProtocol.lock.lock()
        Round29MockGitHubProtocol.handler = nil
        Round29MockGitHubProtocol.lock.unlock()
        AppDelegate.presentOpenFailureForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        WindowAccessor.startupPersistenceSettlementDelayForTesting = nil
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    @MainActor
    private static func resetMainActorTestHooks() {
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
        FeedbackMaterialWindow.discardTransactionWriterForTesting = nil
        FeedbackMaterialWindow.afterFirstDiscardRollbackWriteForTesting = nil
        FeedbackMaterialWindow.discardRollbackRemoverForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "flux.test.r29.host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round29MockGitHubProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    private func makeDummyAppBundle(at root: URL, name: String = "FluxMarkdown.app") throws -> (appURL: URL, extURL: URL) {
        let appURL = root.appendingPathComponent(name, isDirectory: true)
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)
        return (appURL, extURL)
    }

    // MARK: - H29-01 [P0] & H29-03 [P1]: Transient pending read preserves marker/payload; clean restart promotes interrupted save

    @MainActor
    func testH29_01_And_H29_03_TransientPendingReadPreservesPayloadAndCleanRestartPromotesInterruptedSave() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h29-01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let uniqueText = "H29_01_INTACT_PAYLOAD_" + String(repeating: "X", count: 4096)
        store.notes = uniqueText

        // Fail index publish so ONLY the payload file + pending ownership marker are written (no index yet!).
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        var firstSettled = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("dest.md"),
            writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        ) { _ in firstSettled = true }
        XCTAssertTrue(waitUntil { firstSettled })

        let filesAfterCrash = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
        let markerURL = try XCTUnwrap(filesAfterCrash.first(where: { $0.lastPathComponent.hasPrefix("failed-save-pending-") }))
        let payloadURL = try XCTUnwrap(filesAfterCrash.first(where: { $0.lastPathComponent.hasPrefix("failed-save-") && $0.pathExtension == "md" }))
        let expectedBytes = try Data(contentsOf: payloadURL)

        // Simulate previous process exited by rewriting ownerPID to a dead PID.
        var markerObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: markerURL)) as? [String: Any])
        markerObj["ownerPID"] = 999_999
        let deadMarkerData = try JSONSerialization.data(withJSONObject: markerObj)
        try deadMarkerData.write(to: markerURL, options: .atomic)
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil

        // Launch #1: transient EIO on pending payload read MUST preserve BOTH marker and payload!
        var eioThrown = false
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { _ in
            eioThrown = true
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        let relaunch1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scan1Done = false
        relaunch1.reconcilePersistedFailedSavesOnLaunch { scan1Done = true }
        XCTAssertTrue(waitUntil { scan1Done })
        XCTAssertTrue(eioThrown)
        XCTAssertTrue(relaunch1.hasIncompleteFailedSaveInventory, "H29-01: Transient EIO must mark inventory incomplete")
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path), "H29-01: Marker MUST survive transient EIO")
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadURL.path), "H29-01: Intact payload MUST NOT be swept after transient EIO")
        XCTAssertEqual(try Data(contentsOf: payloadURL), expectedBytes)

        // Also test unreadable/corrupted marker skips orphan deletion!
        let corruptMarker = spillDir.appendingPathComponent("failed-save-pending-corrupt.json")
        try Data("{not-json".utf8).write(to: corruptMarker)
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
        let relaunchCorrupt = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanCorruptDone = false
        relaunchCorrupt.reconcilePersistedFailedSavesOnLaunch { scanCorruptDone = true }
        XCTAssertTrue(waitUntil { scanCorruptDone })
        XCTAssertTrue(relaunchCorrupt.hasIncompleteFailedSaveInventory, "H29-01: Corrupt marker must mark inventory incomplete and skip orphan sweep")
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadURL.path))
        try FileManager.default.removeItem(at: corruptMarker)

        // Launch #2 (healthy): H29-03 MUST promote the dead-owner verified marker into failedReportSaves AND index!
        let relaunch2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scan2Done = false
        relaunch2.reconcilePersistedFailedSavesOnLaunch { scan2Done = true }
        XCTAssertTrue(waitUntil { scan2Done })
        XCTAssertFalse(relaunch2.hasIncompleteFailedSaveInventory)
        XCTAssertEqual(relaunch2.failedReportSaves.count, 1, "H29-03: Clean restart must promote verified dead-owner interrupted save into a visible recovery row")
        let restoredID = try XCTUnwrap(relaunch2.failedReportSaves.first?.id)
        var copiedText: String?
        _ = relaunch2.copyFailedReportSnapshot(restoredID, using: { txt in copiedText = txt; return true })
        XCTAssertTrue(waitUntil { copiedText != nil })
        XCTAssertTrue(copiedText?.contains(uniqueText) == true, "H29-03: Promoted recovery row must restore original bytes verbatim")
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillDir.appendingPathComponent("failed-saves-index.json").path))
    }

    // MARK: - H29-02 [P0]: Save Oldest Draft with diagnostics off retains unique alternate diagnostic edits

    @MainActor
    func testH29_02_SaveOldestDraftWithDiagnosticsOffRetainsUniqueAlternateDiagnostics() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h29-02-mat", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let altJSON = """
        {
          "stateVersion": "\(UUID().uuidString)",
          "activeModeIndex": 1,
          "sampleSlot": {"text": "sample", "originalURL": null, "provenance": "test", "displayName": null, "resources": []},
          "documentSlot": {"text": "doc3", "originalURL": null, "provenance": "test", "displayName": "doc3.md", "resources": []},
          "previousDocumentSlot": {"text": "doc2", "originalURL": null, "provenance": "test", "displayName": "doc2.md", "resources": []},
          "notes": "parent notes",
          "textEditRevision": 1,
          "includeDiagnostics": false,
          "diagnosticsEditRevision": 2,
          "diagnosticsContentRevision": 2,
          "explicitDiagnosticsChoice": true,
          "customDiagnostics": "DIAG_D2_PARENT",
          "alternateSnapshot": {
            "sampleSlot": {"text": "sample", "originalURL": null, "provenance": "test", "displayName": null, "resources": []},
            "documentSlot": {"text": "doc1", "originalURL": null, "provenance": "test", "displayName": "doc1.md", "resources": []},
            "previousDocumentSlot": null,
            "activeModeIndex": 1,
            "notes": "parent notes",
            "textEditRevision": 1,
            "includeDiagnostics": true,
            "diagnosticsEditRevision": 1,
            "diagnosticsContentRevision": 1,
            "explicitDiagnosticsChoice": true,
            "customDiagnostics": "DIAG_D1_UNIQUE_ALTERNATE"
          },
          "additionalAlternates": []
        }
        """
        try Data(altJSON.utf8).write(to: spillDir.appendingPathComponent("\(incidentID.uuidString).json"))

        var supplement: FeedbackMaterialWindow.MaterialExportSupplement?
        FeedbackMaterialWindow.readMaterialExportSupplementAsync(
            for: incidentID,
            parentNotes: "parent notes",
            parentIncludeDiagnostics: false,
            parentDiagnostics: "DIAG_D2_PARENT",
            forceDiskScan: true
        ) { res in
            if case .success(let s) = res { supplement = s }
        }
        XCTAssertTrue(waitUntil { supplement != nil })
        let sup = try XCTUnwrap(supplement)
        XCTAssertTrue(sup.hasDistinctAlternateDiagnostics,
                      "H29-02: Unique alternate diagnostics D1 absent from export must flag hasDistinctAlternateDiagnostics even when parentIncludeDiagnostics == false")
        XCTAssertFalse(sup.markdown?.contains("DIAG_D1_UNIQUE_ALTERNATE") == true,
                       "H29-02: Parent diagnostics opt-out must still be respected in exported text")
        XCTAssertFalse(sup.markdown?.contains("DIAG_D2_PARENT") == true)
    }

    // MARK: - H29-04 [P1]: Below-budget failed saves persist durably across restart

    @MainActor
    func testH29_04_SmallFailedSavePersistsDurablyAcrossRestart() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h29-04-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        // Keep default 8 MiB memory budget (do NOT shrink it!).
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Small 40-byte note H29_04"

        var settled = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("small.md"),
            writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        ) { _ in settled = true }
        XCTAssertTrue(waitUntil { settled })
        XCTAssertFalse(store.hasPendingRecoveryPersistence, "Durable small failed save should settle recovery persistence")
        let row = try XCTUnwrap(store.failedReportSaves.first)
        XCTAssertNotNil(row.spilledSnapshotURL, "H29-04: Small failed save must be persisted to disk independently of RAM budget")
        XCTAssertFalse(row.snapshot.isEmpty, "H29-04: Small failed save stays cached in RAM while under budget")

        // Edit original draft and simulate quit + relaunch into a brand-new store!
        store.notes = "Edited after failure"
        let fresh = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconciled = false
        fresh.reconcilePersistedFailedSavesOnLaunch { reconciled = true }
        XCTAssertTrue(waitUntil { reconciled })
        XCTAssertEqual(fresh.failedReportSaves.map(\.id), [row.id], "H29-04: Fresh store after quit must recover below-budget failed save")
        var recovered: String?
        _ = fresh.copyFailedReportSnapshot(row.id, using: { txt in recovered = txt; return true })
        XCTAssertTrue(waitUntil { recovered != nil })
        XCTAssertTrue(recovered?.contains("Small 40-byte note H29_04") == true)
    }

    // MARK: - H29-05 [P1]: Slow verification read never blocks MainActor lock

    @MainActor
    func testH29_05_SlowSpillVerificationReadNeverBlocksMainActor() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h29-05-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "H29-05 payload " + String(repeating: "M", count: 512)

        // First fail index publish so payload stays pending unindexed.
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        var s1 = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("h29-05.md"),
            writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        ) { _ in s1 = true }
        XCTAssertTrue(waitUntil { s1 })
        let rowID = try XCTUnwrap(store.failedReportSaves.first?.id)

        // Allow next index write, and pause the SECOND payload read (post-commit verification).
        GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
        let readerEntered = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        defer { releaseReader.signal() }
        var readCalls = 0
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            readCalls += 1
            if readCalls == 2 {
                readerEntered.signal()
                _ = releaseReader.wait(timeout: .now() + 5.0)
            }
            return try Data(contentsOf: url)
        }

        var toggle1Done = false
        store.setFailedReportSaveIncludeDiagnostics(rowID, false) { toggle1Done = true }
        XCTAssertEqual(readerEntered.wait(timeout: .now() + 3.0), .success)

        // While worker is paused inside post-commit payload read, MainActor toggle MUST NOT block!
        let start = Date()
        store.setFailedReportSaveIncludeDiagnostics(rowID, true)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 0.5, "H29-05: MainActor toggle must not block while worker reads spill file")
        releaseReader.signal()
        XCTAssertTrue(waitUntil { toggle1Done })
    }

    // MARK: - H29-06 [P1] & H29-09 [P2]: Discard commit failure never reports success & rollback names preallocated in journal

    @MainActor
    func testH29_06_And_H29_09_DiscardCommitFailureAndPreallocatedRollbackNames() throws {
        // H29-09: Preallocated rollback filenames exist in journal BEFORE first rollback file is written.
        let spillDir = isolation.rootDirectory.appendingPathComponent("h29-09-mat", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incA = UUID()
        let validState = Data("""
        {"stateVersion":"\(UUID().uuidString)","activeModeIndex":0,"sampleSlot":{"text":"draftA","originalURL":null,"provenance":"test","displayName":null,"resources":[]},"notes":"n","textEditRevision":1,"includeDiagnostics":true,"diagnosticsEditRevision":1,"diagnosticsContentRevision":1,"explicitDiagnosticsChoice":false,"additionalAlternates":[]}
        """.utf8)
        let fA1 = spillDir.appendingPathComponent("\(incA.uuidString).json")
        let fA2 = spillDir.appendingPathComponent("\(incA.uuidString).draft-2.json")
        try validState.write(to: fA1)
        try validState.write(to: fA2)

        var journalHadBothRollbacksBeforeSecondWrite = false
        FeedbackMaterialWindow.afterFirstDiscardRollbackWriteForTesting = { _ in
            let files = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            if let txURL = files.first(where: { $0.lastPathComponent.hasPrefix(".flux-discard-tx-") }),
               let obj = try? JSONSerialization.jsonObject(with: Data(contentsOf: txURL)) as? [String: Any],
               let entries = obj["entries"] as? [[String: Any]] {
                let rbs = entries.compactMap { $0["rollbackFilename"] as? String }
                journalHadBothRollbacksBeforeSecondWrite = (rbs.count == 2)
            }
            throw CocoaError(.fileWriteOutOfSpace)
        }
        var discardADone = false
        var discardAOK = true
        FeedbackMaterialWindow.discardArchivedMaterials(for: incA) { ok, _ in
            discardAOK = ok
            discardADone = true
        }
        XCTAssertTrue(waitUntil { discardADone })
        XCTAssertFalse(discardAOK)
        XCTAssertTrue(journalHadBothRollbacksBeforeSecondWrite,
                      "H29-09: Uncommitted discard journal must preallocate & persist ALL rollback filenames before writing first .bak")
        let remainingBaksA = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".flux-discard-rollback-") }
        XCTAssertTrue(remainingBaksA.isEmpty, "H29-09: No untracked rollback copy may leak after interrupted discard")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fA1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fA2.path))
        FeedbackMaterialWindow.afterFirstDiscardRollbackWriteForTesting = nil

        // H29-06: Failing committed tx write MUST NOT report success!
        let incB = UUID()
        let fB1 = spillDir.appendingPathComponent("\(incB.uuidString).json")
        let fB2 = spillDir.appendingPathComponent("\(incB.uuidString).draft-2.json")
        try validState.write(to: fB1)
        try validState.write(to: fB2)

        FeedbackMaterialWindow.discardTransactionWriterForTesting = { data, url, committed in
            if committed {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try PrivateFileWriter.writeAtomic(data, to: url)
        }
        FeedbackMaterialWindow.discardRollbackRemoverForTesting = { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        var discardBDone = false
        var discardBOK = true
        FeedbackMaterialWindow.discardArchivedMaterials(for: incB) { ok, _ in
            discardBOK = ok
            discardBDone = true
        }
        XCTAssertTrue(waitUntil { discardBDone })
        XCTAssertFalse(discardBOK, "H29-06: Failed committed transaction write MUST NOT report discard success")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fB1.path), "H29-06: Rolled-back original file 1 must survive intact")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fB2.path), "H29-06: Rolled-back original file 2 must survive intact")
    }

    // MARK: - H29-07 [P1]: Absent Launch Services editor role passes verification & real takeover still restores

    func testH29_07_AbsentEditorRolePassesVerificationAndRealTakeoverStillRestores() throws {
        let (appURL, extURL) = try makeDummyAppBundle(at: isolation.rootDirectory)
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h29-07-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL

        let healthyRunner: QuickLookRegistration.Runner = { exe, _ in
            if exe.hasSuffix("codesign") { return RegistrationCommandResult(status: 0, output: "") }
            if exe.hasSuffix("pluginkit") {
                return RegistrationCommandResult(status: 0, output: "+ com.xykong.Markdown.QuickLook(1.0)\t\(extURL.path)\n")
            }
            return RegistrationCommandResult(status: 0, output: "")
        }

        // Case 1: `.all == A`, `.viewer == A`, `.editor == nil` stably across queries -> MUST succeed & retire ledger!
        let rolesAbsentEditor = QuickLookRegistration.EditorRoleHandlers(all: "com.other.A", viewer: "com.other.A", editor: nil)
        let orderSnapshot = QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .valid([QuickLookRegistration.identifier]), userHasOrdered: .valid(true))

        let r1 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: healthyRunner,
            roleHandlersProvider: { _ in rolesAbsentEditor },
            setRoleHandlerProvider: { _, _, _ in noErr },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r1.succeeded, "H29-07: Stable absent .editor role must succeed: \(r1.errors)")
        XCTAssertEqual(r1.editorVerificationStatus, .preserved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path), "H29-07: Successful repair must retire ledger")

        // Second repair must ALSO succeed (never blocked by `repair-startup-recovery-unresolved`).
        let r2 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: healthyRunner,
            roleHandlersProvider: { _ in rolesAbsentEditor },
            setRoleHandlerProvider: { _, _, _ in noErr },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r2.succeeded, "H29-07: Second repair must not block at repair-startup-recovery-unresolved: \(r2.errors)")

        // Case 2: Real `.editor` takeover during `lsregister` (`nil` -> `com.xykong.Markdown`) MUST still be reversed to `A`!
        var liveEditor: String? = nil
        var restoredEditorTarget: String? = nil
        let hijackRunner: QuickLookRegistration.Runner = { exe, args in
            if exe.hasSuffix("lsregister") {
                liveEditor = "com.xykong.Markdown"
                return RegistrationCommandResult(status: 0, output: "")
            }
            return healthyRunner(exe, args)
        }
        let r3 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: hijackRunner,
            roleHandlersProvider: { _ in QuickLookRegistration.EditorRoleHandlers(all: "com.other.A", viewer: "com.other.A", editor: liveEditor) },
            setRoleHandlerProvider: { _, role, target in
                if role == .editor {
                    restoredEditorTarget = target
                    liveEditor = target
                }
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r3.succeeded, "H29-07: Real takeover of previously absent .editor role must restore cleanly: \(r3.errors)")
        XCTAssertEqual(restoredEditorTarget, "com.other.A", "H29-07: Fallback target A must be written to reverse real editor takeover")
    }

    // MARK: - H29-08 [P1]: Stale save callback never deletes sole indexed payload when duplicate fails

    @MainActor
    func testH29_08_StaleSaveCallbackNeverDeletesSoleIndexedPayload() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h29-08-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 1

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let body = "H29_08_DUPLICATE_BODY_" + String(repeating: "D", count: 4096)
        store.notes = body

        let hookLock = NSLock()
        var hookHit = false
        let releaseHook = DispatchSemaphore(value: 0)
        defer { releaseHook.signal() }
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = { _ in
            hookLock.lock()
            let first = !hookHit
            if first { hookHit = true }
            hookLock.unlock()
            if first {
                _ = releaseHook.wait(timeout: .now() + 5.0)
            }
        }
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = { data, dest in
            if dest.lastPathComponent.contains("-g1.md") {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PrivateFileWriter.writeAtomic(data, to: dest)
        }

        var s1 = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("h29-08a.md"),
            writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        ) { _ in s1 = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            hookLock.lock(); defer { hookLock.unlock() }
            return hookHit
        })

        // Trigger identical second failure while gen 0 is paused before index publish!
        var s2 = false
        store.saveReportAsync(
            to: isolation.rootDirectory.appendingPathComponent("h29-08b.md"),
            writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        ) { _ in s2 = true }

        releaseHook.signal()
        XCTAssertTrue(waitUntil { s1 && s2 })
        var drained = false
        store.waitForPendingRecoveryPersistenceAsync(timeout: 3.0) { _ in drained = true }
        XCTAssertTrue(waitUntil { drained })

        // Verify fresh store after restart recovers the sole indexed payload intact!
        GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
        GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
        let fresh = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var reconciled = false
        fresh.reconcilePersistedFailedSavesOnLaunch { reconciled = true }
        XCTAssertTrue(waitUntil { reconciled })
        XCTAssertEqual(fresh.failedReportSaves.count, 1, "H29-08: Sole indexed payload must survive duplicate failure race")
        let rowID = try XCTUnwrap(fresh.failedReportSaves.first?.id)
        var recovered: String?
        _ = fresh.copyFailedReportSnapshot(rowID, using: { txt in recovered = txt; return true })
        XCTAssertTrue(waitUntil { recovered != nil })
        XCTAssertTrue(recovered?.contains(body) == true)
    }

    // MARK: - H29-10 [P2]: Restoring retained draft retires matching cleanup marker so quit no longer warns

    @MainActor
    func testH29_10_RestoringRetainedDraftRetiresMatchingCleanupMarkerAndPreservesNewerToken() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h29-10-mat", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Oldest draft H29-10"
        let evictedID = store.trackingIncident.id
        store.startNewReport(preserveCurrent: true)

        let fURL = spillDir.appendingPathComponent("\(evictedID.uuidString).json")
        try Data("{\"version\":1,\"activeModeIndex\":0,\"sampleSlot\":{\"text\":\"changed\",\"resources\":[]},\"notes\":\"n\",\"includeDiagnostics\":true,\"alternates\":[]}".utf8).write(to: fURL)

        let staleInventory = FeedbackMaterialWindow.ExportedMaterialInventory(
            persistentMaterialVersionDigest: "stale-digest",
            diskEntries: []
        )
        var discardDone = false
        FeedbackMaterialWindow.discardArchivedMaterials(
            for: evictedID,
            isEvictedCleanup: true,
            expectedExportedInventory: staleInventory
        ) { ok, _ in
            XCTAssertFalse(ok)
            discardDone = true
        }
        XCTAssertTrue(waitUntil { discardDone })
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures)

        // Record matching archived cleanup failure row with captured token, then restore the draft.
        let tok1 = try XCTUnwrap(FeedbackMaterialWindow.currentCleanupFailureToken(for: evictedID))
        let inc = ErrorFeedback.capture(.fileRead, stage: "material-evict-cleanup")
        store.archivedMaterialCleanupFailures = [
            GeneralFeedbackDraftStore.PendingArchivedCleanupFailure(
                id: evictedID,
                label: "old",
                failureDraft: IncidentDraft(inc),
                includeDiagnostics: true,
                cleanupToken: tok1
            )
        ]
        XCTAssertTrue(store.restorePreviousDraft(evictedID))
        XCTAssertTrue(store.archivedMaterialCleanupFailures.isEmpty)
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                       "H29-10: Restoring the retained draft must retire the matching cleanup marker so Quit does not warn")

        // Verify a newer cleanup token is NOT cleared by an outdated token!
        var discard2Done = false
        FeedbackMaterialWindow.discardArchivedMaterials(
            for: evictedID,
            isEvictedCleanup: true,
            expectedExportedInventory: staleInventory
        ) { _, _ in discard2Done = true }
        XCTAssertTrue(waitUntil { discard2Done })
        let tok2 = try XCTUnwrap(FeedbackMaterialWindow.currentCleanupFailureToken(for: evictedID))
        XCTAssertNotEqual(tok1, tok2)
        FeedbackMaterialWindow.acknowledgeCleanupFailureDismissed(for: evictedID, matchingToken: tok1)
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures,
                      "H29-10: Stale cleanup token must not clear a newer cleanup marker")
        FeedbackMaterialWindow.acknowledgeCleanupFailureDismissed(for: evictedID, matchingToken: tok2)
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures)
    }

    // MARK: - H29-11 [P2]: Current Version combines coherent live parent + supplement and honors opt-out

    @MainActor
    func testH29_11_CurrentVersionAssemblesLiveParentAndHonorsDiagnosticsOptOut() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("h29-11-mat", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "OLD_NOTES_BEFORE_EDIT"
        store.includeDiagnostics = true
        store.diagnostics = "OLD_SECRET_DIAGNOSTICS_BLOCK"
        let originID = store.trackingIncident.id

        let matJSON = """
        {"stateVersion":"\(UUID().uuidString)","activeModeIndex":0,"sampleSlot":{"text":"LIVE_MATERIAL_EXCERPT","originalURL":null,"provenance":"test","displayName":null,"resources":[]},"notes":"OLD_NOTES_BEFORE_EDIT","textEditRevision":1,"includeDiagnostics":true,"diagnosticsEditRevision":1,"diagnosticsContentRevision":1,"explicitDiagnosticsChoice":true,"additionalAlternates":[]}
        """
        try Data(matJSON.utf8).write(to: spillDir.appendingPathComponent("\(originID.uuidString).json"))

        let failRow = GeneralFeedbackDraftStore.FailedReportSave(
            id: UUID(),
            originIncidentID: originID,
            originNotesRevision: store.notesEditRevision,
            originDiagnosticsRevision: store.diagnosticsEditRevision,
            originDiagnosticsContentRevision: store.diagnosticsContentRevision,
            originSaveRequestID: 0,
            snapshot: "Incident: \(originID.uuidString)\nOLD_NOTES_BEFORE_EDIT\n\nOLD_SECRET_DIAGNOSTICS_BLOCK",
            defaultFilename: "oldest.md",
            isArchivedOldestDraft: true,
            needsMaterialReassembly: true,
            expectedMaterialEditRevision: nil,
            expectedPersistentMaterialVersionDigest: nil,
            unverifiableMaterialBaseline: true,
            parentNotesAtFailure: "OLD_NOTES_BEFORE_EDIT",
            parentIncludeDiagnosticsAtFailure: true,
            materialsDriftDetected: true,
            lastRetryErrorKey: nil,
            error: nil
        )
        store.failedReportSaves = [failRow]

        // User edits the draft and turns diagnostics OFF!
        store.notes = "NEW_LIVE_NOTES_H29_11"
        store.includeDiagnostics = false

        var copiedText: String?
        var copyDone = false
        _ = store.copyFailedReportSnapshot(
            failRow.id,
            allowChangedMaterials: true,
            using: { txt in copiedText = txt; return true }
        ) { _ in copyDone = true }
        XCTAssertTrue(waitUntil { copyDone })
        let out = try XCTUnwrap(copiedText)
        XCTAssertTrue(out.contains("NEW_LIVE_NOTES_H29_11"), "H29-11: Copy Current Version must use current parent notes")
        XCTAssertTrue(out.contains("LIVE_MATERIAL_EXCERPT"), "H29-11: Copy Current Version must include current material supplement")
        XCTAssertFalse(out.contains("OLD_SECRET_DIAGNOSTICS_BLOCK"), "H29-11: Copy Current Version must honor current diagnostics opt-out")

        // When parent draft no longer exists, first Copy Current Version identifies the frozen report instead of mixing!
        store.startNewReport(preserveCurrent: false)
        var orphanCopyResult: Bool?
        var orphanCopied: String?
        _ = store.copyFailedReportSnapshot(
            failRow.id,
            allowChangedMaterials: true,
            using: { txt in orphanCopied = txt; return true }
        ) { ok in orphanCopyResult = ok }
        XCTAssertTrue(waitUntil { orphanCopyResult != nil })
        XCTAssertEqual(orphanCopyResult, false, "H29-11: Missing parent must identify frozen snapshot and require review before export")
        XCTAssertNil(orphanCopied)
        XCTAssertEqual(store.failedReportSaves.first?.frozenReportExportReviewed, true)
    }

    // MARK: - H29-12 [P2]: Selecting new valid resources replaces stale Saved ZIP banner

    @MainActor
    func testH29_12_ChoosingNewResourcesShowsSelectionChangedInsteadOfObsoleteZIPBanner() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h29-12-res", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("doc.md")
        let img1 = dir.appendingPathComponent("a.png")
        let img2 = dir.appendingPathComponent("b.png")
        try "![a](a.png)\n![b](b.png)\n".write(to: mdURL, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img1)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img2)

        let inc = ErrorFeedback.capture(.general, stage: "h29-12")
        let draft = IncidentDraft(inc)
        draft.materialContext = FeedbackMaterialContext(document: "![a](a.png)\n![b](b.png)\n", sample: nil, originalURL: mdURL, provenance: "test", displayName: "doc.md")
        draft.attachmentResources = [img1]
        let win = FeedbackMaterialWindow(draft)
        defer { win.close() }
        XCTAssertTrue(waitUntil { win.isSaveEnabledForTesting })

        let zipDest = dir.appendingPathComponent("repro.zip")
        let pkg = try FeedbackReproduction.prepare(
            source: "![a](a.png)\n![b](b.png)\n",
            mode: "document",
            diagnostics: "",
            incident: inc.id,
            originalURL: mdURL,
            resources: [img1],
            provenance: "test"
        )
        var zipSaved = false
        let pubTicket = DestinationPublicationQueue.shared.reserveTicket(for: zipDest)
        win.writePackageAsync(
            to: zipDest,
            package: pkg,
            expectedSelectionRevision: win.resourceSelectionRevisionForTesting,
            ticket: pubTicket
        ) { res in
            if case .success = res { zipSaved = true }
        }
        XCTAssertTrue(waitUntil { zipSaved })
        XCTAssertTrue(win.isShowZIPEnabledForTesting)

        var selectedOK = false
        win.applyResourceSelectionAsync([img2], validator: { _, _, _, _ in true }) { ok in selectedOK = ok }
        XCTAssertTrue(waitUntil { selectedOK })
        XCTAssertFalse(win.isShowZIPEnabledForTesting, "Show ZIP must be disabled after resource change")
        XCTAssertEqual(
            win.statusTextForTesting,
            ErrorFeedback.text("Selection changed. Save a new ZIP before attaching it on GitHub."),
            "H29-12: Valid resource selection change must replace stale Saved ZIP banner"
        )
    }

    // MARK: - H29-13 [P2]: Relocated app retires already-satisfied disabled Quick Look election rollback

    func testH29_13_RelocatedDisabledExtensionRetiresAlreadySatisfiedRollbackAndKeepsAmbiguousPending() throws {
        let (_, relocatedExt) = try makeDummyAppBundle(at: isolation.rootDirectory, name: "Applications-FluxMarkdown.app")
        let goneOriginalExt = isolation.rootDirectory.appendingPathComponent("Downloads-Gone/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex")
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h29-13-ledger.json")

        let ledgerPayload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": goneOriginalExt.path,
            "editorsRestored": true,
            "preEditors": [:],
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "displayOrderObservedComplete": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "userHasOrderedObservedComplete": false,
            "priorPluginElection": "disabled",
            "wrotePluginElection": true,
            "pluginElectionRollbackState": "pending",
        ]
        let ledgerData = try JSONSerialization.data(withJSONObject: ledgerPayload)
        try ledgerData.write(to: ledgerURL)

        var mutateCalled = false
        let soleDisabledRunner: QuickLookRegistration.Runner = { exe, args in
            if exe.hasSuffix("pluginkit") && args.contains("-e") { mutateCalled = true }
            return RegistrationCommandResult(status: 0, output: "- com.xykong.Markdown.QuickLook(1.0)\t\(relocatedExt.path)\n")
        }
        let reconciled = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: soleDisabledRunner,
            relocatedExtensionURL: relocatedExt
        )
        XCTAssertTrue(reconciled, "H29-13: Sole relocated disabled copy with gone original must retire already-satisfied rollback")
        XCTAssertFalse(mutateCalled, "H29-13: Already-satisfied relocated rollback must not invoke pluginkit -e")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path))

        // Ambiguous two-copy case MUST stay pending!
        try ledgerData.write(to: ledgerURL)
        let ambiguousRunner: QuickLookRegistration.Runner = { _, _ in
            let out = "- com.xykong.Markdown.QuickLook(1.0)\t\(relocatedExt.path)\n+ com.xykong.Markdown.QuickLook(1.0)\t/Other/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex\n"
            return RegistrationCommandResult(status: 0, output: out)
        }
        let reconciledAmbiguous = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: ambiguousRunner,
            relocatedExtensionURL: relocatedExt
        )
        XCTAssertFalse(reconciledAmbiguous, "H29-13: Multiple registered copies must remain pending")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))
    }

    // MARK: - H29-14 [P2]: Stop Tracking stays untracked across subsequent direct-registration drains

    @MainActor
    func testH29_14_StopTrackingAcknowledgesDirectRegistrationAndPreventsReimport() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h29-14", isDirectory: true)
        let directDir = dir.appendingPathComponent("direct", isDirectory: true)
        try FileManager.default.createDirectory(at: directDir, withIntermediateDirectories: true)
        let stateFile = dir.appendingPathComponent("followup.json")
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "feedback.followReplies")

        let incidentID = UUID()
        _ = try PendingDirectFeedbackRegistration(incidentID: incidentID, date: Date(), createdAt: Date()).persist(in: directDir)

        let controller = FeedbackFollowUpController(
            file: stateFile,
            session: makeMockSession(),
            defaults: defaults,
            directRegistrationDirectory: directDir
        )
        controller.notificationRemover = { _ in }

        // Fail initial persistence so direct registration is imported in memory but marker remains on disk.
        try FileManager.default.createDirectory(at: stateFile, withIntermediateDirectories: true) // directory blocks file write!
        controller.consumePendingDirectRegistrations()
        XCTAssertTrue(waitUntil { controller.state.reports.contains(where: { $0.incident == incidentID }) })
        let markerPath = directDir.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + incidentID.uuidString + ".json").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath))

        // Restore write access, click Stop Tracking (untrack), wait for durable save + marker acknowledgement!
        try FileManager.default.removeItem(at: stateFile)
        var persistDone = false
        controller.onPersistWriteCompletedForTesting = { ok in if ok { persistDone = true } }
        controller.untrack(incidentID)
        XCTAssertTrue(waitUntil { persistDone })
        XCTAssertTrue(waitUntil { !FileManager.default.fileExists(atPath: markerPath) },
                      "H29-14: Durable untrack must acknowledge and remove the direct-registration marker")

        // Run TWO direct-registration drains: untracked incident MUST NOT return!
        let beforeDrains = controller.directRegistrationDrainExecutionsForTesting
        controller.consumePendingDirectRegistrations()
        XCTAssertTrue(waitUntil { controller.directRegistrationDrainExecutionsForTesting >= beforeDrains + 1 })
        controller.consumePendingDirectRegistrations()
        XCTAssertTrue(waitUntil { controller.directRegistrationDrainExecutionsForTesting >= beforeDrains + 2 })
        XCTAssertFalse(controller.state.reports.contains(where: { $0.incident == incidentID }),
                       "H29-14: Stop Tracking must never be undone by subsequent direct-registration scans")
    }

    // MARK: - H29-15 [P2]: Disabling reply checks retires notification-center-only owners in both completion orders

    @MainActor
    func testH29_15_DisablingReplyChecksRetiresNotificationCenterOnlyOwners() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h29-15", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "feedback.followReplies")

        var removedIDs: [String] = []
        let controller = FeedbackFollowUpController(
            file: dir.appendingPathComponent("followup.json"),
            session: makeMockSession(),
            defaults: defaults,
            directRegistrationDirectory: dir.appendingPathComponent("direct", isDirectory: true)
        )
        controller.notificationRemover = { removedIDs.append(contentsOf: $0) }
        controller.deliveredNotificationOwnersProviderForTesting = { [42: "reply-42"] }

        // Order 1: reconcile discovers issue-42 while enabled, then user turns off reply checks.
        controller.reconcileSystemNotificationOwners()
        controller.enable(false)
        XCTAssertTrue(removedIDs.contains("issue-42"),
                      "H29-15: Disabling reply checks must retire delivered notification for issue-42 known only to notification center")

        // Order 2: enumeration completes AFTER reply checks were disabled.
        removedIDs.removeAll()
        controller.deliveredNotificationOwnersProviderForTesting = { [99: "reply-99"] }
        controller.reconcileSystemNotificationOwners()
        XCTAssertTrue(removedIDs.contains("issue-99"),
                      "H29-15: System enumeration completing while disabled must retire returned notification IDs")
    }

    // MARK: - H29-16 [P2]: Resumed discovery scan clamps to total page cap and matches uninterrupted scan

    @MainActor
    func testH29_16_ResumedDiscoveryScanRespectsTotalPageBudget() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h29-16", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "feedback.followReplies")

        let inc = ErrorFeedback.capture(.general, stage: "h29-16")
        let sinceISO = "2026-01-01T00:00:00Z"
        var initialState = FeedbackFollowUpState()
        initialState.register(incident: inc.id, date: Date())
        initialState.updateDiscoveryProgress(
            incident: inc.id,
            progress: FeedbackDiscoveryProgress(
                sinceISO: sinceISO,
                nextPage: 4,
                matchedIssues: [],
                ambiguous: false,
                overLimit: false,
                firstIssueNumber: 1001,
                firstIssueUpdatedAt: "2026-01-01T00:01:00Z",
                lastPageLastIssueNumber: 1003,
                lastPageLastIssueUpdatedAt: "2026-01-01T00:03:00Z",
                scanGeneration: 1,
                perPage: 100
            )
        )
        let stateFile = dir.appendingPathComponent("followup.json")
        try JSONEncoder().encode(initialState).write(to: stateFile)

        var requestedPages: [Int] = []
        Round29MockGitHubProtocol.lock.lock()
        Round29MockGitHubProtocol.handler = { req in
            let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
            let page = Int(comps?.queryItems?.first(where: { $0.name == "page" })?.value ?? "1") ?? 1
            requestedPages.append(page)
            let num = 1000 + page
            let upd = String(format: "2026-01-01T00:%02d:00Z", page)
            let bodyText = (page == 6) ? "Incident: \(inc.id.uuidString)" : "other issue"
            let row: [[String: Any]] = [[
                "number": num,
                "title": "Issue \(num)",
                "body": bodyText,
                "html_url": "https://github.com/xykong/flux-markdown/issues/\(num)",
                "updated_at": upd,
                "comments": 0,
            ]]
            let data = try! JSONSerialization.data(withJSONObject: row)
            var headers = ["Content-Type": "application/json"]
            if page < 7 {
                headers["Link"] = "<https://api.github.com/repos/xykong/flux-markdown/issues?page=\(page + 1)>; rel=\"next\""
            }
            return (200, headers, data)
        }
        Round29MockGitHubProtocol.lock.unlock()

        let controller = FeedbackFollowUpController(
            file: stateFile,
            session: makeMockSession(),
            defaults: defaults,
            directRegistrationDirectory: dir.appendingPathComponent("direct", isDirectory: true)
        )
        controller.notificationRemover = { _ in }
        controller.discoveryMaxPagesPerBatchForTesting = 5
        controller.maxTotalDiscoveryPagesForTesting = 5

        XCTAssertTrue(waitUntil { !controller.state.reports.isEmpty })
        controller.refresh(force: true)
        XCTAssertTrue(waitUntil(timeout: 5.0) { !controller.isSyncingForTesting && !requestedPages.isEmpty })
        XCTAssertLessThanOrEqual(requestedPages.max() ?? 0, 5,
                                 "H29-16: Resumed scan must clamp page budget to maxTotalDiscoveryPages=5 (never fetch page 6)")
        let report = try XCTUnwrap(controller.state.reports.first(where: { $0.incident == inc.id }))
        XCTAssertNil(report.issue, "H29-16: Match on page 6 beyond cap 5 must NOT be auto-linked")
        XCTAssertEqual(report.discoveryProgress?.overLimit, true, "H29-16: Over-limit state must be persisted at cap boundary")
    }

    // MARK: - H29-17 [P2]: Rate-limited manual link shows retry time and Link Issue action without promising auto-resume

    @MainActor
    func testH29_17_RateLimitedManualLinkShowsRetryTimeWithoutPromisingAutoResume() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h29-17", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "feedback.followReplies")

        Round29MockGitHubProtocol.lock.lock()
        Round29MockGitHubProtocol.handler = { _ in
            (429, ["Retry-After": "180"], Data())
        }
        Round29MockGitHubProtocol.lock.unlock()

        let controller = FeedbackFollowUpController(
            file: dir.appendingPathComponent("followup.json"),
            session: makeMockSession(),
            defaults: defaults,
            directRegistrationDirectory: dir.appendingPathComponent("direct", isDirectory: true)
        )
        controller.notificationRemover = { _ in }
        let inc = ErrorFeedback.capture(.general, stage: "h29-17")
        controller.register(inc)
        XCTAssertTrue(waitUntil { controller.state.reports.contains(where: { $0.incident == inc.id }) })

        controller.link("https://github.com/xykong/flux-markdown/issues/77", incident: inc.id)
        XCTAssertTrue(waitUntil { controller.scopedFailures[.manualLink(inc.id)] != nil })
        let failure = try XCTUnwrap(controller.scopedFailures[.manualLink(inc.id)])
        XCTAssertEqual(failure.messageKey, "GitHub rate limit reached. Wait until %@ and select Link Issue again.")
        XCTAssertEqual(failure.messageArgs.count, 1)
        XCTAssertEqual(failure.recoveryTitle, "Link Issue")
        XCTAssertFalse(controller.status.contains("checking will resume"), "H29-17: Must not promise automatic retry for manual link")
    }

    // MARK: - H29-18 [P2]: Late path resolution failure never covers newer successful document open

    func testH29_18_LateResolutionFailureSupersededByNewerOpenWhileDistinctFileErrorStillPresents() throws {
        let docA = isolation.rootDirectory.appendingPathComponent("h29-18-a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("h29-18-b.md")
        try "# A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: docB, atomically: true, encoding: .utf8)

        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placeStore = DocumentWindowPlacementStore()
        let delegate = AppDelegate()

        var presentedCount = 0
        AppDelegate.presentOpenFailureForTesting = { _, _ in presentedCount += 1 }

        let reqA = try XCTUnwrap(DocumentOpenRequest.searchURL(for: docA).flatMap(DocumentOpenRequest.init(url:)))
        let reqB = try XCTUnwrap(DocumentOpenRequest.searchURL(for: docB).flatMap(DocumentOpenRequest.init(url:)))

        var heldFirstResolve: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var supersededCalled = false
        delegate.handleDocumentOpenRequest(
            reqA,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { _, cb in heldFirstResolve = cb },
            openDocument: { _, cb in cb(nil, false, nil) },
            onSuperseded: { supersededCalled = true }
        )

        var secondOpened = false
        delegate.handleDocumentOpenRequest(
            reqA,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { url, cb in cb(.success((url, url.path))) },
            openDocument: { _, cb in secondOpened = true; cb(nil, false, nil) }
        )
        XCTAssertTrue(waitUntil { secondOpened })

        // Now complete the held first request with an error -> MUST be superseded and NEVER present!
        heldFirstResolve?(.failure(CocoaError(.fileReadNoSuchFile)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(supersededCalled, "H29-18: Late resolution failure for docA must be retired as superseded")
        XCTAssertEqual(presentedCount, 0, "H29-18: Superseded resolution failure must never present an error alert")

        // Distinct file docB resolution failure MUST still present!
        delegate.handleDocumentOpenRequest(
            reqB,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { _, cb in cb(.failure(CocoaError(.fileReadNoSuchFile))) }
        )
        XCTAssertTrue(waitUntil { presentedCount == 1 }, "H29-18: Unrelated file docB failure must still present")
    }

    // MARK: - H29-19 [P2] & H29-21 [P2]: Alias resolution discards stale pre-interaction placement & reparenting resets full-screen state

    func testH29_19_And_H29_21_AliasMoveDiscardsStalePlacementAndReparentResetsFullScreenTransition() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h29-19", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let canonURL = dir.appendingPathComponent("real.md")
        let aliasURL = dir.appendingPathComponent("alias.md")
        try "# Real\n".write(to: canonURL, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: aliasURL, withDestinationURL: canonURL)
        let canonPath = canonURL.resolvingSymlinksInPath().standardizedFileURL.path

        let store = DocumentWindowPlacementStore()
        let frame1 = try XCTUnwrap(SearchWindowPlacement(frame: NSRect(x: 120, y: 120, width: 640, height: 500), displayID: 1))
        let seq1 = DocumentPositionStore.nextArrivalSequence()
        _ = store.setIfNewer(frame1, for: canonURL, canonicalPath: canonPath, arrivalSequence: seq1)

        let winA = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 600, height: 480), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        winA.isReleasedWhenClosed = false
        winA.title = "alias.md"
        defer { winA.close() }
        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = aliasURL
        coord.monitor(window: winA, startupPhase: .settled)

        let resolverEntered = DispatchSemaphore(value: 0)
        let releaseResolver = DispatchSemaphore(value: 0)
        defer { releaseResolver.signal() }
        WindowAccessor.canonicalPathResolverForTesting = { _ in
            resolverEntered.signal()
            _ = releaseResolver.wait(timeout: .now() + 5.0)
            return canonPath
        }

        var lookupDone = false
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: winA, url: aliasURL, coordinator: coord, store: store) { _ in
            lookupDone = true
        }
        XCTAssertEqual(resolverEntered.wait(timeout: .now() + 3.0), .success)

        // Move window while canonical resolution is in flight -> advances BOTH interaction & resolve gen!
        WindowAccessor.recordUserPlacementInteraction(for: winA, stores: [store])
        releaseResolver.signal()
        XCTAssertTrue(waitUntil { lookupDone })

        // Pre-interaction placement seq1 MUST have been discarded so a subsequent window on canonURL cannot consume it!
        XCTAssertNil(store.consume(for: canonURL), "H29-19: Pre-interaction stale placement must be discarded once alias resolves")

        // Verify a NEWER placement arriving AFTER interaction survives!
        WindowAccessor.canonicalPathResolverForTesting = nil
        let frame2 = try XCTUnwrap(SearchWindowPlacement(frame: NSRect(x: 200, y: 200, width: 700, height: 520), displayID: 1))
        let seq2 = DocumentPositionStore.nextArrivalSequence()
        _ = store.setIfNewer(frame2, for: canonURL, canonicalPath: canonPath, arrivalSequence: seq2)
        XCTAssertEqual(store.consume(for: canonURL), frame2, "H29-19: Newer post-interaction placement must survive")

        // H29-21: Post willEnterFullScreen for winA, detach & monitor normal winB -> transition flag MUST reset!
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: winA)
        XCTAssertTrue(coord.isFullScreenTransitionInProgressForTesting)
        let winB = NSWindow(contentRect: NSRect(x: 150, y: 150, width: 680, height: 540), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        winB.isReleasedWhenClosed = false
        winB.title = "normal.md"
        defer { winB.close() }
        coord.monitor(window: winB, startupPhase: .settled)
        XCTAssertFalse(coord.isFullScreenTransitionInProgressForTesting,
                       "H29-21: Detaching mid-transition from window A must reset isFullScreenTransitionInProgress for window B")
        XCTAssertTrue(WindowAccessor.shouldSaveFrame(for: winB, isFullScreenTransitionInProgress: coord.isFullScreenTransitionInProgressForTesting))
    }

    // MARK: - H29-20 [P2]: Toolbar spacing never leaks between two untitled document scenes

    func testH29_20_ReadingToolsInsetIsolatedBetweenTwoUntitledScenes() {
        var insetA: CGFloat = 10
        var insetB: CGFloat = 10
        let coordA = MarkdownWebView.Coordinator()
        let coordB = MarkdownWebView.Coordinator()
        coordA.onReadingToolsTrailingInsetChanged = { insetA = $0 }
        coordB.onReadingToolsTrailingInsetChanged = { insetB = $0 }

        let expected = ReadingToolbarLayout.trailingInset(body: ["rightInset": 68.0], zoom: 1)
        coordA.onReadingToolsTrailingInsetChanged?(expected)
        XCTAssertEqual(insetA, 80)
        XCTAssertEqual(insetB, 10, "H29-20: Scene A trailing inset must never leak to untitled Scene B")
    }

    // MARK: - H29-22 [P2]: In-flight 304 validation survives concurrent FIFO cache eviction

    func testH29_22_InFlight304SurvivesConcurrentCacheEviction() async throws {
        let client = FeedbackGitHubClient(session: makeMockSession(), now: { Date() })
        let targetBody = Data("{\"number\":1,\"title\":\"Cached\"}".utf8)
        let entered304 = DispatchSemaphore(value: 0)
        let release304 = DispatchSemaphore(value: 0)
        defer { release304.signal() }
        var issue1Calls = 0

        Round29MockGitHubProtocol.lock.lock()
        Round29MockGitHubProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues/1") {
                issue1Calls += 1
                if issue1Calls == 1 {
                    return (200, ["ETag": "\"etag-1\"", "Content-Type": "application/json"], targetBody)
                }
                entered304.signal()
                _ = release304.wait(timeout: .now() + 5.0)
                return (304, [:], Data())
            }
            return (200, ["ETag": "\"etag-other\"", "Content-Type": "application/json"], Data("{\"ok\":true}".utf8))
        }
        Round29MockGitHubProtocol.lock.unlock()

        let first = try await client.fetchWithMeta("issues/1")
        XCTAssertEqual(first.data, targetBody)

        let pending304 = Task { try await client.fetchWithMeta("issues/1") }
        XCTAssertEqual(entered304.wait(timeout: .now() + 3.0), .success)

        // Fill > 100 entries to evict `issues/1` from `FeedbackGitHubClient.cache` while 304 is in flight!
        for i in 1000..<(1000 + FeedbackGitHubClient.maxCacheEntries + 5) {
            _ = try await client.fetchWithMeta("issues/\(i)")
        }
        release304.signal()

        let second = try await pending304.value
        XCTAssertEqual(second.data, targetBody, "H29-22: Valid 304 after concurrent eviction must return captured validated body")
    }

    // MARK: - H29-23 [P3]: Copy Link reports link-specific and shortened status

    @MainActor
    func testH29_23_CopyLinkReportsLinkSpecificAndShortenedStatus() {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let dir = isolation.rootDirectory.appendingPathComponent("h29-23", isDirectory: true)
        let followUp = FeedbackFollowUpController(
            file: dir.appendingPathComponent("f.json"),
            session: makeMockSession(),
            defaults: makeIsolatedDefaults(),
            directRegistrationDirectory: dir.appendingPathComponent("d", isDirectory: true)
        )

        // Shortened GitHub link case:
        store.notes = String(repeating: "L", count: 12_000)
        XCTAssertFalse(store.openGitHubReport(followUp: followUp, using: { _ in false }))
        XCTAssertEqual(store.operationActionFailure?.linkOmitted, true)
        XCTAssertTrue(store.copyOperationActionFailureLink(using: { _ in true }))
        XCTAssertEqual(
            store.statusKey,
            "Shortened GitHub link copied. Copy or save the full report if needed.",
            "H29-23: Shortened Copy Link must not report 'Report copied.'"
        )

        // Clipboard failure case:
        XCTAssertFalse(store.copyOperationActionFailureLink(using: { _ in false }))
        XCTAssertEqual(
            store.statusKey,
            "Could not copy the GitHub link. Copy or save the full report instead."
        )

        // Full (non-shortened) GitHub link case:
        store.notes = "Short note"
        store.includeDiagnostics = false
        XCTAssertFalse(store.openGitHubReport(followUp: followUp, using: { _ in false }))
        XCTAssertEqual(store.operationActionFailure?.linkOmitted, false)
        XCTAssertTrue(store.copyOperationActionFailureLink(using: { _ in true }))
        XCTAssertEqual(store.statusKey, "GitHub link copied.")
    }

    // MARK: - H29-24 [P3]: Unlinking last unread reply retires reply copy & open failures

    @MainActor
    func testH29_24_UnlinkingLastUnreadReplyRetiresReplyCopyAndOpenFailures() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h29-24", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "feedback.followReplies")

        let inc1 = UUID()
        let inc2 = UUID()
        let issue55 = FeedbackIssue(number: 55, title: "Issue 55", body: "", author: "reporter", createdAt: Date())
        let issue56 = FeedbackIssue(number: 56, title: "Issue 56", body: "", author: "reporter", createdAt: Date())
        let rawReply1 = FeedbackReply(id: 1, author: "maintainer", body: "hi", createdAt: Date())
        let rawReply2 = FeedbackReply(id: 2, author: "maintainer", body: "hi2", createdAt: Date())

        var seed = FeedbackFollowUpState()
        seed.register(incident: inc1, date: Date())
        seed.register(incident: inc2, date: Date())
        _ = try seed.associate(incident: inc1, candidates: [issue55], manual: true)
        _ = try seed.associate(incident: inc2, candidates: [issue56], manual: true)
        seed.merge(number: 55, replies: [rawReply1])
        seed.merge(number: 56, replies: [rawReply2])
        let stateFile = dir.appendingPathComponent("followup.json")
        try JSONEncoder().encode(seed).write(to: stateFile)

        let controller = FeedbackFollowUpController(
            file: stateFile,
            session: makeMockSession(),
            openURL: { _ in false },
            defaults: defaults,
            directRegistrationDirectory: dir.appendingPathComponent("direct", isDirectory: true)
        )
        controller.notificationRemover = { _ in }
        controller.confirmUnlinkIssueForTesting = { _, _ in true }
        XCTAssertTrue(waitUntil { controller.state.unread.count == 2 })
        let reply1 = try XCTUnwrap(controller.state.unread.first(where: { $0.issue.number == 55 }))
        let reply2 = try XCTUnwrap(controller.state.unread.first(where: { $0.issue.number == 56 }))

        XCTAssertFalse(controller.copyReplyLink(reply1.url, forItemID: reply1.id, writer: { _ in false }))
        XCTAssertFalse(controller.open(reply1))
        XCTAssertFalse(controller.copyReplyLink(reply2.url, forItemID: reply2.id, writer: { _ in false }))
        XCTAssertNotNil(controller.failedCopyLinks[reply1.id])
        XCTAssertNotNil(controller.scopedFailures[.replyOpen(reply1.id)])

        var unlinked = false
        controller.unlinkIssue(for: inc1, expectedIssueNumber: 55) { _ in unlinked = true }
        XCTAssertTrue(waitUntil { unlinked })
        XCTAssertNil(controller.failedCopyLinks[reply1.id], "H29-24: Disappearing unread reply must retire its failed copy link")
        XCTAssertNil(controller.scopedFailures[.replyOpen(reply1.id)], "H29-24: Disappearing unread reply must retire its reply-open failure")
        XCTAssertNotNil(controller.failedCopyLinks[reply2.id], "H29-24: Unrelated still-unread reply failure must stay intact")
    }

    // MARK: - H29-25 [P3]: CLI recovery guidance & path-free diagnostic pendingRepairLedger status

    func testH29_25_CLIRecoveryGuidanceAndPathFreeDiagnosticLedgerStatus() throws {
        let (appURL, extURL) = try makeDummyAppBundle(at: isolation.rootDirectory)
        let badLedger = isolation.rootDirectory.appendingPathComponent("secret-user-dir/ledger.json")
        try FileManager.default.createDirectory(at: badLedger.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{corrupt".utf8).write(to: badLedger)

        let healthyRunner: QuickLookRegistration.Runner = { exe, _ in
            if exe.hasSuffix("codesign") { return RegistrationCommandResult(status: 0, output: "") }
            return RegistrationCommandResult(status: 0, output: "+ com.xykong.Markdown.QuickLook(1.0)\t\(extURL.path)\n")
        }
        let diag = QuickLookRegistration.diagnosticSummary(
            appURL: appURL,
            runner: healthyRunner,
            orderProvider: { [QuickLookRegistration.identifier] },
            editorProvider: { _ in "com.other.A" },
            defaultsStore: makeIsolatedDefaults(),
            ledgerURL: badLedger
        )
        XCTAssertTrue(diag.contains("- pendingRepairLedger: unreadable"), "H29-25: Diagnostics must expose read-only pendingRepairLedger status")
        XCTAssertFalse(diag.contains("secret-user-dir"), "H29-25: Diagnostic summary must stay strictly path-free")

        let absentLedger = isolation.rootDirectory.appendingPathComponent("absent-ledger.json")
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: absentLedger), "none")

        var recoveryFail = QuickLookRepairResult()
        recoveryFail.errors = ["repair-startup-recovery-unresolved"]
        let cliStartup = CLIErrorGuidance.formatQuickLookRepairFailure(result: recoveryFail, languagePreference: "en")
        XCTAssertTrue(cliStartup.contains("pendingRepairLedger"), "H29-25: CLI startup-recovery guidance must explain pending ledger recovery")
        XCTAssertFalse(cliStartup.contains("to see which registration step failed"))

        var baselineFail = QuickLookRepairResult()
        baselineFail.errors = ["repair-baseline-ledger-failed"]
        let cliBaseline = CLIErrorGuidance.formatQuickLookRepairFailure(result: baselineFail, languagePreference: "en")
        XCTAssertTrue(cliBaseline.contains("Application Support"), "H29-25: CLI baseline-ledger guidance must explain Application Support check")
    }
}
