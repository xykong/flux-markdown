import AppKit
import Foundation
import WebKit
import XCTest

private final class Round61HostMockURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (status: Int, headers: [String: String], body: Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
        guard let fn else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse))
            return
        }
        let res = fn(request)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.github.com")!,
            statusCode: res.status,
            httpVersion: "HTTP/1.1",
            headerFields: res.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: res.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round61HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r61-host-app")
        RecentDocumentOpenSequencer.shared.resetForTesting()
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.spillFileWriterForTesting = nil
            FeedbackMaterialWindow.discardTransactionWriterForTesting = nil
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        }
        Round61HostMockURLProtocol.lock.lock()
        Round61HostMockURLProtocol.handler = nil
        Round61HostMockURLProtocol.lock.unlock()
        ReadingJourneyStore.sharedOverrideForTesting = nil
        RecentDocumentOpenSequencer.shared.resetForTesting()
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsLocalStateFlushOverrideForTesting = nil
        AppDelegate.terminationLocalStateFlusherForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationReplyHandlerForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        super.tearDown()
    }

    private func makeIsolatedDefaults(_ tag: String) throws -> UserDefaults {
        let suite = "Round61Host.\(tag).\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            throw TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable(suite)
        }
        isolatedDefaultSuites.append(suite)
        return d
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round61HostMockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - H-F01 (P1): Closed multi-version parent sync routes edits to liveParentOwnerSnapshotID without overwriting active alternate B

    @MainActor
    func testH61_01_FailedDiscardWithAlternateActiveRoutesParentEditsToOwnerWithoutOverwritingActiveB() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let spillDir = rootDir.appendingPathComponent("h61-01-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore()
        let incidentID = store.trackingIncident.id
        store.notes = "Notes-A-initial"
        store.diagnostics = "Diag-A-initial"
        let idA = UUID()
        let idB = UUID()

        let altA = FeedbackMaterialWindow.RetainedConflictSnapshot(
            id: idA,
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(
                text: "# Sample A",
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "a.md",
                resources: []
            ),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: store.diagnosticsEditRevision,
            diagnosticsContentRevision: store.diagnosticsContentRevision,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "Diag-A-initial",
            notes: "Notes-A-initial",
            textEditRevision: store.notesEditRevision,
            notesCopiedFromParent: true
        )
        let activeBState = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: idB,
            liveParentOwnerSnapshotID: idA,
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(
                text: "# Sample B",
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "b.md",
                resources: []
            ),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 1,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "Diag-B-independent",
            notes: "Notes-B-independent",
            textEditRevision: 1,
            notesCopiedFromParent: false,
            alternateSnapshot: altA
        )
        // Persist a spill file and open the materials window with B active and A as parent owner.
        let spillURL = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        try JSONEncoder().encode(activeBState).write(to: spillURL, options: .atomic)
        FeedbackMaterialWindow.seedClosedPreservedStateForTesting(activeBState, for: incidentID)
        FeedbackMaterialWindow.markIncidentHasSpillForTesting(incidentID)

        // Inject a disk-full discard transaction failure and run coordinated Discard Draft.
        FeedbackMaterialWindow.discardTransactionWriterForTesting = { _, _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        var discardFailedError: Error?
        store.onDiscardMaterialsFailedForTesting = { discardFailedError = $0 }
        var discardResult: Bool?
        store.discardCurrentDraft(followUp: nil) { ok in
            discardResult = ok
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { discardResult == false })
        XCTAssertNotNil(discardFailedError, "Injected ENOSPC must fail discard cleanly")
        XCTAssertTrue(FeedbackMaterialWindow.hasClosedPreservedState(for: incidentID))

        // Edit parent A's notes, custom diagnostics, AND toggle global diagnostics off while closed!
        store.notes = "Notes-A-edited-after-failed-discard"
        store.diagnostics = "Diag-A-edited-after-failed-discard"
        store.includeDiagnostics = false

        let closedAfterEdit = try XCTUnwrap(FeedbackMaterialWindow.closedPreservedStateForTesting(for: incidentID))
        XCTAssertEqual(closedAfterEdit.activeSnapshotID, idB)
        XCTAssertEqual(closedAfterEdit.liveParentOwnerSnapshotID, idA)
        XCTAssertEqual(closedAfterEdit.sampleSlot.text, "# Sample B")
        XCTAssertEqual(closedAfterEdit.notes, "Notes-B-independent",
                       "H-F01: Parent A edit while closed must NEVER overwrite active alternate B's notes")
        XCTAssertEqual(closedAfterEdit.customDiagnostics, "Diag-B-independent",
                       "H-F01: Parent A edit while closed must NEVER overwrite active alternate B's custom diagnostics")
        XCTAssertFalse(closedAfterEdit.includeDiagnostics,
                       "Global explicit diagnostics opt-out must still propagate across versions")
        let updatedAltA = try XCTUnwrap(closedAfterEdit.allAlternates.first(where: { $0.id == idA }))
        XCTAssertEqual(updatedAltA.sampleSlot.text, "# Sample A")
        XCTAssertEqual(updatedAltA.notes, "Notes-A-edited-after-failed-discard")
        XCTAssertEqual(updatedAltA.customDiagnostics, "Diag-A-edited-after-failed-discard")
        XCTAssertFalse(updatedAltA.includeDiagnostics)

        // Reopen materials window from preserved state, verify B is intact, switch to A and back to B!
        let reopened = FeedbackMaterialWindow(store.makeMaterialDraft())
        reopened.window?.isReleasedWhenClosed = false
        defer {
            reopened.window?.close()
            FeedbackMaterialWindow.clearRetainedForTesting(incidentID: incidentID)
        }
        XCTAssertEqual(reopened.activeSnapshotIDForTesting, idB)
        XCTAssertEqual(reopened.liveParentOwnerSnapshotIDForTesting, idA)
        XCTAssertEqual(reopened.sampleTextForTesting, "# Sample B")
        XCTAssertEqual(reopened.draftNotesForTesting, "Notes-B-independent")
        XCTAssertEqual(reopened.draftCustomDiagnosticsForTesting, "Diag-B-independent")
        XCTAssertFalse(reopened.includeDiagnosticsStateForTesting)

        reopened.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(reopened.activeSnapshotIDForTesting, idA)
        XCTAssertEqual(reopened.liveParentOwnerSnapshotIDForTesting, idA)
        XCTAssertEqual(reopened.sampleTextForTesting, "# Sample A")
        XCTAssertEqual(reopened.draftNotesForTesting, "Notes-A-edited-after-failed-discard")
        XCTAssertEqual(reopened.draftCustomDiagnosticsForTesting, "Diag-A-edited-after-failed-discard")

        reopened.switchToAlternateSnapshotForTesting()
        XCTAssertEqual(reopened.activeSnapshotIDForTesting, idB)
        XCTAssertEqual(reopened.liveParentOwnerSnapshotIDForTesting, idA)
        XCTAssertEqual(reopened.sampleTextForTesting, "# Sample B")
        XCTAssertEqual(reopened.draftNotesForTesting, "Notes-B-independent")
        XCTAssertEqual(reopened.draftCustomDiagnosticsForTesting, "Diag-B-independent")
    }

    // MARK: - H-F02 (P2): Switching Preview -> Source during delayed startup hydration preserves saved reading position

    @MainActor
    func testH61_02_SwitchToSourceDuringDelayedStartupHydrationPreservesSavedPositionAndAllowsUserScroll() throws {
        let defaults = try makeIsolatedDefaults("h61-02")
        let docPath = "/tmp/h61-02-source-switch.md"
        let docURL = URL(fileURLWithPath: docPath)
        let savedSnap = ReadingSnapshot(
            id: "line-500",
            hash: "h500",
            index: 500,
            top: 0,
            scrollY: 1800,
            zoom: 1.5,
            sourceLine: 500,
            mode: .preview,
            kind: .block
        )
        struct SeedEntry: Codable { var path: String; var state: ReadingSnapshot }
        let seeded = try JSONEncoder().encode([SeedEntry(path: docPath, state: savedSnap)])

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }

        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 0.04
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 1.0) { !store.isInitialLoadPendingForTesting })
        XCTAssertTrue(store.isAwaitingInitialDiskHydration)
        ReadingJourneyStore.sharedOverrideForTesting = store

        let coord = MarkdownWebView.Coordinator()
        let webView = NativeMagnifyingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let previewGen = coord.configureColdOpenReadingStateForTesting(
            webView: webView,
            fileURL: docURL,
            canonicalPath: docPath,
            appliedSnapshot: false
        )
        var restoredSnapshots: [ReadingSnapshot] = []
        coord.lateReadingRestoreAppliedForTesting = { restoredSnapshots.append($0) }
        let docID = ReadingJourneyStore.documentID(canonicalPath: docPath)

        // Preview commits and sends automatic top save while disk hydration is still blocked.
        let previewAutoBody: [String: Any] = [
            "action": "save",
            "generation": previewGen,
            "documentId": docID,
            "automatic": true,
            "state": ["id": "top", "hash": "t0", "index": 0, "top": 0.0, "scrollY": 0.0, "zoom": 1.0, "sourceLine": 1, "mode": "preview"]
        ]
        XCTAssertTrue(coord.routeReadingJourneyBody(previewAutoBody, webView: webView))

        // User toggles Preview -> Source before hydration finishes; Source render restores top anchor
        // and emits automatic save(s) (with `automatic: true` per Wave 1 fix).
        let sourceGen = coord.configureColdOpenReadingStateForTesting(
            webView: webView,
            fileURL: docURL,
            canonicalPath: docPath,
            appliedSnapshot: false
        )
        let sourceAutoBody: [String: Any] = [
            "action": "save",
            "generation": sourceGen,
            "documentId": docID,
            "automatic": true,
            "state": ["id": "src-1", "hash": "s1", "index": 0, "top": 0.0, "scrollY": 0.0, "zoom": 1.0, "sourceLine": 1, "mode": "source"]
        ]
        XCTAssertTrue(coord.routeReadingJourneyBody(sourceAutoBody, webView: webView))

        // Release disk loader: saved line 500 @ 1.5x MUST survive and restore!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isAwaitingInitialDiskHydration && restoredSnapshots.count == 1 })
        XCTAssertEqual(restoredSnapshots.first?.sourceLine, 500)
        XCTAssertEqual(restoredSnapshots.first?.scrollY, 1800)
        XCTAssertEqual(restoredSnapshots.first?.zoom, 1.5)
        XCTAssertEqual(store.state(canonicalPath: docPath)?.sourceLine, 500)
        XCTAssertEqual(store.state(canonicalPath: docPath)?.zoom, 1.5)

        // Control: a genuine user scroll (no `automatic: true`) during delayed load MUST win!
        let defaults2 = try makeIsolatedDefaults("h61-02-ctrl")
        let entered2 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        defer { release2.signal() }
        let store2 = ReadingJourneyStore(
            defaults: defaults2,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                entered2.signal()
                _ = release2.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 0.04
        )
        XCTAssertEqual(entered2.wait(timeout: .now() + 2.0), .success)
        ReadingJourneyStore.sharedOverrideForTesting = store2
        let coord2 = MarkdownWebView.Coordinator()
        let gen2 = coord2.configureColdOpenReadingStateForTesting(
            webView: webView,
            fileURL: docURL,
            canonicalPath: docPath,
            appliedSnapshot: false
        )
        var ctrlRestored: [ReadingSnapshot] = []
        coord2.lateReadingRestoreAppliedForTesting = { ctrlRestored.append($0) }
        let userScrollBody: [String: Any] = [
            "action": "save",
            "generation": gen2,
            "documentId": docID,
            "state": ["id": "line-900", "hash": "h900", "index": 900, "top": 4.0, "scrollY": 3200.0, "zoom": 1.25, "sourceLine": 900, "mode": "source"]
        ]
        XCTAssertTrue(coord2.routeReadingJourneyBody(userScrollBody, webView: webView))
        release2.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store2.isAwaitingInitialDiskHydration && !store2.hasPendingPersistence })
        XCTAssertTrue(ctrlRestored.isEmpty, "Real user scroll must supersede delayed disk restore")
        let nextLaunchStore = ReadingJourneyStore(defaults: defaults2, deferInitialLoad: false)
        XCTAssertEqual(nextLaunchStore.state(canonicalPath: docPath)?.sourceLine, 900)
        XCTAssertEqual(nextLaunchStore.state(canonicalPath: docPath)?.scrollY, 3200)
        XCTAssertEqual(nextLaunchStore.state(canonicalPath: docPath)?.zoom, 1.25)
    }

    // MARK: - H-F03 (P2): Late reading history does not undo a post-commit explicit jump while sibling window still restores

    @MainActor
    func testH61_03_LateReadingHistoryDoesNotUndoPostCommitExplicitJumpWhileOtherWindowRestores() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("h61-03-jump.md")
        try "# Heading\n\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let canonPath = ReadingJourneyStore.path(docURL)
        let oldSnap = ReadingSnapshot(id: "old-sec", hash: "o1", index: 12, top: 10, scrollY: 640, zoom: 1.2)
        struct SeedEntry: Codable { var path: String; var state: ReadingSnapshot }
        let seeded = try JSONEncoder().encode([SeedEntry(path: canonPath, state: oldSnap)])

        let defaults = try makeIsolatedDefaults("h61-03")
        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }
        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 0.04
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        ReadingJourneyStore.sharedOverrideForTesting = store

        // Window 1 receives a post-commit explicit line jump before hydration completes.
        let webView1 = NativeMagnifyingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let coord1 = MarkdownWebView.Coordinator()
        _ = coord1.configureColdOpenReadingStateForTesting(
            webView: webView1,
            fileURL: docURL,
            canonicalPath: canonPath,
            appliedSnapshot: false
        )
        var restored1: [ReadingSnapshot] = []
        coord1.lateReadingRestoreAppliedForTesting = { restored1.append($0) }
        var jumpCompleted = false
        coord1.positionNavigatorForTesting = { _, cb in
            jumpCompleted = true
            cb(.success(true))
        }

        // Window 2 shows the same canonical file with NO explicit jump claimed.
        let webView2 = NativeMagnifyingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let coord2 = MarkdownWebView.Coordinator()
        _ = coord2.configureColdOpenReadingStateForTesting(
            webView: webView2,
            fileURL: docURL,
            canonicalPath: canonPath,
            appliedSnapshot: false
        )
        var restored2: [ReadingSnapshot] = []
        coord2.lateReadingRestoreAppliedForTesting = { restored2.append($0) }

        // Dispatch post-commit line jump targeting the open document (claimed by Window 1).
        DocumentPositionStore.shared.set(.line(88), for: docURL, canonicalPath: canonPath)
        XCTAssertTrue(coord1.applyPendingPosition(in: webView1, for: docURL, canonicalPath: canonPath))
        XCTAssertTrue(jumpCompleted)
        XCTAssertFalse(coord2.applyPendingPosition(in: webView2, for: docURL, canonicalPath: canonPath))

        // Finish delayed reading-history load BEFORE any 200ms JS scroll debounce fires!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isAwaitingInitialDiskHydration && restored2.count == 1 })
        _ = waitUntil(timeout: 0.1) { false }

        XCTAssertTrue(restored1.isEmpty,
                      "H-F03: Late reading history must NEVER overwrite an explicit post-commit position jump")
        XCTAssertEqual(restored2.first?.scrollY, 640,
                       "H-F03: Uninvolved sibling window must remain eligible for its own cold-open restore")
    }

    // MARK: - H-F04 (P2): Quit waits for accepted ReadingJourneyStore writes (both completion and timeout)

    @MainActor
    func testH61_04_QuitWaitsForQueuedReadingJourneyWriteAndPersistsSnapshotBeforeTermination() throws {
        let defaults = try makeIsolatedDefaults("h61-04")
        let docPath = "/tmp/h61-04-quit.md"
        let docURL = URL(fileURLWithPath: docPath)

        let writerEntered = DispatchSemaphore(value: 0)
        let writerRelease = DispatchSemaphore(value: 0)
        defer { writerRelease.signal() }

        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: { nil },
            persistenceWriterForTesting: { data in
                writerEntered.signal()
                _ = writerRelease.wait(timeout: .now() + 3.0)
                defaults.set(data, forKey: "readingSnapshots.v1")
            }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isAwaitingInitialDiskHydration })
        XCTAssertFalse(store.hasPendingPersistence)
        ReadingJourneyStore.sharedOverrideForTesting = store

        // Accept a user scroll/zoom save whose writer blocks on `writerRelease`.
        let snap = ReadingSnapshot(id: "sec-7", hash: "h7", index: 7, top: 15, scrollY: 1420, zoom: 1.4, sourceLine: 210)
        store.save(snap, for: docURL, canonicalPath: docPath)
        XCTAssertEqual(writerEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(store.hasPendingPersistence, "H-F04: Queued ReadingJourney write must report pending persistence")

        // Invoke AppDelegate termination with all other local stores idle!
        let delegate = AppDelegate()
        var replyAllowed: Bool?
        AppDelegate.terminationFlushTimeoutForTesting = 2.0
        AppDelegate.terminationReplyHandlerForTesting = { allow in
            replyAllowed = allow
        }
        let decision = delegate.applicationShouldTerminate(NSApp)
        XCTAssertEqual(decision, .terminateLater,
                       "H-F04: Quit must defer termination while a ReadingJourneyStore write is still queued")
        _ = waitUntil(timeout: 0.08) { false }
        XCTAssertNil(replyAllowed, "Termination must NOT complete while ReadingJourneyStore write is still blocked")

        // Release blocked writer -> quit succeeds and a fresh store decodes the exact saved snapshot!
        writerRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { replyAllowed == true })
        XCTAssertFalse(store.hasPendingPersistence)

        let freshStore = ReadingJourneyStore(defaults: defaults, deferInitialLoad: false)
        let decoded = try XCTUnwrap(freshStore.state(canonicalPath: docPath))
        XCTAssertEqual(decoded.scrollY, 1420)
        XCTAssertEqual(decoded.zoom, 1.4)
        XCTAssertEqual(decoded.sourceLine, 210)

        // Timeout path: blocked writer past short timeout triggers termination failure decider!
        let defaultsTimeout = try makeIsolatedDefaults("h61-04-timeout")
        let enteredT = DispatchSemaphore(value: 0)
        let releaseT = DispatchSemaphore(value: 0)
        defer { releaseT.signal() }
        let slowStore = ReadingJourneyStore(
            defaults: defaultsTimeout,
            deferInitialLoad: true,
            initialLoaderForTesting: { nil },
            persistenceWriterForTesting: { data in
                enteredT.signal()
                _ = releaseT.wait(timeout: .now() + 3.0)
                defaultsTimeout.set(data, forKey: "readingSnapshots.v1")
            }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { !slowStore.isAwaitingInitialDiskHydration })
        ReadingJourneyStore.sharedOverrideForTesting = slowStore
        slowStore.save(snap, for: docURL, canonicalPath: docPath)
        XCTAssertEqual(enteredT.wait(timeout: .now() + 2.0), .success)

        var timeoutDeciderSawFailure = false
        var timeoutReplyAllowed: Bool?
        AppDelegate.terminationFlushTimeoutForTesting = 0.06
        AppDelegate.terminationFailureDeciderFullForTesting = { prefRes, _, _ in
            timeoutDeciderSawFailure = !prefRes.preferencesSaved
            return false
        }
        AppDelegate.terminationReplyHandlerForTesting = { allow in
            timeoutReplyAllowed = allow
        }
        let timeoutDecision = AppDelegate().applicationShouldTerminate(NSApp)
        XCTAssertEqual(timeoutDecision, .terminateLater)
        XCTAssertTrue(waitUntil(timeout: 2.0) { timeoutDeciderSawFailure && timeoutReplyAllowed == false },
                      "H-F04: Timed-out ReadingJourney drain must surface through the termination timeout decision")
        releaseT.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !slowStore.hasPendingPersistence })
    }

    // MARK: - H-F05 (P2): Superseded controller-less hidden open does not suppress a later independent open

    @MainActor
    func testH61_05_SupersededControllerlessHiddenOpenDoesNotSuppressIndependentOpenWhileCancelledSceneStillIgnored() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urlA = rootDir.appendingPathComponent("h61-05-A.md")
        let urlB = rootDir.appendingPathComponent("h61-05-B.md")
        try "# A\n".write(to: urlA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: urlB, atomically: true, encoding: .utf8)

        let defaults = try makeIsolatedDefaults("h61-05")
        let history = RecentDocumentHistory(defaults: defaults, deferDefaultsIO: false)
        let sequencer = RecentDocumentOpenSequencer()

        // Part 1: Superseded `display: false` open returns a controller-less NSDocument (no window/scene created).
        let controllerlessDocA = NSDocument()
        XCTAssertTrue(controllerlessDocA.windowControllers.isEmpty)
        let docB = NSDocument()
        var closed: [NSDocument] = []
        var finishOpenA: ((NSDocument?, Bool, Error?) -> Void)?

        RecentDocumentCommands.openURL(
            urlA,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in finishOpenA = cb },
            presentDocument: { _, _ in },
            closeSupersededDocument: { doc in closed.append(doc) }
        )
        let bDone = expectation(description: "B wins")
        RecentDocumentCommands.openURL(
            urlB,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in cb(docB, false, nil) },
            presentDocument: { _, _ in },
            recordHistory: { u, r in
                history.record(u, replacing: r)
                bDone.fulfill()
            }
        )
        wait(for: [bDone], timeout: 2.0)

        finishOpenA?(controllerlessDocA, false, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { closed.contains(where: { $0 === controllerlessDocA }) })

        // Independent later open of A (e.g. via Welcome picker, no new Open Recent sequence) MUST record!
        XCTAssertTrue(sequencer.shouldRecordSceneAppearance(for: urlA),
                      "H-F05: Controller-less superseded hidden open must NOT suppress a later independent open of A")

        // Part 2: Genuine cancelled scene WITH a window controller STILL suppresses its cancelled window's onAppear,
        // while a different fresh window is allowed AND closing the cancelled window retires its marker!
        let cancelledDocA = NSDocument()
        let cancelledWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        cancelledWin.isReleasedWhenClosed = false
        let freshWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        freshWin.isReleasedWhenClosed = false
        defer {
            cancelledWin.close()
            freshWin.close()
        }
        cancelledDocA.addWindowController(NSWindowController(window: cancelledWin))
        var finishCancelledA: ((NSDocument?, Bool, Error?) -> Void)?
        RecentDocumentCommands.openURL(
            urlA,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in finishCancelledA = cb },
            presentDocument: { _, _ in },
            closeSupersededDocument: { doc in closed.append(doc) }
        )
        _ = sequencer.nextActivationSequence()
        finishCancelledA?(cancelledDocA, false, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { closed.contains(where: { $0 === cancelledDocA }) })

        XCTAssertTrue(sequencer.shouldRecordSceneAppearance(for: urlA, window: freshWin),
                      "H-F05: A brand-new independent window for A must NOT be suppressed by another cancelled window")
        XCTAssertFalse(sequencer.shouldRecordSceneAppearance(for: urlA, window: cancelledWin),
                       "H-F05: Genuine late onAppear from the cancelled scene's own window must still be suppressed")
    }

    // MARK: - H-F06 (P2): Same-file reload never relabels Open in Editor or Reload Preview PDF notices to Export Again

    @MainActor
    func testH61_06_SameFileReloadDoesNotRelabelEditorOrReloadPDFNoticesAsExportAgain() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("h61-06-pdf.md")
        try "# Doc\n".write(to: docURL, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = webView
        defer { hostWindow.close() }

        let coord = MarkdownWebView.Coordinator(appearancePreferences: try XCTUnwrap(isolation).preference)
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        var renderEvalCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            renderEvalCount += 1
            cb(.success(["status": "completed"]))
        }
        defer { coord.teardown(webView: webView) }

        func commitSameFileReload(_ markdown: String) {
            _ = coord.errorRegistry.rotateScopeForSameDocument()
            let beforeCount = renderEvalCount
            coord.render(
                webView: webView,
                content: markdown,
                fileURL: docURL,
                viewMode: .preview,
                appearanceMode: .light,
                baseFontSize: 16,
                enableMermaid: true,
                enableKatex: true,
                enableEmoji: true,
                enableTypst: true,
                codeHighlightTheme: "github",
                collapseBlockquotesByDefault: false,
                showLineNumbers: false,
                showCopyButtons: true,
                nativeToolbarWidth: 0
            )
            XCTAssertTrue(waitUntil(timeout: 3.0) { renderEvalCount > beforeCount })
            _ = waitUntil(timeout: 0.08) { false }
        }

        // Seed initial committed render on docURL.
        coord.render(
            webView: webView,
            content: "# Doc\n",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { renderEvalCount >= 1 })
        _ = waitUntil(timeout: 0.08) { false }

        var editorClicks = 0
        var reloadClicks = 0
        var exportClicks = 0

        // 1. Mount frontmatterTruncated ("Open in Editor") PDF notice (non-export recovery).
        coord.showFailure(
            .exportPDF,
            guidance: "YAML front matter is too large to export completely. Open the source to reduce it before exporting.",
            recoveryTitle: "Open in Editor",
            recovery: { editorClicks += 1 },
            attemptSequence: 1
        )
        let editorNotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.last)
        XCTAssertEqual(editorNotice.recoveryTitleKeyForTesting, "Open in Editor")

        // Same-file reload promotes a new incident scope!
        commitSameFileReload("# Doc updated 1\n")
        XCTAssertEqual(editorNotice.recoveryTitleKeyForTesting, "Open in Editor",
                       "H-F06: Same-file reload must NOT relabel Open in Editor as Export Again")
        editorNotice.performRecoveryForTesting()
        XCTAssertEqual(editorClicks, 1)
        XCTAssertEqual(exportClicks, 0)

        // 2. Mount preflight "Reload Preview" PDF notice (non-export recovery).
        coord.showFailure(
            .exportPDF,
            guidance: "The preview is not ready to export yet. Reload the preview, then try exporting again.",
            recoveryTitle: "Reload Preview",
            recovery: { reloadClicks += 1 },
            attemptSequence: 2
        )
        let reloadNotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.last)
        commitSameFileReload("# Doc updated 2\n")
        XCTAssertEqual(reloadNotice.recoveryTitleKeyForTesting, "Reload Preview",
                       "H-F06: Same-file reload must NOT relabel Reload Preview as Export Again")
        reloadNotice.performRecoveryForTesting()
        XCTAssertEqual(reloadClicks, 1)
        XCTAssertEqual(exportClicks, 0)

        // 3. Control: genuine PDF export retry ("Choose Another Folder") MUST still relabel to "Export Again"!
        coord.showFailure(
            .exportPDF,
            recoveryTitle: "Choose Another Folder",
            recovery: { exportClicks += 1 },
            attemptSequence: 3,
            relabelsAsExportAgainOnSameFileReload: true
        )
        let exportNotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.last)
        commitSameFileReload("# Doc updated 3\n")
        XCTAssertEqual(exportNotice.recoveryTitleKeyForTesting, "Export Again",
                       "H-F06 control: Ordinary PDF export retry must still relabel to Export Again on same-file reload")
        exportNotice.performRecoveryForTesting()
        XCTAssertEqual(exportClicks, 1)
    }

    // MARK: - H-F07 (P2): Slow reply-preference read does not queue unbounded retries or burst owner reconciliations

    @MainActor
    func testH61_07_SlowFollowRepliesReadCoalescesWithoutBacklogAndPreservesLocalOptOut() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let defaults = try makeIsolatedDefaults("h61-07")
        let historyURL = rootDir.appendingPathComponent("h61-07-followup.json")

        let countLock = NSLock()
        var readerInvocations = 0
        var reconcileInvocations = 0
        let readerEntered = DispatchSemaphore(value: 0)
        let readerRelease = DispatchSemaphore(value: 0)
        defer { readerRelease.signal() }

        let controller = FeedbackFollowUpController(
            file: historyURL,
            defaults: defaults,
            deferInitialLoad: true,
            followRepliesReaderForTesting: {
                countLock.lock()
                readerInvocations += 1
                countLock.unlock()
                readerEntered.signal()
                _ = readerRelease.wait(timeout: .now() + 3.0)
                return true
            },
            notifiedLogReaderForTesting: { [] },
            followRepliesHydrationTimeoutForTesting: 0.04
        )
        controller.deliveredNotificationOwnersProviderForTesting = {
            countLock.lock()
            reconcileInvocations += 1
            countLock.unlock()
            return [:]
        }

        XCTAssertEqual(readerEntered.wait(timeout: .now() + 2.0), .success)
        // Wait through 6+ watchdog intervals AND trigger extra refresh calls during the stall!
        for _ in 0..<4 {
            _ = waitUntil(timeout: 0.07) { false }
            controller.refreshFollowRepliesPreferenceAsync(includeCaches: true)
        }
        _ = waitUntil(timeout: 0.1) { false }

        readerRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            controller.isFollowRepliesPrefResolvedForTesting && controller.isNotifiedLogResolvedForTesting
        })
        _ = waitUntil(timeout: 0.12) { false }

        countLock.lock()
        let finalReads = readerInvocations
        let finalReconciles = reconcileInvocations
        countLock.unlock()
        XCTAssertEqual(finalReads, 1, "H-F07: Single stalled physical read must NOT build a retry backlog")
        XCTAssertEqual(finalReconciles, 1, "H-F07: Recovery must run owner reconciliation ONCE, not burst N times")

        // Control: local opt-out made during the stall MUST still win when delayed `true` arrives!
        let defaults2 = try makeIsolatedDefaults("h61-07-optout")
        let historyURL2 = rootDir.appendingPathComponent("h61-07-optout.json")
        let entered2 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        defer { release2.signal() }
        let ctrl2 = FeedbackFollowUpController(
            file: historyURL2,
            defaults: defaults2,
            deferInitialLoad: true,
            followRepliesReaderForTesting: {
                entered2.signal()
                _ = release2.wait(timeout: .now() + 3.0)
                return true
            },
            notifiedLogReaderForTesting: { [] },
            followRepliesHydrationTimeoutForTesting: 0.04
        )
        XCTAssertEqual(entered2.wait(timeout: .now() + 2.0), .success)
        ctrl2.enable(false)
        release2.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { ctrl2.isNotifiedLogResolvedForTesting })
        XCTAssertFalse(ctrl2.followRepliesEnabled, "H-F07: Local opt-out during stalled read must win over late true")
    }

    // MARK: - H-F08 (P2): Changed first page during discovery resume checkpoints verified prefix and rotates to sibling report

    @MainActor
    func testH61_08_HeadDriftRestartCheckpointsVerifiedPrefixDefersPage1BoundaryAndRotatesToSibling() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let fuFile = rootDir.appendingPathComponent("h61-08-followup.json")
        let defaults = try makeIsolatedDefaults("h61-08")

        let inc1 = UUID()
        let inc2 = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var state = FeedbackFollowUpState()
        state.register(incident: inc1, date: t0)
        state.register(incident: inc2, date: t0.addingTimeInterval(10))
        // Report 1 already has a resumable cursor at page 2 with old head #100.
        state.updateDiscoveryProgress(
            incident: inc1,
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
        // Report 2 is also resuming (page 2) behind Report 1 so cursor rotation is directly observable.
        state.updateDiscoveryProgress(
            incident: inc2,
            progress: FeedbackDiscoveryProgress(
                sinceISO: "2023-11-14T22:13:29Z",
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
        try state.save(to: fuFile)

        let lock = NSLock()
        var clockNow = Date(timeIntervalSince1970: 1_700_001_000)
        var quotaRemaining = 5
        var servicedSinceInc2 = false

        func rowJSON(number: Int, title: String, body: String, updated: String) -> Data {
            let s = #"[{"number":\#(number),"title":"\#(title)","body":"\#(body)","user":{"login":"u"},"created_at":"2023-11-15T00:00:00Z","updated_at":"\#(updated)"}]"#
            return Data(s.utf8)
        }

        Round61HostMockURLProtocol.lock.lock()
        Round61HostMockURLProtocol.handler = { req in
            let urlStr = req.url?.absoluteString ?? ""
            let comps = URLComponents(string: urlStr)
            let since = comps?.queryItems?.first(where: { $0.name == "since" })?.value ?? ""
            let page = Int(comps?.queryItems?.first(where: { $0.name == "page" })?.value ?? "1") ?? 1
            lock.lock()
            let nowSnap = clockNow
            if quotaRemaining <= 0 {
                lock.unlock()
                let resetAt = Int(nowSnap.addingTimeInterval(20).timeIntervalSince1970)
                return (429, ["X-RateLimit-Reset": String(resetAt), "Retry-After": "20"], Data("{\"message\":\"rate limited\"}".utf8))
            }
            quotaRemaining -= 1
            if since == "2023-11-14T22:13:29Z" {
                servicedSinceInc2 = true
            }
            lock.unlock()

            if since == "2023-11-14T22:13:29Z" {
                if page == 1 {
                    return (200, ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?per_page=1&page=2>; rel=\"next\""],
                            rowJSON(number: 200, title: "R2-P1", body: "other", updated: "2023-11-15T00:00:20Z"))
                }
                if page == 2 {
                    return (200, [:],
                            rowJSON(number: 201, title: "R2-Match", body: "Incident: \(inc2.uuidString)", updated: "2023-11-15T00:00:19Z"))
                }
                return (200, [:], Data("[]".utf8))
            }

            // Report 1's 5-page stable feed after new head #101 shifted page 1!
            let nextLink: [String: String] = page < 5
                ? ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?per_page=1&page=\(page + 1)>; rel=\"next\""]
                : [:]
            switch page {
            case 1:
                return (200, nextLink, rowJSON(number: 101, title: "NewHead", body: "unrelated", updated: "2023-11-15T00:00:11Z"))
            case 2:
                return (200, nextLink, rowJSON(number: 100, title: "OldHead", body: "unrelated", updated: "2023-11-15T00:00:10Z"))
            case 3:
                return (200, nextLink, rowJSON(number: 99, title: "P3", body: "unrelated", updated: "2023-11-15T00:00:09Z"))
            case 4:
                return (200, nextLink, rowJSON(number: 98, title: "P4", body: "unrelated", updated: "2023-11-15T00:00:08Z"))
            case 5:
                return (200, [:], rowJSON(number: 97, title: "R1-Match", body: "Incident: \(inc1.uuidString)", updated: "2023-11-15T00:00:07Z"))
            default:
                return (200, [:], Data("[]".utf8))
            }
        }
        Round61HostMockURLProtocol.lock.unlock()

        let ctrl = FeedbackFollowUpController(
            file: fuFile,
            session: makeMockSession(),
            openURL: { _ in true },
            now: { lock.lock(); defer { lock.unlock() }; return clockNow },
            defaults: defaults
        )
        ctrl.discoveryMaxPagesPerBatchForTesting = 5

        // Window 1: 5 successful requests (p1, p2, p3, p2-boundary, p4), then 429 on p3-boundary!
        ctrl.refresh(force: true)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !ctrl.isRefreshingForTesting })

        let pAfter1 = try XCTUnwrap(ctrl.state.reports.first(where: { $0.incident == inc1 })?.discoveryProgress)
        XCTAssertEqual(pAfter1.effectiveScanGeneration, 2, "H-F08: Drift restart must bump scanGeneration and persist it")
        XCTAssertEqual(pAfter1.firstIssueNumber, 101, "H-F08: Must persist new page-1 head so next window does not loop")
        XCTAssertEqual(pAfter1.nextPage, 4, "H-F08: Must checkpoint verified prefix through page 3 (nextPage=4)")
        XCTAssertEqual(pAfter1.pendingBoundaryPage, 1, "H-F08: Must persist deferred page-1 boundary check")
        XCTAssertEqual(pAfter1.pendingBoundaryLastIssueNumber, 101)
        XCTAssertNil(ctrl.state.reports.first(where: { $0.incident == inc1 })?.issue,
                     "H-F08: Must not associate before completing full uniqueness scan")

        // Window 2: budget resets; rotated cursor services Report 2 first AND finishes Report 1 on page 5!
        lock.lock()
        clockNow = clockNow.addingTimeInterval(30)
        quotaRemaining = 20
        lock.unlock()
        ctrl.refresh(force: true)
        XCTAssertTrue(waitUntil(timeout: 3.0) { !ctrl.isRefreshingForTesting })

        lock.lock()
        let sawInc2 = servicedSinceInc2
        lock.unlock()
        XCTAssertTrue(sawInc2, "H-F08: Sibling pending report 2 must be serviced instead of starved")
        XCTAssertEqual(ctrl.state.reports.first(where: { $0.incident == inc2 })?.issue?.number, 201)
        XCTAssertEqual(ctrl.state.reports.first(where: { $0.incident == inc1 })?.issue?.number, 97,
                       "H-F08: Report 1 must advance past page 4 and link its match #97 on page 5")
    }

    // MARK: - H-F09 (P2): Dismissing failed recovery banner keeps incomplete disclosures until retry or explicit acceptance

    @MainActor
    func testH61_09_DismissingFailedRecoveredDraftLoadRetainsIncompleteStateUntilRetryOrExplicitDecision() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let spillDir = rootDir.appendingPathComponent("h61-09-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore()
        let targetID = UUID()
        let seededState = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(
                text: "# Saved Sample",
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "sample.md",
                resources: []
            ),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 2,
            diagnosticsContentRevision: 2,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "Original persisted notes on disk",
            textEditRevision: 2
        )
        let spillURL = spillDir.appendingPathComponent("\(targetID.uuidString).json")
        try JSONEncoder().encode(seededState).write(to: spillURL, options: .atomic)

        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil(timeout: 2.0) { scanDone })

        FeedbackMaterialWindow.spillFileReaderForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(targetID, openMaterialsWindow: false))
        XCTAssertTrue(waitUntil(timeout: 2.0) { store.activeRecoveredDraftLoadFailure != nil })

        // Dismiss the full failure banner without retrying or discarding!
        store.dismissRecoveredDraftLoadFailure()
        XCTAssertNil(store.activeRecoveredDraftLoadFailure, "Full failure banner should dismiss")
        XCTAssertNotNil(store.activeDismissedRecoveredDraftLoadFailure,
                        "H-F09: Compact dismissed-failure recovery state must remain available")
        XCTAssertTrue(store.hasUnresolvedRecoveredDraftLoadFailure)
        XCTAssertTrue(store.isActiveReportIncompleteFromRecovery)

        // Edit one line, archive via New Report, and restore from Previous Drafts!
        store.notes = "One local follow-up line"
        store.startNewReport(preserveCurrent: true)
        XCTAssertTrue(store.restorePreviousDraft(targetID))
        XCTAssertNotEqual(store.status, ErrorFeedback.text("Previous draft restored."),
                          "H-F09: Restoring an archived draft whose disk file failed to load must NOT claim Previous draft restored")
        XCTAssertTrue(store.hasUnresolvedRecoveredDraftLoadFailure)

        // Copy must STILL disclose that the report is incomplete!
        var copiedText: String?
        XCTAssertTrue(store.copyReport(using: { copiedText = $0; return true }))
        XCTAssertNotNil(copiedText)
        XCTAssertEqual(store.status, ErrorFeedback.text("Copied incomplete report. Previously saved draft could not be loaded from disk."))

        // Complete Save must STILL be refused; incomplete save succeeds with incomplete status & draftUnchanged == false!
        let dest = rootDir.appendingPathComponent("h61-09-report.md")
        let normalDone = expectation(description: "normal save refused after dismiss")
        var normalOK = true
        store.saveReportAsyncDetailed(to: dest) { ok, _ in
            normalOK = ok
            normalDone.fulfill()
        }
        wait(for: [normalDone], timeout: 2.0)
        XCTAssertFalse(normalOK, "H-F09: Dismissing banner must NOT re-enable complete Save Report")

        let incDone = expectation(description: "incomplete copy save after dismiss")
        var incOK = false
        var incUnchanged = true
        store.saveReportAsyncDetailed(to: dest, allowIncompleteWhileLoading: true) { ok, unchanged in
            incOK = ok
            incUnchanged = unchanged
            incDone.fulfill()
        }
        wait(for: [incDone], timeout: 2.0)
        XCTAssertTrue(incOK)
        XCTAssertFalse(incUnchanged)
        XCTAssertEqual(store.status, ErrorFeedback.text("Saved an incomplete copy of your report. Previously saved draft could not be loaded from disk."))

        // Now allow the disk read to succeed and retry loading -> clears incomplete status cleanly!
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        let retryDone = expectation(description: "retry succeeds")
        var retryOK = false
        store.retryLoadingRecoveredDraft { ok in
            retryOK = ok
            retryDone.fulfill()
        }
        wait(for: [retryDone], timeout: 3.0)
        XCTAssertTrue(retryOK)
        XCTAssertFalse(store.hasUnresolvedRecoveredDraftLoadFailure)
        XCTAssertFalse(store.isActiveReportIncompleteFromRecovery)
        XCTAssertTrue(store.copyReport(using: { _ in true }))
        XCTAssertEqual(store.status, ErrorFeedback.text("Report copied."))

        // Explicit user decision ("Use Current Version Only") also clears dismissed incomplete state cleanly!
        store.recordRecoveredDraftLoadFailure(for: store.trackingIncident.id, error: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
        store.dismissRecoveredDraftLoadFailure()
        XCTAssertTrue(store.hasUnresolvedRecoveredDraftLoadFailure)
        store.acceptCurrentDraftWithoutRecoveredDiskCopy()
        XCTAssertFalse(store.hasUnresolvedRecoveredDraftLoadFailure)
        XCTAssertFalse(store.isActiveReportIncompleteFromRecovery)
    }

    // MARK: - H-F10 (P3): New Report prompt explicitly distinguishes conflict, load failure, and loading + 6-locale parity

    @MainActor
    func testH61_10_NewReportAlertSpecDistinguishesConflictLoadFailureAndLoadingWithLocalizationParity() throws {
        let store = GeneralFeedbackDraftStore()
        store.notes = "Edited working note"
        let id = store.trackingIncident.id

        // State 1: Conflict awaiting user choice!
        let conflictID = UUID()
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let spillDir = rootDir.appendingPathComponent("h61-10-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        let seeded = FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: UUID(),
            sampleSlot: FeedbackMaterialWindow.MaterialSlot(text: "# S", originalURL: nil, provenance: "sample", displayName: "s.md", resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 1,
            diagnosticsContentRevision: 1,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: false,
            customDiagnostics: nil,
            notes: "Saved",
            textEditRevision: 1
        )
        try JSONEncoder().encode(seeded).write(to: spillDir.appendingPathComponent("\(conflictID.uuidString).json"), options: .atomic)
        var scanned = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanned = true }
        XCTAssertTrue(waitUntil(timeout: 2.0) { scanned })

        var openedMaterialsFor: [UUID] = []
        store.openMaterialsWindowHandlerForTesting = { openedMaterialsFor.append($0.incident.id) }
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(conflictID, openMaterialsWindow: true))
        store.notes = "Typed while loading"

        // Loading state first!
        let loadingSpec = try XCTUnwrap(store.incompleteRecoveryNewReportAlertSpec())
        XCTAssertEqual(loadingSpec.kind, .loading)
        XCTAssertEqual(loadingSpec.buttonTitleKeys, ["Start New Report", "Cancel"])
        XCTAssertTrue(loadingSpec.messageKey.contains("still loading"))

        // Transition to version conflict!
        store.markRecoveredDraftRequiresVersionChoice(for: conflictID, versionCount: 2, hasDamagedSibling: false)
        let conflictSpec = try XCTUnwrap(store.incompleteRecoveryNewReportAlertSpec())
        XCTAssertEqual(conflictSpec.kind, .conflict,
                       "H-F10: Version conflict must NOT fall through to the 'still loading' message")
        XCTAssertEqual(conflictSpec.buttonTitleKeys, ["Resolve Drafts…", "Start New Report", "Cancel"])
        XCTAssertTrue(conflictSpec.messageKey.contains("Resolve Drafts…"))
        XCTAssertFalse(conflictSpec.messageKey.contains("still loading"))

        // Resolving from the conflict action opens materials resolution cleanly.
        openedMaterialsFor.removeAll()
        store.resolveRecoveredDraftConflict()
        XCTAssertEqual(openedMaterialsFor, [conflictID])

        // Transition to load failure (both active and dismissed banner)!
        store.recordRecoveredDraftLoadFailure(for: conflictID, error: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
        let failSpec = try XCTUnwrap(store.incompleteRecoveryNewReportAlertSpec())
        XCTAssertEqual(failSpec.kind, .loadFailure)
        XCTAssertEqual(failSpec.buttonTitleKeys, ["Start New Report", "Cancel"])
        XCTAssertTrue(failSpec.messageKey.contains("could not be loaded"))

        store.dismissRecoveredDraftLoadFailure()
        let dismissedFailSpec = try XCTUnwrap(store.incompleteRecoveryNewReportAlertSpec())
        XCTAssertEqual(dismissedFailSpec.kind, .loadFailure)

        // Complete normal report has nil incomplete spec (suppresses warning in favor of normal Save/New flow).
        store.acceptCurrentDraftWithoutRecoveredDiskCopy()
        XCTAssertNil(store.incompleteRecoveryNewReportAlertSpec())
        _ = id
    }
}
