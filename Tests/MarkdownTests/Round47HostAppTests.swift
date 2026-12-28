import AppKit
import Foundation
import Sparkle
import WebKit
import XCTest

final class Round47HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r47-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        resetAllHostHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllHostHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllHostHooks() {
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.shared.reset()
            GeneralFeedbackDraftStore.shared.resetRecoveryPersistenceForTesting()
            GeneralFeedbackDraftStore.shared.openMaterialsWindowHandlerForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.recoveredDraftReadTimeoutForTesting = nil
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeSpillState(
        sampleText: String,
        notes: String,
        includeDiagnostics: Bool = true,
        diagnosticsEditRevision: UInt64 = 1,
        diagnosticsContentRevision: UInt64 = 1,
        explicitDiagnosticsChoice: Bool = false,
        userEditedDiagnostics: Bool = false,
        customDiagnostics: String? = nil,
        textEditRevision: UInt64 = 1,
        notesCopiedFromParent: Bool = false,
        stateVersion: UUID = UUID()
    ) -> FeedbackMaterialWindow.PreservedMaterialState {
        let snapID = UUID()
        return FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: stateVersion,
            activeSnapshotID: snapID,
            liveParentOwnerSnapshotID: snapID,
            sampleSlot: .init(
                text: sampleText,
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "sample.md",
                resources: []
            ),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: includeDiagnostics,
            diagnosticsEditRevision: diagnosticsEditRevision,
            diagnosticsContentRevision: diagnosticsContentRevision,
            explicitDiagnosticsChoice: explicitDiagnosticsChoice,
            userEditedDiagnostics: userEditedDiagnostics,
            customDiagnostics: customDiagnostics,
            notes: notes,
            textEditRevision: textEditRevision,
            notesCopiedFromParent: notesCopiedFromParent
        )
    }

    // MARK: - F-01 (P1): Sparkle abort preserves post-handoff restoration marker while clearing pre-handoff/cancelled outcomes

    func testF01_SparkleAbortPreservesRestorationMarkerAfterInstallHandoffAndClearsPreHandoffOrCancel() throws {
        let defaults = isolation.defaults
        let diagnostics = UpdateDiagnostics(defaults: defaults)
        let manager = UpdateRestorationManager(store: defaults)
        let openDoc = isolation.rootDirectory.appendingPathComponent("open-doc.md")
        try "# Active Document\n".write(to: openDoc, atomically: true, encoding: .utf8)

        let delegate = UpdateDelegate(
            diagnostics: diagnostics,
            restorationManager: manager,
            activeDocumentURLProvider: { openDoc }
        )
        let updater = SPUUpdater(
            hostBundle: .main,
            applicationBundle: .main,
            userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: nil),
            delegate: delegate
        )

        // 1) Post-handoff install/relaunch abort MUST preserve pendingUpdate so the next launch can restore `openDoc`.
        delegate.handleInstallHandoff()
        XCTAssertTrue(delegate.hasReachedInstallHandoff)
        XCTAssertTrue(defaults.bool(forKey: "pendingUpdate"))
        XCTAssertEqual(defaults.string(forKey: "lastOpenedFilePath"), openDoc.path)

        delegate.updater(updater, didAbortWithError: NSError(domain: "SUSparkleErrorDomain", code: 4005))
        XCTAssertTrue(defaults.bool(forKey: "pendingUpdate"), "F-01: Install-stage abort after handoff must preserve pending restoration marker")
        XCTAssertEqual(defaults.string(forKey: "lastOpenedFilePath"), openDoc.path)

        // 2) Explicit user cancellation (4007) MUST clear pendingUpdate even after handoff.
        delegate.updater(updater, didAbortWithError: NSError(domain: "SUSparkleErrorDomain", code: 4007))
        XCTAssertFalse(defaults.bool(forKey: "pendingUpdate"), "F-01: Explicit cancellation must clear pending restoration marker")
        XCTAssertFalse(delegate.hasReachedInstallHandoff)

        // 3) Pre-handoff failure (e.g. download/extract error before willInstallUpdate) MUST clear any stale pendingUpdate.
        manager.saveLastOpenedFile(url: openDoc)
        manager.markUpdatePending()
        XCTAssertFalse(delegate.hasReachedInstallHandoff)
        delegate.updater(updater, didAbortWithError: NSError(domain: "SUSparkleErrorDomain", code: 2001))
        XCTAssertFalse(defaults.bool(forKey: "pendingUpdate"), "F-01: Pre-handoff download/extraction failure must clear pending restoration marker")
    }

    // MARK: - F-02 (P2): One readable recovery file plus a damaged sibling surfaces explicit partial-recovery warning

    @MainActor
    func testF02_SingleReadableRecoveryPlusDamagedSiblingSurfacesPartialRecoveryWarning() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f02-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let readableState = makeSpillState(
            sampleText: "# Readable sample",
            notes: "Recovered readable notes",
            textEditRevision: 4
        )
        let goodURL = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        let badURL = spillDir.appendingPathComponent("\(incidentID.uuidString).new-draft.json")
        try JSONEncoder().encode(readableState).write(to: goodURL)
        try Data("{corrupted json".utf8).write(to: badURL)

        // 1) Low-level read result must preserve `hasDamagedSibling: true` on `.loaded`.
        var rawResult: FeedbackMaterialWindow.RecoveredDraftReadResult?
        FeedbackMaterialWindow.readRecoveredDraftStateResultAsync(for: incidentID) { rawResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { rawResult != nil })
        if case .loaded(let state, let hasDamagedSibling) = rawResult {
            XCTAssertEqual(state.notes, "Recovered readable notes")
            XCTAssertTrue(hasDamagedSibling, "F-02: Single readable spill beside damaged sibling must carry hasDamagedSibling == true")
        } else {
            XCTFail("F-02: Expected .loaded(..., hasDamagedSibling: true), got \(String(describing: rawResult))")
        }

        // 2) Closed-editor restoration via GeneralFeedbackDraftStore must hydrate readable notes
        //    WITHOUT claiming "Previous draft restored." and must retain explicit partial-recovery state.
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil(timeout: 3.0) { scanDone && store.recoveredUnsentDrafts.contains(where: { $0.incidentID == incidentID }) })

        let restored = store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: false)
        XCTAssertTrue(restored)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !store.isLoadingActiveRecoveredDraft })

        XCTAssertEqual(store.notes, "Recovered readable notes", "F-02: Readable notes should still hydrate")
        XCTAssertNotEqual(store.statusKey, "Previous draft restored.", "F-02: Must never report a clean restore while a damaged sibling exists")
        let conflict = try XCTUnwrap(store.activeRecoveredDraftConflict, "F-02: Partial-recovery conflict state must stay active")
        XCTAssertEqual(conflict.versionCount, 1)
        XCTAssertTrue(conflict.hasDamagedSibling)
        XCTAssertTrue(store.isActiveReportIncompleteFromRecovery)
        XCTAssertTrue(FileManager.default.fileExists(atPath: badURL.path), "F-02: Damaged sibling must remain untouched on disk")

        // 3) Once damaged sibling is removed and user retries, clean restore succeeds!
        try FileManager.default.removeItem(at: badURL)
        var retrySucceeded: Bool?
        store.retryLoadingRecoveredDraft(for: incidentID) { retrySucceeded = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { retrySucceeded != nil })
        XCTAssertEqual(retrySucceeded, true)
        XCTAssertNil(store.activeRecoveredDraftConflict)
        XCTAssertFalse(store.isActiveReportIncompleteFromRecovery)
    }

    // MARK: - F-03 (P2): Saturated canonical lookup pool queues bounded retry and late-binds current render once a worker frees

    @MainActor
    func testF03_SaturatedCanonicalLookupQueuesRetryAndLateBindsCurrentRenderOnceWorkerFrees() throws {
        let tsv1 = isolation.rootDirectory.appendingPathComponent("f03-one.tsv")
        let tsv2 = isolation.rootDirectory.appendingPathComponent("f03-two.tsv")
        let tsv3 = isolation.rootDirectory.appendingPathComponent("f03-three.tsv")
        try "a\tb\n1\t2\n".write(to: tsv1, atomically: true, encoding: .utf8)
        try "a\tb\n3\t4\n".write(to: tsv2, atomically: true, encoding: .utf8)
        try "a\tb\n5\t6\n".write(to: tsv3, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.tsvCanonicalGraceSecondsForTesting = 0.02

        let lock = NSLock()
        var startedPaths: [String] = []
        let releaseFirstTwo = DispatchSemaphore(value: 0)
        defer {
            releaseFirstTwo.signal()
            releaseFirstTwo.signal()
        }
        coord.canonicalPathResolverForTesting = { url in
            let p = url.standardizedFileURL.path
            lock.lock()
            startedPaths.append(p)
            lock.unlock()
            if p == tsv1.standardizedFileURL.path || p == tsv2.standardizedFileURL.path {
                _ = releaseFirstTwo.wait(timeout: .now() + 5.0)
            }
            return p
        }

        var renderCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            renderCount += 1
            cb(.success(["status": "completed"]))
        }
        var boundDocIDs: [String] = []
        coord.bindReadingIdentityEvaluatorForTesting = { docID, _, _ in
            boundDocIDs.append(docID)
        }
        coord.simulateRendererReadyForTesting()

        // Saturate both canonical lookup workers with tsv1 and tsv2, then immediately switch to tsv3.
        for (idx, url) in [tsv1, tsv2, tsv3].enumerated() {
            coord.render(
                webView: webView, content: "a\tb\n\(idx)\t9\n", fileURL: url,
                viewMode: .preview, appearanceMode: .light, baseFontSize: 16,
                enableMermaid: false, enableKatex: false, enableEmoji: false, enableTypst: false,
                codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
                showLineNumbers: false, showCopyButtons: false
            )
            XCTAssertTrue(waitUntil(timeout: 2.0) { renderCount == idx + 1 })
        }

        // While tsv1 & tsv2 still hold both canonical workers, tsv3 must NOT spawn a 3rd blocked worker!
        XCTAssertEqual(coord.activeCanonicalLookupWorkerCountForTesting, 2)
        lock.lock()
        let beforeRelease = startedPaths
        lock.unlock()
        XCTAssertFalse(beforeRelease.contains(tsv3.standardizedFileURL.path), "F-03: Pool limit (2) must stay respected while saturated")

        // Release both old workers -> queued tsv3 lookup MUST automatically run and bind current render!
        releaseFirstTwo.signal()
        releaseFirstTwo.signal()
        let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: tsv3.standardizedFileURL.path)
        XCTAssertTrue(
            waitUntil(timeout: 3.0) { boundDocIDs.contains(expectedDocID) },
            "F-03: Queued canonical lookup for current render must run and bind once a worker releases (boundDocIDs=\(boundDocIDs))"
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { coord.activeCanonicalLookupWorkerCountForTesting == 0 })
    }

    // MARK: - F-04 (P2): Recovery deduplication preserves distinct provenance and revision states with identical visible bytes

    @MainActor
    func testF04_RecoveryDeduplicationPreservesDistinctProvenanceAndRevisionStatesWithIdenticalBytes() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f04-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        // Same visible bytes (`sampleText`, `notes`, `includeDiagnostics: true`, `customDiagnostics: nil`),
        // but State A is auto-copied notes with implicit diagnostics rev 1 while State B is independent notes
        // with explicit diagnostics choice rev 5!
        let stateA = makeSpillState(
            sampleText: "# Same body",
            notes: "Identical notes text",
            includeDiagnostics: true,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 1,
            explicitDiagnosticsChoice: false,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            textEditRevision: 1,
            notesCopiedFromParent: true
        )
        let stateB = makeSpillState(
            sampleText: "# Same body",
            notes: "Identical notes text",
            includeDiagnostics: true,
            diagnosticsEditRevision: 5,
            diagnosticsContentRevision: 1,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            textEditRevision: 4,
            notesCopiedFromParent: false
        )

        XCTAssertFalse(
            stateA.asConflictSnapshot().matchesRecoveryIdentity(of: stateB.asConflictSnapshot()),
            "F-04: Snapshots differing in provenance or revisions must not match"
        )
        XCTAssertFalse(
            stateA.matchesRecoveryIdentityAndParentOwner(of: stateB),
            "F-04: PreservedMaterialState with differing provenance or revisions must not collapse"
        )

        // Exact behavioral clone (different UUIDs only) STILL matches as a true duplicate!
        let stateBClone = makeSpillState(
            sampleText: "# Same body",
            notes: "Identical notes text",
            includeDiagnostics: true,
            diagnosticsEditRevision: 5,
            diagnosticsContentRevision: 1,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            textEditRevision: 4,
            notesCopiedFromParent: false
        )
        XCTAssertTrue(stateB.matchesRecoveryIdentityAndParentOwner(of: stateBClone))

        // On-disk reader must treat State A and State B as 2 distinct candidates (NOT collapse them into 1!).
        let urlA = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        let urlB = spillDir.appendingPathComponent("\(incidentID.uuidString).new-draft.json")
        try JSONEncoder().encode(stateA).write(to: urlA)
        try JSONEncoder().encode(stateB).write(to: urlB)

        var readRes: FeedbackMaterialWindow.RecoveredDraftReadResult?
        FeedbackMaterialWindow.readRecoveredDraftStateResultAsync(for: incidentID) { readRes = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { readRes != nil })
        if case .multipleCandidates(let count, let hasDamagedSibling) = readRes {
            XCTAssertEqual(count, 2, "F-04: Both provenance-distinct states must remain distinct recovery candidates")
            XCTAssertFalse(hasDamagedSibling)
        } else {
            XCTFail("F-04: Expected .multipleCandidates(count: 2, hasDamagedSibling: false), got \(String(describing: readRes))")
        }
    }
}
