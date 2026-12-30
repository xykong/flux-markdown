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


    // MARK: - H-F08 (P2): Changed first page during discovery resume checkpoints verified prefix and rotates to sibling report


    // MARK: - H-F09 (P2): Dismissing failed recovery banner keeps incomplete disclosures until retry or explicit acceptance


    // MARK: - H-F10 (P3): New Report prompt explicitly distinguishes conflict, load failure, and loading + 6-locale parity

}
