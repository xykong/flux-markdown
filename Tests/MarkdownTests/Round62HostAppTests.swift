import AppKit
import Foundation
import UserNotifications
import WebKit
import XCTest

private final class Round62HostMockURLProtocol: URLProtocol {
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

private final class Round62TrackingDocument: NSDocument {
    var closeCount = 0
    var makeWindowControllersCount = 0
    var showWindowsCount = 0
    var attachWindowControllerOnMake = false

    override func makeWindowControllers() {
        makeWindowControllersCount += 1
        if attachWindowControllerOnMake && windowControllers.isEmpty {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            let wc = NSWindowController(window: win)
            addWindowController(wc)
        }
    }

    override func showWindows() {
        showWindowsCount += 1
    }

    override func close() {
        closeCount += 1
        for wc in windowControllers {
            wc.window?.isReleasedWhenClosed = false
            wc.close()
        }
    }
}

final class Round62HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r62-host-app")
        RecentDocumentOpenSequencer.shared.resetForTesting()
        ReadingJourneyStore.sharedOverrideForTesting = nil
        resetAppDelegateHooks()
        if let iso = isolation {
            LocalizationManager.resetForTesting(defaults: iso.defaults)
            LocalizationManager.resourceBundleProvider = { Bundle(for: Round62HostAppTests.self) }
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
    }

    override func tearDown() {
        Round62HostMockURLProtocol.lock.lock()
        Round62HostMockURLProtocol.handler = nil
        Round62HostMockURLProtocol.lock.unlock()
        ReadingJourneyStore.sharedOverrideForTesting = nil
        RecentDocumentOpenSequencer.shared.resetForTesting()
        resetAppDelegateHooks()
        MainActor.assumeIsolated {
            AppRelaunchCoordinator.shared.cancelPendingRelaunch()
        }
        if let iso = isolation {
            LocalizationManager.resetForTesting(defaults: iso.defaults)
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        super.tearDown()
    }

    private func resetAppDelegateHooks() {
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsQuickLookRepairFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsErrorHistoryClearFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsLocalStateFlushOverrideForTesting = nil
        AppDelegate.terminationPrefFlusherForTesting = nil
        AppDelegate.terminationPrefDetailedFlusherForTesting = nil
        AppDelegate.terminationTelemetryFlusherForTesting = nil
        AppDelegate.terminationPublicationFlusherForTesting = nil
        AppDelegate.terminationQuickLookRepairFlusherForTesting = nil
        AppDelegate.terminationErrorHistoryClearFlusherForTesting = nil
        AppDelegate.terminationLocalStateFlusherForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        AppDelegate.terminationWarningAlertPresenterForTesting = nil
        AppDelegate.terminationReplyHandlerForTesting = nil
    }

    private func makeIsolatedDefaults(_ tag: String) throws -> UserDefaults {
        let suite = "Round62Host.\(tag).\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            throw TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable(suite)
        }
        isolatedDefaultSuites.append(suite)
        return d
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round62HostMockURLProtocol.self]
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

    private func makeGitHubIssueJSON(number: Int, updatedAt: String, body: String) -> [String: Any] {
        [
            "number": number,
            "title": "Issue #\(number)",
            "body": body,
            "created_at": "2026-12-01T00:00:00Z",
            "updated_at": updatedAt,
            "user": ["login": "reporter"]
        ]
    }

    // MARK: - H-F01 (P1): Discovery page recheck compares whole previous page (markers/order/validity)


    // MARK: - H-F02 (P1): Stale Open Recent never closes adopted document and hidden winner creates controllers

    @MainActor
    func testH62_02_StaleOpenRecentDoesNotCloseAdoptedDocumentAndHiddenWinnerCreatesControllers() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let fileURL = rootDir.appendingPathComponent("h62-02.md")
        try "# Shared Doc\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let canonical = fileURL.standardizedFileURL.resolvingSymlinksInPath().path

        // 1. Open Recent (hidden, alreadyOpen=false) vs newer handleDocumentOpenRequest (display=true, alreadyOpen=true) reusing SAME doc D.
        let seq1 = RecentDocumentOpenSequencer()
        let sharedDoc = Round62TrackingDocument()
        sharedDoc.attachWindowControllerOnMake = true
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()
        let delegate = AppDelegate()

        var heldRecentCallback: ((NSDocument?, Bool, Error?) -> Void)?
        var recentSuperseded = false
        RecentDocumentCommands.openURL(
            fileURL,
            sequencer: seq1,
            resolve: { url, cb in cb(.success(url)) },
            openDocument: { _, cb in heldRecentCallback = cb },
            closeSupersededDocument: { $0.close() },
            recordHistory: { _, _ in },
            onSuperseded: { recentSuperseded = true }
        )
        XCTAssertNotNil(heldRecentCallback)

        var deliveredNotificationCount = 0
        let obs = NotificationCenter.default.addObserver(
            forName: DocumentPositionStore.notification,
            object: nil,
            queue: .main
        ) { note in
            if (note.object as? URL)?.standardizedFileURL == fileURL.standardizedFileURL {
                deliveredNotificationCount += 1
            }
        }
        defer { NotificationCenter.default.removeObserver(obs) }

        let openURL = try XCTUnwrap(URL(string: "markdownpreview://open?path=\(fileURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")&line=12"))
        let openReq = try XCTUnwrap(DocumentOpenRequest(url: openURL))
        delegate.handleDocumentOpenRequest(
            openReq,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            sequencer: seq1,
            resolveCanonical: { url, cb in cb(.success((url: url, canonicalPath: canonical))) },
            openDocument: { _, cb in
                // AppKit reuses the same hidden document instance and shows its window.
                sharedDoc.makeWindowControllers()
                sharedDoc.showWindows()
                cb(sharedDoc, true, nil)
            }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { deliveredNotificationCount == 1 })

        // Now drain the stale Open Recent callback -> MUST NOT close sharedDoc!
        heldRecentCallback?(sharedDoc, false, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { recentSuperseded })
        XCTAssertEqual(sharedDoc.closeCount, 0, "Stale Open Recent callback must NEVER close document adopted by newer winning open")
        XCTAssertEqual(sharedDoc.windowControllers.count, 1)

        // 2. Two overlapping hidden Open Recent requests returning the SAME controller-less document D:
        //    even if Request 1 drains BEFORE Request 2 finishes, disposal waits and Request 2 creates controllers!
        let seq2 = RecentDocumentOpenSequencer()
        let hiddenDoc = Round62TrackingDocument()
        hiddenDoc.attachWindowControllerOnMake = true
        var heldHidden1: ((NSDocument?, Bool, Error?) -> Void)?
        var heldHidden2: ((NSDocument?, Bool, Error?) -> Void)?
        var superseded1 = false
        RecentDocumentCommands.openURL(
            fileURL,
            sequencer: seq2,
            resolve: { url, cb in cb(.success(url)) },
            openDocument: { _, cb in heldHidden1 = cb },
            closeSupersededDocument: { $0.close() },
            recordHistory: { _, _ in },
            onSuperseded: { superseded1 = true }
        )
        var historyRecorded2 = false
        RecentDocumentCommands.openURL(
            fileURL,
            sequencer: seq2,
            resolve: { url, cb in cb(.success(url)) },
            openDocument: { _, cb in heldHidden2 = cb },
            closeSupersededDocument: { $0.close() },
            recordHistory: { _, _ in historyRecorded2 = true }
        )
        // Drain superseded Request 1 WHILE Request 2 is still in flight!
        heldHidden1?(hiddenDoc, false, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { superseded1 })
        XCTAssertEqual(hiddenDoc.closeCount, 0, "Disposal must defer while competing request for same path is still in flight")

        // Now complete winning Request 2 with alreadyOpen=true on controller-less hiddenDoc!
        heldHidden2?(hiddenDoc, true, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { historyRecorded2 })
        XCTAssertEqual(hiddenDoc.closeCount, 0, "Adopted hiddenDoc must survive with zero closes")
        XCTAssertEqual(hiddenDoc.makeWindowControllersCount, 1, "Winning hidden open must create controllers when empty even if alreadyOpen == true")
        XCTAssertEqual(hiddenDoc.showWindowsCount, 1)

        // 3. Control: Two distinct documents D1 (superseded) and D2 (winner) -> unadopted D1 closes exactly once!
        let seq3 = RecentDocumentOpenSequencer()
        let doc1 = Round62TrackingDocument()
        let doc2 = Round62TrackingDocument()
        var heldDistinct1: ((NSDocument?, Bool, Error?) -> Void)?
        var heldDistinct2: ((NSDocument?, Bool, Error?) -> Void)?
        RecentDocumentCommands.openURL(
            fileURL,
            sequencer: seq3,
            resolve: { url, cb in cb(.success(url)) },
            openDocument: { _, cb in heldDistinct1 = cb },
            closeSupersededDocument: { $0.close() },
            recordHistory: { _, _ in }
        )
        var winnerDone = false
        RecentDocumentCommands.openURL(
            fileURL,
            sequencer: seq3,
            resolve: { url, cb in cb(.success(url)) },
            openDocument: { _, cb in heldDistinct2 = cb },
            closeSupersededDocument: { $0.close() },
            recordHistory: { _, _ in winnerDone = true }
        )
        heldDistinct1?(doc1, false, nil)
        heldDistinct2?(doc2, false, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { winnerDone && doc1.closeCount == 1 })
        XCTAssertEqual(doc1.closeCount, 1, "Obsolete unclaimed document D1 must still close exactly once")
        XCTAssertEqual(doc2.closeCount, 0)
    }

    // MARK: - H-F03 (P2): Late canonical identification preserves deliberate user scroll without second plain restore

    @MainActor
    func testH62_03_LateCanonicalBindPreservesUserScrollAndHandlesUntouchedAndDelayedSnapshotControls() throws {
        let readingDefaults = try makeIsolatedDefaults("h62-03-reading")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let tsvURL = rootDir.appendingPathComponent("h62-03.tsv")
        try "a\tb\n1\t2\n".write(to: tsvURL, atomically: true, encoding: .utf8)
        let canonical = ReadingJourneyStore.path(tsvURL)

        let readingStore = ReadingJourneyStore(defaults: readingDefaults, deferInitialLoad: false)
        readingStore.save(ReadingSnapshot(id: "row-1", hash: "r1", index: 1, top: 0, scrollY: 40, zoom: 1.5), for: tsvURL, canonicalPath: canonical)
        ReadingJourneyStore.sharedOverrideForTesting = readingStore

        // 1. User scrolled before canonical identity arrived -> JS returns `preservedUserViewport: true`.
        let coord1 = MarkdownWebView.Coordinator(appearancePreferences: try XCTUnwrap(isolation).preference)
        let wv1 = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: WKWebViewConfiguration())
        wv1.adoptReadingZoom(1.0, fromUserInteraction: false)
        _ = coord1.configureColdOpenReadingStateForTesting(webView: wv1, fileURL: tsvURL, canonicalPath: nil, appliedSnapshot: false)

        var plainRestoreCount1 = 0
        coord1.lateReadingRestoreAppliedForTesting = { _ in plainRestoreCount1 += 1 }
        coord1.bindReadingIdentityResultProviderForTesting = { _, _, saved in
            XCTAssertNotNil(saved)
            return [
                "bound": true,
                "hadSavedState": true,
                "appliedPosition": false,
                "preservedUserViewport": true,
                "appliedZoom": false
            ]
        }

        coord1.bindResolvedCanonicalPathToCurrentRender(canonical, for: tsvURL, in: wv1)
        XCTAssertTrue(waitUntil(timeout: 2.0) { coord1.lastLateReadingIdentityBindResultForTesting?.bound == true })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(plainRestoreCount1, 0, "Preserved user viewport must NOT trigger a second plain restore")
        // Even a subsequent ReadingJourneyStore change must NOT override the user's viewport!
        coord1.triggerReadingJourneyChangedForTesting()
        XCTAssertEqual(plainRestoreCount1, 0)

        // 2. Control: untouched document where bind directly applied saved snapshot & zoom -> no redundant second restore, zoom adopted!
        let coord2 = MarkdownWebView.Coordinator(appearancePreferences: try XCTUnwrap(isolation).preference)
        let wv2 = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: WKWebViewConfiguration())
        wv2.adoptReadingZoom(1.0, fromUserInteraction: false)
        _ = coord2.configureColdOpenReadingStateForTesting(webView: wv2, fileURL: tsvURL, canonicalPath: nil, appliedSnapshot: false)
        var plainRestoreCount2 = 0
        coord2.lateReadingRestoreAppliedForTesting = { _ in plainRestoreCount2 += 1 }
        coord2.bindReadingIdentityResultProviderForTesting = { _, _, _ in
            [
                "bound": true,
                "hadSavedState": true,
                "appliedPosition": true,
                "preservedUserViewport": false,
                "appliedZoom": true
            ]
        }
        coord2.bindResolvedCanonicalPathToCurrentRender(canonical, for: tsvURL, in: wv2)
        XCTAssertTrue(waitUntil(timeout: 2.0) { coord2.lastLateReadingIdentityBindResultForTesting?.bound == true })
        XCTAssertEqual(plainRestoreCount2, 0, "Snapshot already applied during bind must not run a duplicate restore")
        XCTAssertEqual(wv2.readingZoom, 1.5, accuracy: 0.001)

        // 3. Control: bind occurred BEFORE ReadingJourneyStore hydrated (`hadSavedState == false`),
        //    then snapshot arrives later -> `restoreReadingStateWithResult(..., { preserveUserViewport: true })` runs and respects user viewport!
        let coord3 = MarkdownWebView.Coordinator(appearancePreferences: try XCTUnwrap(isolation).preference)
        let wv3 = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: WKWebViewConfiguration())
        wv3.adoptReadingZoom(1.0, fromUserInteraction: false)
        _ = coord3.configureColdOpenReadingStateForTesting(webView: wv3, fileURL: tsvURL, canonicalPath: nil, appliedSnapshot: false)
        var deferredCalls = 0
        coord3.deferredColdRestoreResultProviderForTesting = { _ in
            deferredCalls += 1
            return ["applied": false, "preservedUserViewport": true]
        }
        coord3.bindReadingIdentityResultProviderForTesting = { _, _, _ in
            [
                "bound": true,
                "hadSavedState": false,
                "appliedPosition": false,
                "preservedUserViewport": false,
                "appliedZoom": false
            ]
        }
        coord3.bindResolvedCanonicalPathToCurrentRender(canonical, for: tsvURL, in: wv3)
        XCTAssertTrue(waitUntil(timeout: 2.0) { deferredCalls == 1 })
        XCTAssertEqual(wv3.readingZoom, 1.0, accuracy: 0.001, "Preserved user viewport on deferred restore must not clobber zoom")
    }

    // MARK: - H-F04 (P2): First window adopts hydrated global zoom & PDF font size while preserving user/snapshot overrides

    @MainActor
    func testH62_04_FirstWindowAdoptsHydratedGlobalZoomAndPDFFontSizeWhilePreservingOverrides() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let localDefaults = try makeIsolatedDefaults("h62-04-local")
        let readingDefaults = try makeIsolatedDefaults("h62-04-reading")
        let readingStore = ReadingJourneyStore(defaults: readingDefaults, deferInitialLoad: false)
        ReadingJourneyStore.sharedOverrideForTesting = readingStore

        localDefaults.set(1.5, forKey: "markdownZoomLevel")

        // Build 3 coordinators with a single gated AppearancePreference whose local hydration blocks until after rendererReady.
        let gateIn = DispatchSemaphore(value: 0)
        let gateOut = DispatchSemaphore(value: 0)
        defer { gateOut.signal() }
        let blockedPrefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("h62-04-blocked.plist")),
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: true,
            localStoreArrayReaderForTesting: { _ in
                gateIn.signal()
                _ = gateOut.wait(timeout: .now() + 2.0)
                return nil
            }
        )
        XCTAssertEqual(gateIn.wait(timeout: .now() + 2.0), .success)
        XCTAssertFalse(blockedPrefs.hasHydratedLocalZoomLevel)

        // Window 1 (untouched, no document snapshot): starts at provisional 1.0 -> must converge on 1.5 & 24 px!
        let coordUntouched = MarkdownWebView.Coordinator(appearancePreferences: blockedPrefs)
        let wvUntouched = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: WKWebViewConfiguration())
        var jsUntouched: [String] = []
        wvUntouched.zoomJavaScriptEvaluatorForTesting = { jsUntouched.append($0) }
        coordUntouched.currentWebView = wvUntouched
        coordUntouched.applyInitialZoomAtRendererReady(in: wvUntouched)
        XCTAssertEqual(wvUntouched.readingZoom, 1.0, accuracy: 0.001)
        XCTAssertEqual(PDFFontSizeAccessoryView(initialFontSize: 16.0 * Double(wvUntouched.readingZoom)).fontSize, 16.0)

        // Window 2 (user manually zooms to 1.25 BEFORE hydration): manual zoom MUST survive!
        let coordManual = MarkdownWebView.Coordinator(appearancePreferences: blockedPrefs)
        let wvManual = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: WKWebViewConfiguration())
        coordManual.currentWebView = wvManual
        coordManual.applyInitialZoomAtRendererReady(in: wvManual)
        wvManual.adoptReadingZoom(1.25, fromUserInteraction: true)

        // Window 3 (document has saved reading snapshot zoom 2.0): document override MUST survive!
        let docWithSnap = rootDir.appendingPathComponent("h62-04-snap.md")
        try "# Snap\n".write(to: docWithSnap, atomically: true, encoding: .utf8)
        let snapPath = ReadingJourneyStore.path(docWithSnap)
        readingStore.save(ReadingSnapshot(id: "s", hash: "h", index: 0, top: 0, scrollY: 50, zoom: 2.0), for: docWithSnap, canonicalPath: snapPath)
        let coordSnap = MarkdownWebView.Coordinator(appearancePreferences: blockedPrefs)
        let wvSnap = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: WKWebViewConfiguration())
        coordSnap.currentWebView = wvSnap
        coordSnap.setCanonicalFilePathForTesting(snapPath)
        coordSnap.applyInitialZoomAtRendererReady(in: wvSnap)
        XCTAssertEqual(wvSnap.readingZoom, 2.0, accuracy: 0.001)

        // Release local defaults hydration!
        gateOut.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { blockedPrefs.hasHydratedLocalZoomLevel && abs(wvUntouched.readingZoom - 1.5) < 0.001 })
        XCTAssertEqual(wvUntouched.readingZoom, 1.5, accuracy: 0.001, "Untouched first window must adopt hydrated global zoom 1.5")
        XCTAssertTrue(jsUntouched.contains("window.applyRestoredZoomLevel?.(1.5)"))
        XCTAssertEqual(PDFFontSizeAccessoryView(initialFontSize: 16.0 * Double(wvUntouched.readingZoom)).fontSize, 24.0,
                       "PDF accessory must propose 24 px for 16 px base at 150% hydrated zoom")
        XCTAssertEqual(wvManual.readingZoom, 1.25, accuracy: 0.001, "Manual user zoom must survive hydration")
        XCTAssertEqual(wvSnap.readingZoom, 2.0, accuracy: 0.001, "Document-specific snapshot zoom must survive hydration")
    }

    // MARK: - H-F05 (P2): Granting notification permission during startup preserves unread alert until history loads


    // MARK: - H-F06 (P2): Combined corrupted snapshot + material read failure hides report-only controls


    // MARK: - H-F07 (P2): Opening feedback & recovery diagnostics never block main actor on update history


    // MARK: - H-F08 (P2): Quick Look diagnostics shares inner deadline and bounds sequential probes

    func testH62_08_QuickLookDiagnosticsSharesInnerDeadlineAndClampsSecondProbe() {
        // 1. Both probes stall for their full clamped budgets + 0.5s child cleanup.
        var fakeUptime: TimeInterval = 100.0
        let deadline = fakeUptime + 25.0 // 25s inner budget inside 30s outer timer
        var recorded: [(exe: String, budget: TimeInterval)] = []

        let summary = QuickLookRegistration.diagnosticSummary(
            timedRunner: { exe, _, budget in
                recorded.append((exe, budget))
                fakeUptime += budget + 0.5 // full timeout + SIGTERM/SIGKILL cleanup
                return RegistrationCommandResult(status: -15, output: "")
            },
            deadlineUptime: deadline,
            uptimeProvider: { fakeUptime },
            orderStateProvider: { .absent },
            editorProvider: { _ in nil }
        )

        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded[0].exe, "/usr/bin/pluginkit")
        XCTAssertEqual(recorded[1].exe, "/usr/bin/codesign")
        XCTAssertLessThanOrEqual(recorded[0].budget, 12.0)
        XCTAssertLessThan(recorded[1].budget, 12.0, "Second probe must receive strictly reduced remaining budget")
        XCTAssertLessThan(fakeUptime, deadline, "Total probe + cleanup elapsed time must finish strictly before inner deadline (and 30s outer timer)")
        XCTAssertTrue(summary.contains("- registrationQuery: failed"))
        XCTAssertTrue(summary.contains("- signature: timeout"))

        // 2. First probe leaves insufficient budget for second probe -> second probe skipped, still reports signature: timeout!
        var fakeUptime2: TimeInterval = 500.0
        let deadline2 = fakeUptime2 + 25.0
        var calls2: [String] = []
        let summary2 = QuickLookRegistration.diagnosticSummary(
            timedRunner: { exe, _, _ in
                calls2.append(exe)
                fakeUptime2 = deadline2 - 1.0 // less than cleanupReservePerProbe + min budget
                return RegistrationCommandResult(status: -15, output: "")
            },
            deadlineUptime: deadline2,
            uptimeProvider: { fakeUptime2 },
            orderStateProvider: { .absent },
            editorProvider: { _ in nil }
        )
        XCTAssertEqual(calls2, ["/usr/bin/pluginkit"], "Second probe must not spawn when remaining budget cannot cover cleanup")
        XCTAssertTrue(summary2.contains("- registrationQuery: failed"))
        XCTAssertTrue(summary2.contains("- signature: timeout"))
    }

    // MARK: - H-F09 (P2): Quit & restart distinguish completed recovery failure from saved files in all 6 locales


    // MARK: - H-F10 (P3): StarReminder quit persistence waits for unmerged reading day and preserves stop reason

    @MainActor
    func testH62_10_StarReminderQuitFlushWaitsForUnmergedReadingDayAndPreservesStopReason() throws {
        let defaults = try makeIsolatedDefaults("h62-10")
        let cal = Calendar.current
        let day1 = cal.startOfDay(for: Date(timeIntervalSince1970: 1_760_000_000))
        let day2 = cal.date(byAdding: .day, value: 1, to: day1)!
        let baseline = StarReminderState(
            firstSeen: day1,
            activeDays: 1,
            lastReadingDate: day1,
            stopReason: .optedOut
        )
        let baselineData = try JSONEncoder().encode(baseline)

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }

        let store = StarReminderStore(
            defaults: defaults,
            now: day2,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 3.0)
                return baselineData
            },
            initialLoadTimeoutForTesting: 0.05
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 1.0) { store.isBaselineUnknownAfterTimeoutForTesting })

        var writtenSnapshots: [StarReminderState] = []
        let writeLock = NSLock()
        store.writerForTesting = { data in
            if let decoded = try? JSONDecoder().decode(StarReminderState.self, from: data) {
                writeLock.lock()
                writtenSnapshots.append(decoded)
                writeLock.unlock()
            }
        }

        // Accumulate 30+ qualifying seconds while baseline is still `unknownAfterTimeout`.
        store.recordReading(seconds: 35, now: day2)
        XCTAssertTrue(store.hasPendingPersistence, "Unmerged reading day must mark StarReminderStore pending for quit")

        // 1. Short bounded wait expires cleanly WITHOUT overwriting persisted stop reason!
        var shortWaitResult: Bool?
        store.waitForPendingPersistenceAsync(timeout: 0.06) { shortWaitResult = $0 }
        XCTAssertTrue(waitUntil(timeout: 1.0) { shortWaitResult != nil })
        XCTAssertEqual(shortWaitResult, false, "Bounded quit wait must not falsely succeed while baseline merge is unresolved")
        writeLock.lock()
        XCTAssertTrue(writtenSnapshots.isEmpty, "Timed-out quit wait must NOT persist provisional baseline over unknown stop reason")
        writeLock.unlock()

        // 2. Active wait settles with `true` once baseline loads, merges day2 once, and preserves `.optedOut`!
        var fullWaitResult: Bool?
        store.waitForPendingPersistenceAsync(timeout: 2.0) { fullWaitResult = $0 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(fullWaitResult, "Waiter must remain pending until baseline merges and writes")

        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { fullWaitResult != nil })
        XCTAssertEqual(fullWaitResult, true)
        XCTAssertFalse(store.hasPendingPersistence)

        writeLock.lock()
        let finalState = writtenSnapshots.last
        writeLock.unlock()
        XCTAssertEqual(finalState?.activeDays, 2, "Merged reading day must be counted exactly once")
        XCTAssertEqual(finalState?.stopReason, .optedOut, "Persisted stop reason must survive baseline merge")
    }
}
