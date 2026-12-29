import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R39HostGitHubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func setHandler(_ handler: ((URLRequest) -> (Int, [String: String], Data))?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> (Int, [String: String], Data))? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let (code, headers, data) = handler?(request) ?? (200, ["Content-Type": "application/json"], Data("[]".utf8))
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 39 Wave R39-3 (Host App & CLI: F-01..F-15).
final class Round39HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r39-host")
        resetHooks()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: AppDelegate.self) }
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
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetHooks() {
        R39HostGitHubURLProtocol.setHandler(nil)
        MainActor.assumeIsolated {
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
            FeedbackMaterialWindow.spillFileWriterForTesting = nil
            FeedbackMaterialWindow.spillFileRemoverForTesting = nil
            FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
            FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
            FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
            FeedbackMaterialWindow.busyOperationTimeoutForTesting = nil
            FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
            FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
            FeedbackMaterialWindow.oversizedCloseAlertPresenterForTesting = nil
            FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
            FeedbackMaterialWindow.resourceBudgetProbeForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryEnumeratorForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSavePendingMarkerWriterForTesting = nil
            GeneralFeedbackDraftStore.failedSaveLockTimeoutForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = nil
            GeneralFeedbackDraftStore.maxFailedSaveIndexBytesForTesting = nil
            GeneralFeedbackDraftStore.beforeFailedSaveIndexPublishHookForTesting = nil
            GeneralFeedbackDraftStore.beforeReportWriteHookForTesting = nil
            GeneralFeedbackDraftStore.shared.reset()
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        WindowAccessor.canonicalPathResolverForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.test.r39host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makePreservedState(
        id: UUID = UUID(),
        liveParentOwnerSnapshotID: UUID? = nil,
        sample: String = "",
        notes: String = "",
        textRev: UInt64 = 1,
        includeDiagnostics: Bool = true,
        diagRev: UInt64 = 1,
        explicitDiag: Bool = false,
        userEditedDiag: Bool = false,
        customDiag: String? = nil,
        diagContentRev: UInt64 = 0,
        alternates: [FeedbackMaterialWindow.RetainedConflictSnapshot] = []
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
            alternateSnapshot: alternates.first,
            additionalAlternates: Array(alternates.dropFirst())
        )
    }

    /// Helper that creates a two-version (or three-version) Keep Both materials window where
    /// parent A (revs 9/10) is kept alongside disk B (revs 2/3) [and optional alternate C (revs 5/6)].
    @MainActor
    private func makeKeepBothWindow(
        spillDir: URL,
        includeThirdAlternateC: Bool = false
    ) throws -> (FeedbackMaterialWindow, IncidentDraft, ErrorIncident) {
        let inc = ErrorIncident(kind: .general, source: .app)
        let id = inc.id

        var altsOnDisk: [FeedbackMaterialWindow.RetainedConflictSnapshot] = []
        if includeThirdAlternateC {
            altsOnDisk.append(FeedbackMaterialWindow.RetainedConflictSnapshot(
                id: UUID(),
                sampleSlot: FeedbackMaterialWindow.MaterialSlot(
                    text: "SAMPLE_BODY_C",
                    originalURL: nil,
                    provenance: "user-edited-sample",
                    displayName: "sample.md",
                    resources: []
                ),
                documentSlot: nil,
                previousDocumentSlot: nil,
                activeModeIndex: 0,
                includeDiagnostics: true,
                diagnosticsEditRevision: 5,
                diagnosticsContentRevision: 6,
                explicitDiagnosticsChoice: true,
                userEditedDiagnostics: true,
                customDiagnostics: "EDITED_DIAG_C_REV6",
                notes: "NOTES_C_REV5",
                textEditRevision: 5
            ))
        }
        let stateB = makePreservedState(
            sample: "SAMPLE_BODY_B",
            notes: "NOTES_B_REV2",
            textRev: 2,
            includeDiagnostics: true,
            diagRev: 2,
            explicitDiag: true,
            userEditedDiag: true,
            customDiag: "EDITED_DIAG_B_REV3",
            diagContentRev: 3,
            alternates: altsOnDisk
        )
        try JSONEncoder().encode(stateB).write(to: spillDir.appendingPathComponent("\(id.uuidString).json"))

        let parentDraft = IncidentDraft(inc)
        parentDraft.restoreNotes("NOTES_A_REV9")
        parentDraft.textEditRevision = 9
        parentDraft.includeDiagnostics = true
        parentDraft.diagnosticsEditRevision = 9
        parentDraft.explicitDiagnosticsChoice = true
        parentDraft.userEditedDiagnostics = true
        parentDraft.customDiagnostics = "EDITED_DIAG_A_REV10"
        parentDraft.diagnosticsContentRevision = 10
        ErrorFeedback.liveGeneralDraftSnapshotProvider = { requestedID in
            requestedID == id ? parentDraft : nil
        }

        var blockProbe = true
        FeedbackMaterialWindow.spillFileReaderForTesting = { url in
            if blockProbe { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
            return try Data(contentsOf: url)
        }
        let matDraft = IncidentDraft(inc)
        matDraft.restoreNotes("NOTES_A_REV9")
        matDraft.textEditRevision = 9
        matDraft.includeDiagnostics = true
        matDraft.diagnosticsEditRevision = 9
        matDraft.explicitDiagnosticsChoice = true
        matDraft.userEditedDiagnostics = true
        matDraft.customDiagnostics = "EDITED_DIAG_A_REV10"
        matDraft.diagnosticsContentRevision = 10

        let win = FeedbackMaterialWindow(matDraft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting && win.hasProtectedUnreadableSpillForTesting })
        win.setSourceTextForTesting("SAMPLE_BODY_A")

        blockProbe = false
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = { _ in .keepBoth }
        win.clickRetrySpillRestoreForTesting()
        XCTAssertTrue(waitUntil {
            !win.isSpillRestoreInFlightForTesting
                && !win.isSpillSaveInFlightForTesting
                && !win.hasSpillConflictForTesting
                && !win.hasProtectedUnreadableSpillForTesting
                && win.isSwitchAlternateSnapshotVisibleForTesting
        })
        return (win, parentDraft, inc)
    }

    // MARK: - F-01 (P1): Newer parent opt-out updates active alternate B, omits diagnostics in ZIP, and persists across rotations

    @MainActor
    func testF01_NewerParentOptOutExcludesDiagnosticsFromAlternateBZIPAndCarriesThroughRotations() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f01-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let (win, parentDraft, _) = try makeKeepBothWindow(spillDir: spillDir, includeThirdAlternateC: false)
        defer {
            win.window?.isReleasedWhenClosed = false
            win.window?.close()
        }

        // Switch from A to B (revs 2/3, diagnostics enabled).
        XCTAssertEqual(win.editorTextForTesting, "SAMPLE_BODY_A")
        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.editorTextForTesting, "SAMPLE_BODY_B")
        XCTAssertEqual(win.draftNotesForTesting, "NOTES_B_REV2")
        XCTAssertEqual(win.draftCustomDiagnosticsForTesting, "EDITED_DIAG_B_REV3")

        // Uncheck diagnostics in parent A at newer explicit revision 11 and sync!
        parentDraft.includeDiagnostics = false
        parentDraft.diagnosticsEditRevision = 11
        parentDraft.explicitDiagnosticsChoice = true
        FeedbackMaterialWindow.syncLiveParentDraftIfOpen(parentDraft)

        // B's independent notes/customDiagnostics remain intact, while its ZIP diagnostics MUST be empty!
        XCTAssertEqual(win.draftNotesForTesting, "NOTES_B_REV2")
        XCTAssertEqual(win.draftCustomDiagnosticsForTesting, "EDITED_DIAG_B_REV3")

        var capturedDiagnostics: [String] = []
        win.zipPreparerForTesting = { src, mode, diag, id, url, res, prov, fmt, scope, off, unk, _ in
            capturedDiagnostics.append(diag)
            return try FeedbackReproduction.prepare(
                source: src, mode: mode, diagnostics: diag, incident: id,
                originalURL: url, resources: res, provenance: prov,
                sourceFormat: fmt, windowScope: scope, startLineOffset: off, startLineUnknown: unk
            )
        }
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = { _ in .alertSecondButtonReturn }
        win.triggerSaveZIPForTesting()
        XCTAssertTrue(waitUntil { capturedDiagnostics.count == 1 })
        XCTAssertEqual(capturedDiagnostics[0], "", "F-01: ZIP for B must omit diagnostics after newer parent opt-out")

        // Rotate twice (B -> A -> B) and repeat ZIP check -> opt-out persists across rotations while keeping each version's text independent!
        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.editorTextForTesting, "SAMPLE_BODY_A")
        XCTAssertEqual(win.draftNotesForTesting, "NOTES_A_REV9")
        XCTAssertEqual(win.draftCustomDiagnosticsForTesting, "EDITED_DIAG_A_REV10")
        win.triggerSaveZIPForTesting()
        XCTAssertTrue(waitUntil { capturedDiagnostics.count == 2 })
        XCTAssertEqual(capturedDiagnostics[1], "", "F-01: Rotating to A must preserve opt-out")

        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.editorTextForTesting, "SAMPLE_BODY_B")
        XCTAssertEqual(win.draftNotesForTesting, "NOTES_B_REV2")
        XCTAssertEqual(win.draftCustomDiagnosticsForTesting, "EDITED_DIAG_B_REV3")
        win.triggerSaveZIPForTesting()
        XCTAssertTrue(waitUntil { capturedDiagnostics.count == 3 })
        XCTAssertEqual(capturedDiagnostics[2], "", "F-01: Rotating back to B must still omit diagnostics")
    }

    // MARK: - F-02 (P1): Synchronizing three saved versions (A, B, C) never overwrites unrelated alternate C

    @MainActor
    func testF02_SyncWithThreeSavedVersionsPreservesUnrelatedAlternateCInBothOrders() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f02-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let (win, _, inc) = try makeKeepBothWindow(spillDir: spillDir, includeThirdAlternateC: true)
        defer {
            win.window?.isReleasedWhenClosed = false
            win.window?.close()
        }

        // Order is A with alternates [B, C]. Switch once -> B is active, alternates are [C, A]!
        XCTAssertEqual(win.editorTextForTesting, "SAMPLE_BODY_A")
        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.editorTextForTesting, "SAMPLE_BODY_B")

        // Sync from unchanged live parent A (both direct sync and termination save!).
        _ = win.syncFromLiveParent()
        _ = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertTrue(waitUntil { !win.isSpillSaveInFlightForTesting && !FeedbackMaterialWindow.hasPendingSpillSaves })

        // Rotate through ALL 3 versions and verify EVERY sample, notes, and customDiagnostics byte-for-byte!
        var seen: [String: (notes: String, diag: String?)] = [:]
        for _ in 0..<3 {
            seen[win.editorTextForTesting] = (win.draftNotesForTesting, win.draftCustomDiagnosticsForTesting)
            win.switchToAlternateSnapshotForTesting()
        }
        XCTAssertEqual(seen["SAMPLE_BODY_A"]?.notes, "NOTES_A_REV9")
        XCTAssertEqual(seen["SAMPLE_BODY_A"]?.diag, "EDITED_DIAG_A_REV10")
        XCTAssertEqual(seen["SAMPLE_BODY_B"]?.notes, "NOTES_B_REV2")
        XCTAssertEqual(seen["SAMPLE_BODY_B"]?.diag, "EDITED_DIAG_B_REV3")
        XCTAssertEqual(seen["SAMPLE_BODY_C"]?.notes, "NOTES_C_REV5", "F-02: Unrelated alternate C must NOT be overwritten with A's notes")
        XCTAssertEqual(seen["SAMPLE_BODY_C"]?.diag, "EDITED_DIAG_C_REV6", "F-02: Unrelated alternate C must NOT be overwritten with A's diagnostics")

        // Also verify persisted disk JSON preserves all 3 versions distinctly!
        let files = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(files.count, 1)
        let decoded = try JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: Data(contentsOf: files[0]))
        let snaps = decoded.allDistinctSnapshots()
        XCTAssertEqual(snaps.count, 3)
        let bySample = Dictionary(uniqueKeysWithValues: snaps.map { ($0.sampleSlot.text, $0) })
        XCTAssertEqual(bySample["SAMPLE_BODY_A"]?.notes, "NOTES_A_REV9")
        XCTAssertEqual(bySample["SAMPLE_BODY_B"]?.notes, "NOTES_B_REV2")
        XCTAssertEqual(bySample["SAMPLE_BODY_C"]?.notes, "NOTES_C_REV5")
        XCTAssertEqual(bySample["SAMPLE_BODY_C"]?.customDiagnostics, "EDITED_DIAG_C_REV6")
        _ = inc
    }

    // MARK: - F-03 (P1): Closing materials window before quitting preserves active B and updates only parent-owned A

    @MainActor
    func testF03_ClosingMaterialsWindowBeforeQuitPreservesActiveBAndAppliesOnlyRealParentEditsToA() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f03-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let (win, parentDraft, inc) = try makeKeepBothWindow(spillDir: spillDir, includeThirdAlternateC: false)
        let id = inc.id

        // Switch to older B (active = B, alternate = A), then close the materials window cleanly!
        win.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(win.editorTextForTesting, "SAMPLE_BODY_B")
        let window = try XCTUnwrap(win.window)
        window.isReleasedWhenClosed = false
        _ = win.windowShouldClose(window)
        XCTAssertTrue(waitUntil { !win.isSpillSaveInFlightForTesting && !FeedbackMaterialWindow.hasOpenRetainedWindow(for: id) })
        XCTAssertTrue(FeedbackMaterialWindow.hasClosedVerifiedBacking(for: id))

        // 1. Quit with UNCHANGED parent A -> revalidates on-disk backing without rewriting AND keeps active B & alternate A byte-for-byte intact (F-03, R40 F-03)!
        let filesBeforeUnchanged = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(filesBeforeUnchanged.count, 1)
        let revBeforeUnchanged = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: filesBeforeUnchanged[0]))
        let scheduledOnUnchanged = FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: parentDraft.notes,
            notesEditRevision: parentDraft.textEditRevision,
            includeDiagnostics: parentDraft.includeDiagnostics,
            diagnosticsEditRevision: parentDraft.diagnosticsEditRevision,
            diagnosticsContentRevision: parentDraft.diagnosticsContentRevision,
            explicitDiagnosticsChoice: parentDraft.explicitDiagnosticsChoice,
            userEditedDiagnostics: parentDraft.userEditedDiagnostics,
            customDiagnostics: parentDraft.customDiagnostics
        )
        XCTAssertTrue(scheduledOnUnchanged, "R40 F-03: Unchanged parent A revalidates backing file on disk under lock")
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })

        let files1 = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(files1.count, 1)
        XCTAssertEqual(PrivateFileWriter.lstatRevision(at: files1[0]), revBeforeUnchanged, "F-03: Unchanged parent A must reuse intact backing without rewriting")
        let decoded1 = try JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: Data(contentsOf: files1[0]))
        XCTAssertEqual(decoded1.sampleSlot.text, "SAMPLE_BODY_B")
        XCTAssertEqual(decoded1.notes, "NOTES_B_REV2", "F-03: Active B's notes must survive quit intact")
        XCTAssertEqual(decoded1.customDiagnostics, "EDITED_DIAG_B_REV3", "F-03: Active B's diagnostics must survive quit intact")
        XCTAssertEqual(decoded1.alternateSnapshot?.sampleSlot.text, "SAMPLE_BODY_A")
        XCTAssertEqual(decoded1.alternateSnapshot?.notes, "NOTES_A_REV9")
        XCTAssertEqual(decoded1.alternateSnapshot?.customDiagnostics, "EDITED_DIAG_A_REV10")

        // 2. Now make a REAL edit to parent A after closing -> quit updates ONLY alternate A while leaving active B untouched!
        let wroteOnEdit = FeedbackMaterialWindow.persistGeneralDraftOnTermination(
            incidentID: id,
            notes: "NOTES_A_EDITED_AFTER_CLOSE_REV12",
            notesEditRevision: 12,
            includeDiagnostics: true,
            diagnosticsEditRevision: 9,
            diagnosticsContentRevision: 13,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "EDITED_DIAG_A_AFTER_CLOSE_REV13"
        )
        XCTAssertTrue(wroteOnEdit)
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })

        let files2 = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(files2.count, 1)
        let decoded2 = try JSONDecoder().decode(FeedbackMaterialWindow.PreservedMaterialState.self, from: Data(contentsOf: files2[0]))
        XCTAssertEqual(decoded2.sampleSlot.text, "SAMPLE_BODY_B")
        XCTAssertEqual(decoded2.notes, "NOTES_B_REV2", "F-03: Real edit to A must NEVER overwrite active B's notes")
        XCTAssertEqual(decoded2.customDiagnostics, "EDITED_DIAG_B_REV3", "F-03: Real edit to A must NEVER overwrite active B's diagnostics")
        XCTAssertEqual(decoded2.alternateSnapshot?.sampleSlot.text, "SAMPLE_BODY_A")
        XCTAssertEqual(decoded2.alternateSnapshot?.notes, "NOTES_A_EDITED_AFTER_CLOSE_REV12")
        XCTAssertEqual(decoded2.alternateSnapshot?.customDiagnostics, "EDITED_DIAG_A_AFTER_CLOSE_REV13")
    }

    // MARK: - F-04 (P1): Quick Look repair rejects invalid split-role identifiers before any mutation

    func testF04_QuickLookRepairRejectsUnrepresentableSplitRoleBeforeAnyMutationAndRoundTripsValidSplitRole() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f04", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fakeApp = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeAppex = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeAppex, withIntermediateDirectories: true)

        let lockURL = dir.appendingPathComponent("global.lock")
        let ledgerURL = dir.appendingPathComponent("ql-repair-ledger.json")
        QuickLookRegistration.globalRepairLockURLForTesting = lockURL

        // 1. Invalid split viewer role ("Editor" — no dot!) AND >128-byte role identifier -> ZERO mutation commands!
        for badViewer in ["Editor", "com.example." + String(repeating: "a", count: 120)] {
            var commands: [(String, [String])] = []
            let res = QuickLookRegistration.repair(
                appURL: fakeApp,
                runner: { exe, args in
                    commands.append((exe, args))
                    return .init(status: 0, output: "")
                },
                roleHandlersProvider: { uti in
                    uti == "net.daringfireball.markdown"
                        ? .init(all: "com.example.Writer", viewer: badViewer, editor: "com.example.Writer")
                        : .init(all: "com.example.Writer", viewer: "com.example.Writer", editor: "com.example.Writer")
                },
                setRoleHandlerProvider: { _, _, _ in XCTFail("F-04: Must not mutate roles"); return noErr },
                ledgerURL: ledgerURL
            )
            XCTAssertFalse(res.succeeded)
            XCTAssertEqual(res.failureStage, "repair-baseline-unrepresentable")
            XCTAssertFalse(commands.contains(where: { $0.0.contains("lsregister") || $0.0.contains("pluginkit") || $0.0.contains("defaults") }),
                           "F-04 (\(badViewer)): Must execute ZERO registration/system mutations on unrepresentable split role")
            XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path),
                           "F-04 (\(badViewer)): Must not write an invalid active ledger on disk")
            let cliGuidance = CLIErrorGuidance.formatQuickLookRepairFailure(result: res, languagePreference: "en")
            XCTAssertTrue(cliGuidance.contains("repair-baseline-unrepresentable"))
        }

        // 2. Positive control: valid split-role baseline writes a ledger that startup recovery accepts cleanly!
        var hitLS = false
        let interruptedRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            runner: { exe, _ in
                if exe.hasSuffix("codesign") { return .init(status: 0, output: "") }
                if exe.hasSuffix("lsregister") { hitLS = true; return .init(status: 1, output: "simulated fail") }
                return .init(status: 0, output: "")
            },
            roleHandlersProvider: { uti in
                uti == "net.daringfireball.markdown"
                    ? .init(all: "com.example.Writer", viewer: "com.example.Viewer", editor: "com.example.Writer")
                    : .init(all: "com.example.Writer", viewer: "com.example.Writer", editor: "com.example.Writer")
            },
            setRoleHandlerProvider: { _, _, _ in noErr },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(hitLS)
        XCTAssertFalse(interruptedRes.succeeded)
        // Startup reconciliation of any active valid split-role ledger succeeds cleanly (never unresolved)!
        let validLedger = dir.appendingPathComponent("valid-split-ledger.json")
        let validPayload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "expectedExtensionPath": fakeAppex.path,
            "editorsRestored": false,
            "preEditors": ["net.daringfireball.markdown": "com.example.Writer"],
            "preEditorRoles": [
                "net.daringfireball.markdown": [
                    "all": "com.example.Writer",
                    "viewer": "com.example.Viewer",
                    "editor": "com.example.Writer"
                ]
            ],
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "displayOrderObservedComplete": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "userHasOrderedObservedComplete": false,
            "priorPluginElection": "unknown",
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "unknown"
        ]
        try JSONSerialization.data(withJSONObject: validPayload).write(to: validLedger)
        let startupOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: validLedger,
            roleHandlersProvider: { _ in .init(all: "com.example.Writer", viewer: "com.example.Viewer", editor: "com.example.Writer") },
            setRoleHandlerProvider: { _, _, _ in noErr }
        )
        XCTAssertEqual(startupOutcome, .reconciled, "F-04: Valid split-role active ledger must round-trip through startup recovery cleanly")
    }

    // MARK: - F-05 (P2): Repeated identical failed saves keep RAM under budget and allow rescan corruption refresh

    @MainActor
    func testF05_RepeatedIdenticalFailedSavesPreserveRAMBudgetAndRescanCorruptionRefresh() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f05-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.maxFailedSaveInMemoryBytesForTesting = 256

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = String(repeating: "A", count: 1024)
        let dest = isolation.rootDirectory.appendingPathComponent("fail-dest.md")

        // Fail save #1 -> spills to disk and evicts RAM under 256-byte budget!
        var save1Done = false
        store.saveReportAsyncDetailed(
            to: dest,
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _, _ in save1Done = true }
        )
        XCTAssertTrue(waitUntil { save1Done && !store.hasPendingRecoveryPersistence })
        XCTAssertEqual(store.failedReportSaves.count, 1)
        XCTAssertLessThanOrEqual(store.totalFailedReportSaveInMemoryBytes, 256)
        let rowID = store.failedReportSaves[0].id
        let spilledURL = try XCTUnwrap(store.failedReportSaves[0].spilledSnapshotURL)

        // Fail save #2 with IDENTICAL incident & bytes -> verifies existing spill and MUST still evict RAM under budget!
        var save2Done = false
        store.saveReportAsyncDetailed(
            to: dest,
            writer: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            completion: { _, _ in save2Done = true }
        )
        XCTAssertTrue(waitUntil { save2Done && !store.hasPendingRecoveryPersistence })
        XCTAssertEqual(store.failedReportSaves.count, 1)
        XCTAssertEqual(store.failedReportSaves[0].storageGeneration, store.failedReportSaves[0].committedSpillGeneration,
                       "F-05: Verified duplicate must keep storageGeneration == committedSpillGeneration")
        XCTAssertLessThanOrEqual(store.totalFailedReportSaveInMemoryBytes, 256,
                                 "F-05: Repeated identical failed save must still obey RAM eviction budget")

        // Corrupt spilled file on disk and rescan -> corruption flag MUST refresh immediately!
        try Data("TRUNCATED_CORRUPT".utf8).write(to: spilledURL)
        var rescanDone = false
        store.reconcilePersistedFailedSavesOnLaunch { rescanDone = true }
        XCTAssertTrue(waitUntil { rescanDone })
        XCTAssertEqual(store.failedReportSaves.first(where: { $0.id == rowID })?.snapshotCorrupted, true,
                       "F-05: Rescan must refresh corruption flag on row after verified duplicate save")
    }

    // MARK: - F-06 (P2): Damaged report snapshot still exposes Restore Saved Materials independently

    @MainActor
    func testF06_DamagedReportSnapshotStillAllowsRestoreSavedMaterialsAndIncompleteCopyInEitherOrder() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f06-failed-saves", isDirectory: true)
        let matDir = isolation.rootDirectory.appendingPathComponent("f06-materials", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: matDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.spillDirectoryForTesting = matDir

        let originID = UUID()
        let rowID = UUID()
        // Seed valid healthy materials file for originID!
        let healthyMat = makePreservedState(sample: "HEALTHY_REPRO_MATERIALS_F06", notes: "ORIGIN_NOTES", textRev: 2)
        try JSONEncoder().encode(healthyMat).write(to: matDir.appendingPathComponent("\(originID.uuidString).json"))

        // Seed DAMAGED failed-save payload whose index record needs material reassembly!
        let originalBytes = Data("Incident: \(originID.uuidString)\nOriginal report prose before truncation\n".utf8)
        let damagedBytes = Data("Incident: \(originID.uuidString)\nOriginal report".utf8)
        let spillFile = spillDir.appendingPathComponent("failed-save-\(rowID.uuidString)-g1.md")
        try damagedBytes.write(to: spillFile)
        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": rowID.uuidString,
                "originIncidentID": originID.uuidString,
                "originNotesRevision": 2,
                "originDiagnosticsRevision": 1,
                "originDiagnosticsContentRevision": 0,
                "originSaveRequestID": 1,
                "snapshotDigestSHA256": FeedbackAttachmentClient.digest(originalBytes),
                "snapshotByteSize": originalBytes.count,
                "spilledFilename": spillFile.lastPathComponent,
                "storageGeneration": 1,
                "metadataRevision": 0,
                "defaultFilename": "FluxMarkdown-report.md",
                "isArchivedOldestDraft": true,
                "needsMaterialReassembly": true,
                "unverifiableMaterialBaseline": false,
                "materialsDriftDetected": false,
                "materialReadFailed": true,
                "snapshotCorrupted": false,
                "includeFailureDiagnostics": true,
                "isOverflow": false
            ]]
        ]
        try JSONSerialization.data(withJSONObject: indexObj).write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        store.reconcilePersistedFailedSavesOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone })

        let row = try XCTUnwrap(store.failedReportSaves.first(where: { $0.id == rowID }))
        XCTAssertTrue(row.snapshotCorrupted)
        XCTAssertTrue(row.needsMaterialReassembly)
        XCTAssertTrue(store.canRestoreLinkedMaterialsForFailedReportSave(rowID),
                      "F-06: Damaged report snapshot needing material reassembly MUST still expose Restore Saved Materials")

        var restoredMaterialDraft: IncidentDraft?
        store.openMaterialsWindowHandlerForTesting = { restoredMaterialDraft = $0 }
        XCTAssertTrue(store.restoreLinkedMaterialsForFailedReportSave(rowID, openMaterialsWindow: false))
        XCTAssertEqual(restoredMaterialDraft?.incident.id, originID)
        // Row MUST still remain present for incomplete copy salvage without dismissal!
        XCTAssertNotNil(store.failedReportSaves.first(where: { $0.id == rowID }))
        let salvagedDest = isolation.rootDirectory.appendingPathComponent("f06-salvaged.md")
        var saveDone = false
        var saveOK = false
        store.retrySaveFailedReportSnapshot(rowID, to: salvagedDest, allowCorruptedSalvage: true, completion: { ok in
            saveOK = ok
            saveDone = true
        })
        XCTAssertTrue(waitUntil { saveDone })
        XCTAssertTrue(saveOK)
        XCTAssertEqual(try Data(contentsOf: salvagedDest), damagedBytes)
    }

    // MARK: - F-07 (P2): Pending write marker cannot resurrect a dismissed/retired report when cleanup deletion fails

    @MainActor
    func testF07_PendingWriteMarkerDoesNotResurrectDismissedReportWhileNewerGenerationStillRecovers() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f07-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let dismissedID = UUID()
        let newerID = UUID()
        let bytes1 = Data("Incident: \(dismissedID.uuidString)\nDismissed gen 1\n".utf8)
        let file1 = spillDir.appendingPathComponent("failed-save-\(dismissedID.uuidString)-g1.md")
        try bytes1.write(to: file1)

        // Seed leftover pending ownership marker for dismissed gen 1 (dead PID 999_999) + retired tombstone in index!
        let marker1: [String: Any] = [
            "version": 1,
            "id": dismissedID.uuidString,
            "storageGeneration": 1,
            "spilledFilename": file1.lastPathComponent,
            "snapshotDigestSHA256": FeedbackAttachmentClient.digest(bytes1),
            "snapshotByteSize": bytes1.count,
            "ownerPID": 999_999
        ]
        try JSONSerialization.data(withJSONObject: marker1)
            .write(to: spillDir.appendingPathComponent("failed-save-pending-\(dismissedID.uuidString)-g1.json"))

        // Also seed a retired gen 1 AND a genuinely newer pending marker gen 2 for `newerID`!
        let bytesNew2 = Data("Incident: \(newerID.uuidString)\nFresh gen 2\n".utf8)
        let fileNew2 = spillDir.appendingPathComponent("failed-save-\(newerID.uuidString)-g2.md")
        try bytesNew2.write(to: fileNew2)
        let markerNew2: [String: Any] = [
            "version": 1,
            "id": newerID.uuidString,
            "storageGeneration": 2,
            "spilledFilename": fileNew2.lastPathComponent,
            "snapshotDigestSHA256": FeedbackAttachmentClient.digest(bytesNew2),
            "snapshotByteSize": bytesNew2.count,
            "ownerPID": 999_999
        ]
        try JSONSerialization.data(withJSONObject: markerNew2)
            .write(to: spillDir.appendingPathComponent("failed-save-pending-\(newerID.uuidString)-g2.json"))

        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [],
            "retiredEntries": [
                [
                    "id": dismissedID.uuidString,
                    "storageGeneration": 1,
                    "spilledFilename": file1.lastPathComponent
                ],
                [
                    "id": newerID.uuidString,
                    "storageGeneration": 1,
                    "spilledFilename": "failed-save-\(newerID.uuidString)-g1.md"
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: indexObj)
            .write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        // Inject failing cleanup remover so retired file1 cannot be unlinked!
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = { url in
            if url.lastPathComponent == file1.lastPathComponent {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            try FileManager.default.removeItem(at: url)
        }

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        store.reconcilePersistedFailedSavesOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone })

        XCTAssertNil(store.failedReportSaves.first(where: { $0.id == dismissedID }),
                     "F-07: Dismissed generation must NOT resurrect from leftover pending marker")
        XCTAssertTrue(store.failedSpillCleanupFailures.contains(where: { $0.filename == file1.lastPathComponent }),
                      "F-07: Failed cleanup deletion must remain retryable")
        XCTAssertNotNil(store.failedReportSaves.first(where: { $0.id == newerID }),
                        "F-07: Genuinely newer generation (> retired gen) must still recover")
    }

    // MARK: - F-08 (P2): Retrying Clear Error History preserves feedback edits and explicit diagnostics opt-out

    @MainActor
    func testF08_RetryingClearErrorHistoryPreservesEditedNotesAndDiagnosticsOptOut() throws {
        var clearCalls = 0
        var alertCalls = 0
        var reportedDraft: IncidentDraft?

        MarkdownApp.clearErrorHistoryWithRecovery(
            clearAction: {
                clearCalls += 1
                return false
            },
            presentAlert: { alert in
                alertCalls += 1
                if alertCalls == 1 {
                    let controls = alert.accessoryView as? IncidentFeedbackControls
                    XCTAssertNotNil(controls)
                    controls?.setIncludeDiagnosticsForTesting(false)
                    controls?.applyReviewedNotesForTesting("User detailed notes before Try Again")
                    return .alertFirstButtonReturn // Try Again
                }
                return .alertSecondButtonReturn // Report This Problem
            },
            reportIncident: { draft in
                reportedDraft = draft
            }
        )

        XCTAssertEqual(clearCalls, 2)
        XCTAssertEqual(alertCalls, 2)
        let delivered = try XCTUnwrap(reportedDraft)
        XCTAssertFalse(delivered.includeDiagnostics, "F-08: Explicit diagnostics opt-out must survive Try Again")
        XCTAssertEqual(delivered.notes, "User detailed notes before Try Again", "F-08: Edited notes must survive Try Again")
    }

    // MARK: - F-09 (P2): Materials editor opt-out strips auto-inserted app version identically to direct alert opt-out

    @MainActor
    func testF09_MaterialsHandoffStripsAutoInsertedAppVersionOnOptOutWhilePreservingUserText() throws {
        let inc = ErrorIncident(
            kind: .update,
            source: .app,
            environment: ["appVersion": "1.66.973"],
            stage: "update-check"
        )
        // Route 1: Direct alert opt-out
        let directDraft = IncidentDraft(inc)
        directDraft.includeDiagnostics = true
        directDraft.prepareDefaultContent()
        XCTAssertTrue(directDraft.notes.contains("1.66.973"))
        directDraft.includeDiagnostics = false
        XCTAssertFalse(directDraft.notes.contains("1.66.973"))

        // Route 2: Open materials editor -> uncheck diagnostics -> Open Feedback Page
        let incoming = IncidentDraft(inc)
        incoming.includeDiagnostics = true
        incoming.prepareDefaultContent()
        XCTAssertTrue(incoming.notes.contains("1.66.973"))
        XCTAssertTrue(incoming.isUsingAutoGeneratedDefaultNotes)

        var handedOff: IncidentDraft?
        let mat = FeedbackMaterialWindow(incoming)
        mat.reportHandler = { handedOff = $0 }
        defer {
            mat.window?.isReleasedWhenClosed = false
            mat.window?.close()
        }
        mat.setSourceTextForTesting("# Sample\n")
        mat.setIncludeDiagnosticsForTesting(false)
        mat.openPage()

        let out = try XCTUnwrap(handedOff)
        XCTAssertFalse(out.includeDiagnostics)
        XCTAssertFalse(out.notes.contains("1.66.973"), "F-09: Opting out in materials editor must remove auto-inserted app version")
        XCTAssertEqual(out.notes, directDraft.notes, "F-09: Both opt-out routes must produce identical auto-generated summary")

        // Positive control: genuinely user-authored version text remains intact on opt-out!
        let userAuthored = IncidentDraft(inc)
        userAuthored.includeDiagnostics = true
        userAuthored.restoreNotes("I manually typed 1.66.973 here")
        var userHandedOff: IncidentDraft?
        let matUser = FeedbackMaterialWindow(userAuthored)
        matUser.reportHandler = { userHandedOff = $0 }
        defer {
            matUser.window?.isReleasedWhenClosed = false
            matUser.window?.close()
        }
        matUser.setSourceTextForTesting("# Sample\n")
        matUser.setIncludeDiagnosticsForTesting(false)
        matUser.openPage()
        XCTAssertEqual(userHandedOff?.notes, "I manually typed 1.66.973 here")
    }

    // MARK: - F-10 (P2): Re-enabling diagnostics on a restored opted-out general draft populates diagnostics once

    @MainActor
    func testF10_ReenablingDiagnosticsOnRestoredGeneralDraftPopulatesGeneratedDiagnosticsOnce() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f10-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        // 1. Save an opted-out general draft with unedited diagnostics omitted on quit.
        let store1 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let id = store1.trackingIncident.id
        store1.notes = "Notes from opted-out session"
        store1.includeDiagnostics = false
        let batch = store1.persistUnsavedDraftsOnTermination()
        XCTAssertNotNil(batch)
        XCTAssertTrue(waitUntil { !FeedbackMaterialWindow.hasPendingSpillSaves })
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()

        // 2. Restore in a fresh store with sentinel generator -> toggle diagnostics ON without another onAppear -> copy!
        let store2 = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var genCalls = 0
        store2.recoveredDiagnosticsGeneratorForTesting = {
            genCalls += 1
            return "## SENTINEL_DIAGNOSTICS_F10"
        }
        var scanDone = false
        store2.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone && store2.recoveredUnsentDrafts.contains(where: { $0.incidentID == id }) })

        XCTAssertTrue(store2.restoreRecoveredUnsentDraft(id, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil { store2.notes == "Notes from opted-out session" && !store2.includeDiagnostics })
        XCTAssertEqual(genCalls, 0)
        XCTAssertEqual(store2.diagnostics, "")

        // Turn diagnostics ON -> sentinel MUST be generated once and appear in copied report!
        store2.includeDiagnostics = true
        XCTAssertEqual(genCalls, 1, "F-10: Re-enabling diagnostics must generate missing unedited diagnostics once")
        XCTAssertTrue(store2.diagnostics.contains("SENTINEL_DIAGNOSTICS_F10"))
        var copiedText = ""
        XCTAssertTrue(store2.copyReport(using: { copiedText = $0; return true }))
        XCTAssertTrue(copiedText.contains("SENTINEL_DIAGNOSTICS_F10"))

        // Toggling off and back on again must NOT invoke generator a second time.
        store2.includeDiagnostics = false
        store2.includeDiagnostics = true
        XCTAssertEqual(genCalls, 1)

        // Positive control: deliberately user-cleared diagnostics MUST stay empty on toggle!
        store2.diagnostics = ""
        XCTAssertTrue(store2.hasUserEditedDiagnostics)
        store2.includeDiagnostics = false
        store2.includeDiagnostics = true
        XCTAssertEqual(store2.diagnostics, "", "F-10: Deliberately cleared user-edited diagnostics must remain empty")
    }

    // MARK: - F-11 (P2): Repeated view updates coalesce canonical lookups and skip obsolete work before resolving

    @MainActor
    func testF11_RepeatedUpdatesCoalesceCanonicalLookupAndDetachedWorkSkipsBlockingResolver() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url1 = dir.appendingPathComponent("slow-doc.md")
        let url2 = dir.appendingPathComponent("fast-doc.md")
        try "# 1\n".write(to: url1, atomically: true, encoding: .utf8)
        try "# 2\n".write(to: url2, atomically: true, encoding: .utf8)

        let store = DocumentWindowPlacementStore()
        let pendingTarget = dir.appendingPathComponent("other-pending.md")
        let pendingPlacement = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 100, y: 100, width: 700, height: 500), displayID: 1))
        store.set(pendingPlacement, for: pendingTarget)

        let win1 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let win2 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(contentsOf: [win1, win2])

        let coord1 = WindowAccessor.Coordinator()
        coord1.currentFileURL = url1
        coord1.monitor(window: win1, startupPhase: .settled)

        let coord2 = WindowAccessor.Coordinator()
        coord2.currentFileURL = url2
        coord2.monitor(window: win2, startupPhase: .settled)

        let lock = NSLock()
        var url1Calls = 0
        var url2Calls = 0
        var enteredURL1 = false
        let releaseURL1 = DispatchSemaphore(value: 0)
        defer { releaseURL1.signal() }

        WindowAccessor.canonicalPathResolverForTesting = { url in
            if url == url1 {
                let first: Bool = lock.withLock {
                    url1Calls += 1
                    let isFirst = (url1Calls == 1)
                    if isFirst { enteredURL1 = true }
                    return isFirst
                }
                if first {
                    _ = releaseURL1.wait(timeout: .now() + 5.0)
                }
                return url.standardizedFileURL.path
            }
            lock.withLock { url2Calls += 1 }
            return url.standardizedFileURL.path
        }

        // Schedule initial lookup for win1, wait until resolver is blocked inside call 1,
        // then simulate 10 repeated SwiftUI view updates for the SAME URL on win1!
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: win1, url: url1, coordinator: coord1, store: store)
        XCTAssertTrue(waitUntil { lock.withLock { enteredURL1 } })
        for _ in 0..<10 {
            WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: win1, url: url1, coordinator: coord1, store: store)
        }

        // Enqueue win2's lookup and detach win1 while call 1 is still running!
        var win2Completed = false
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: win2, url: url2, coordinator: coord2, store: store) { _ in
            win2Completed = true
        }
        coord1.stopMonitoring()
        releaseURL1.signal()

        XCTAssertTrue(waitUntil { win2Completed })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(lock.withLock { url1Calls }, 1, "F-11: Repeated updates for unchanged URL must coalesce to ONE resolver call")
        XCTAssertEqual(lock.withLock { url2Calls }, 1, "F-11: Second window lookup must run promptly without waiting behind duplicate calls")
        XCTAssertNil(WindowAccessor.cachedCanonicalPathForTesting(for: win1, url: url1),
                     "F-11: Detached window must not mutate cache after release")
    }

    // MARK: - F-12 (P2): CLI reconciliation distinguishes permanent lock-file collision from busy lock in all 6 locales

    func testF12_CLIReconciliationDistinguishesLockPathCollisionFromBusyLockInAllSixLocales() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f12", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        QuickLookRegistration.lockAcquireTimeoutForTesting = 0.08

        let baselineCollision = dir.appendingPathComponent("baseline-collision.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: baselineCollision, atomically: true, encoding: .utf8)
        // Create a DIRECTORY at `<baseline>.lock` -> permanent lock path failure!
        let lockDirCollision = URL(fileURLWithPath: baselineCollision.path + ".lock")
        try FileManager.default.createDirectory(at: lockDirCollision, withIntermediateDirectories: true)

        var roleWrites = 0
        let collisionOutcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baselineCollision,
            setRoleHandlerProvider: { _, _, _ in roleWrites += 1; return noErr }
        )
        XCTAssertEqual(collisionOutcome, .failed(stage: "reconcile-lock-failed", reason: .operationFailed))
        XCTAssertEqual(roleWrites, 0)

        // Genuine contention: hold `<baseline-busy>.lock` with exclusive flock!
        let baselineBusy = dir.appendingPathComponent("baseline-busy.json")
        try #"{"public.markdown":"com.example.Editor"}"#.write(to: baselineBusy, atomically: true, encoding: .utf8)
        let busyLockPath = baselineBusy.path + ".lock"
        let heldFD = Darwin.open(busyLockPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(heldFD, 0)
        XCTAssertEqual(flock(heldFD, LOCK_EX | LOCK_NB), 0)
        defer {
            _ = flock(heldFD, LOCK_UN)
            Darwin.close(heldFD)
        }
        let busyOutcome = QuickLookRegistration.reconcileEditorBaselineDetailed(
            from: baselineBusy,
            setRoleHandlerProvider: { _, _, _ in roleWrites += 1; return noErr }
        )
        XCTAssertEqual(busyOutcome, .failed(stage: "reconcile-lock-busy", reason: .operationFailed))
        XCTAssertEqual(roleWrites, 0)

        // Verify distinct localized guidance in ALL 6 languages!
        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            let failedMsg = CLIErrorGuidance.formatReconcileEditorStateFailure(
                stage: "reconcile-lock-failed",
                reason: .operationFailed,
                languagePreference: lang
            )
            let busyMsg = CLIErrorGuidance.formatReconcileEditorStateFailure(
                stage: "reconcile-lock-busy",
                reason: .operationFailed,
                languagePreference: lang
            )
            XCTAssertTrue(failedMsg.contains("Stage: reconcile-lock-failed"), "F-12 (\(lang)): missing failed stage")
            XCTAssertTrue(busyMsg.contains("Stage: reconcile-lock-busy"), "F-12 (\(lang)): missing busy stage")
            XCTAssertNotEqual(failedMsg, busyMsg, "F-12 (\(lang)): lock-failed and lock-busy guidance must be distinct")
        }
    }

    // MARK: - F-13 (P3): Malformed reply body rejects page without advancing comment scan watermark

    @MainActor
    func testF13_MalformedReplyBodyFailsPageWithoutAdvancingWatermarkAndRecoversWhenFixed() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f13", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stateFile = dir.appendingPathComponent("followup.json")
        let defaults = makeIsolatedDefaults()

        let inc = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        let issueCreated = Date(timeIntervalSince1970: 1_700_000_000)
        var initialState = FeedbackFollowUpState()
        initialState.register(incident: inc.id, date: issueCreated)
        let issue = FeedbackIssue(number: 99, title: "Test", body: "Incident: \(inc.id.uuidString)", author: "reporter", createdAt: issueCreated)
        try initialState.associate(incident: inc.id, candidates: [issue], manual: true)
        try JSONEncoder().encode(initialState).write(to: stateFile)

        let iso = ISO8601DateFormatter()
        let t1 = iso.string(from: issueCreated.addingTimeInterval(60))
        let t2 = iso.string(from: issueCreated.addingTimeInterval(70))

        var returnMalformed = true
        R39HostGitHubURLProtocol.setHandler { req in
            if req.url?.path.contains("/issues/99/comments") == true {
                let rows: [[String: Any]]
                if returnMalformed {
                    rows = [
                        ["id": 5001, "body": ["nested": "invalid-object"], "user": ["login": "maintainer"], "created_at": t1],
                        ["id": 5002, "body": "Normal reply 2", "user": ["login": "maintainer"], "created_at": t2]
                    ]
                } else {
                    rows = [
                        ["id": 5001, "body": "Recovered reply 1", "user": ["login": "maintainer"], "created_at": t1],
                        ["id": 5002, "body": "Normal reply 2", "user": ["login": "maintainer"], "created_at": t2]
                    ]
                }
                let data = try! JSONSerialization.data(withJSONObject: rows)
                return (200, ["Content-Type": "application/json"], data)
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R39HostGitHubURLProtocol.self]
        defaults.set(true, forKey: "feedback.followReplies")
        let controller = FeedbackFollowUpController(
            file: stateFile,
            session: URLSession(configuration: cfg),
            openURL: { _ in true },
            defaults: defaults,
            attachmentJobsProvider: { [] }
        )

        func awaitCondition(timeout: TimeInterval = 4.0, _ pred: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if pred() { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return pred()
        }

        // Sync #1 with malformed object body -> MUST fail without merging blank reply or advancing watermark!
        controller.refresh(force: true)
        let sawFailure = await awaitCondition { controller.scopedFailures[.replySync] != nil }
        XCTAssertTrue(sawFailure)
        let reportAfterBad = try XCTUnwrap(controller.state.reports.first(where: { $0.incident == inc.id }))
        XCTAssertTrue(controller.state.unread.isEmpty, "F-13: Malformed reply body must NOT merge blank reply")
        XCTAssertNil(reportAfterBad.lastScannedCommentDate, "F-13: Watermark must NOT advance past malformed comment")

        // Sync #2 with corrected payload -> BOTH replies recovered cleanly exactly once!
        returnMalformed = false
        controller.refresh(force: true)
        let sawRecovered = await awaitCondition { controller.state.unread.count == 2 }
        XCTAssertTrue(sawRecovered)
        let bodies = Set(controller.state.unread.map(\.reply.body))
        XCTAssertEqual(bodies, Set(["Recovered reply 1", "Normal reply 2"]))
    }

    // MARK: - F-14 (P3): Host disclosures and accessibility help reflect live diagnostics opt-out across all 6 locales

    @MainActor
    func testF14_HostDisclosuresAndAccessibilityHelpReflectLiveDiagnosticsToggleInAllSixLocales() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = false
        let inc = ErrorIncident(kind: .fileRead, source: .app, stage: "material-read")
        let draft = IncidentDraft(inc)
        let mat = FeedbackMaterialWindow(draft)
        defer {
            mat.window?.isReleasedWhenClosed = false
            mat.window?.close()
        }
        mat.recordOperationFailureForTesting(inc)

        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            LocalizationManager.bootstrapInProcess(initialPreference: lang)
            let withDiag = ErrorFeedback.alertDisclosure(includeDiagnostics: true)
            let withoutDiag = ErrorFeedback.alertDisclosure(includeDiagnostics: false)
            XCTAssertNotEqual(withDiag, withoutDiag, "F-14 (\(lang)): with/without diagnostics disclosure must differ")

            mat.setFailureDiagnosticsIncludedForTesting(true)
            XCTAssertEqual(mat.failureDisclosureTextForTesting, withDiag, "F-14 (\(lang)): checked failure disclosure")
            XCTAssertEqual(mat.reportFailureAccessibilityHelpForTesting, withDiag)

            mat.setFailureDiagnosticsIncludedForTesting(false)
            XCTAssertEqual(mat.failureDisclosureTextForTesting, withoutDiag, "F-14 (\(lang)): unchecked failure disclosure")
            XCTAssertEqual(mat.reportFailureAccessibilityHelpForTesting, withoutDiag)

            mat.setSpillFailureDiagnosticsIncludedForTesting(true)
            XCTAssertEqual(mat.spillRecoveryDisclosureTextForTesting, withDiag)
            XCTAssertEqual(mat.reportSpillFailureAccessibilityHelpForTesting, withDiag)

            mat.setSpillFailureDiagnosticsIncludedForTesting(false)
            XCTAssertEqual(mat.spillRecoveryDisclosureTextForTesting, withoutDiag)
            XCTAssertEqual(mat.reportSpillFailureAccessibilityHelpForTesting, withoutDiag)
        }
    }

    // MARK: - F-15 (P3): Saving a damaged text snapshot preserves corruption warning and reports incomplete-copy salvage

    @MainActor
    func testF15_SavingDamagedSnapshotReportsIncompleteCopyAndPreservesCorruptionWarningDistinctFromTextOnlyExport() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f15-spill", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        // 1. Damaged general report (NO reproduction materials!)
        let damagedRowID = UUID()
        let originID1 = UUID()
        let expectedBytes = Data("Incident: \(originID1.uuidString)\nFull report body\n".utf8)
        let truncatedBytes = Data("Incident: \(originID1.uuidString)\nFull".utf8)
        let damagedFile = spillDir.appendingPathComponent("failed-save-\(damagedRowID.uuidString)-g1.md")
        try truncatedBytes.write(to: damagedFile)

        // 2. Intact report-only row (needsMaterialReassembly = true, materialReadFailed = true)
        let textOnlyRowID = UUID()
        let originID2 = UUID()
        let intactBytes = Data("Incident: \(originID2.uuidString)\nIntact report text\n".utf8)
        let intactFile = spillDir.appendingPathComponent("failed-save-\(textOnlyRowID.uuidString)-g1.md")
        try intactBytes.write(to: intactFile)

        let indexObj: [String: Any] = [
            "version": 1,
            "entries": [
                [
                    "id": damagedRowID.uuidString,
                    "originIncidentID": originID1.uuidString,
                    "originNotesRevision": 1,
                    "originDiagnosticsRevision": 1,
                    "originDiagnosticsContentRevision": 0,
                    "originSaveRequestID": 1,
                    "snapshotDigestSHA256": FeedbackAttachmentClient.digest(expectedBytes),
                    "snapshotByteSize": expectedBytes.count,
                    "spilledFilename": damagedFile.lastPathComponent,
                    "storageGeneration": 1,
                    "metadataRevision": 0,
                    "defaultFilename": "FluxMarkdown-report.md",
                    "isArchivedOldestDraft": false,
                    "needsMaterialReassembly": false,
                    "unverifiableMaterialBaseline": false,
                    "materialsDriftDetected": false,
                    "materialReadFailed": false,
                    "snapshotCorrupted": false,
                    "includeFailureDiagnostics": true,
                    "isOverflow": false
                ],
                [
                    "id": textOnlyRowID.uuidString,
                    "originIncidentID": originID2.uuidString,
                    "originNotesRevision": 1,
                    "originDiagnosticsRevision": 1,
                    "originDiagnosticsContentRevision": 0,
                    "originSaveRequestID": 1,
                    "snapshotDigestSHA256": FeedbackAttachmentClient.digest(intactBytes),
                    "snapshotByteSize": intactBytes.count,
                    "spilledFilename": intactFile.lastPathComponent,
                    "storageGeneration": 1,
                    "metadataRevision": 0,
                    "defaultFilename": "FluxMarkdown-report.md",
                    "isArchivedOldestDraft": true,
                    "needsMaterialReassembly": true,
                    "unverifiableMaterialBaseline": false,
                    "materialsDriftDetected": false,
                    "materialReadFailed": true,
                    "snapshotCorrupted": false,
                    "includeFailureDiagnostics": true,
                    "isOverflow": false
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: indexObj).write(to: spillDir.appendingPathComponent("failed-saves-index.json"))

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        store.reconcilePersistedFailedSavesOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil { scanDone })

        // Save Incomplete Copy on damaged row -> MUST keep corruption warning on row and report incomplete-copy salvage!
        let salvageDest = isolation.rootDirectory.appendingPathComponent("f15-salvage.md")
        var salvageDone = false
        var salvageOK = false
        store.retrySaveFailedReportSnapshot(damagedRowID, to: salvageDest, allowCorruptedSalvage: true, completion: { ok in
            salvageOK = ok
            salvageDone = true
        })
        XCTAssertTrue(waitUntil { salvageDone })
        XCTAssertTrue(salvageOK)
        XCTAssertEqual(try Data(contentsOf: salvageDest), truncatedBytes)
        let damagedRowAfter = try XCTUnwrap(store.failedReportSaves.first(where: { $0.id == damagedRowID }))
        XCTAssertEqual(damagedRowAfter.lastRetryErrorKey, GeneralFeedbackDraftStore.corruptedSnapshotWarningKey,
                       "F-15: Saving incomplete copy must preserve damaged-source warning on row")
        XCTAssertEqual(store.statusKey, "Saved an incomplete copy of the damaged report. The damaged snapshot was kept for reference.")
        XCTAssertFalse(store.statusKey?.contains("without reproduction materials") ?? false)

        // Save Report Only on intact text-only row -> still reports intentional text-only save!
        let textOnlyDest = isolation.rootDirectory.appendingPathComponent("f15-text-only.md")
        var textOnlyDone = false
        var textOnlyOK = false
        store.retrySaveFailedReportSnapshot(textOnlyRowID, to: textOnlyDest, reportOnly: true, completion: { ok in
            textOnlyOK = ok
            textOnlyDone = true
        })
        XCTAssertTrue(waitUntil { textOnlyDone })
        XCTAssertTrue(textOnlyOK)
        let textOnlyRowAfter = try XCTUnwrap(store.failedReportSaves.first(where: { $0.id == textOnlyRowID }))
        XCTAssertEqual(textOnlyRowAfter.lastRetryErrorKey, "Saved the report text without reproduction materials. The unresolved draft was kept so you can retry full recovery later.")
    }
}
