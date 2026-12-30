import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R16FollowUpMockProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class Round16SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r16-shared")
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        LinkNavigation.localFileExistsForTesting = nil
        LinkNavigation.localProbeTimeoutForTesting = nil
        R16FollowUpMockProtocol.handler = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        LinkNavigation.localFileExistsForTesting = nil
        LinkNavigation.localProbeTimeoutForTesting = nil
        R16FollowUpMockProtocol.handler = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.markdownquicklook.r16.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedController(storeURL: URL? = nil) -> PreviewViewController {
        let url = storeURL ?? isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: url, alwaysReload: false),
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        _ = vc.view
        return vc
    }

    // MARK: - Q16-01

    func testQ16_01_UnchangedDecodingFailureStopsRepeatedContentReadsUntilRevisionChangesOrManualReload() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-01.md")
        try "# Revision A\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        let loadExp = expectation(description: "initial prepare A")
        vc.preparePreviewOfFile(at: fileURL) { _ in loadExp.fulfill() }
        wait(for: [loadExp], timeout: 5.0)
        vc.markCommittedVisibleRenderForTesting()
        vc.setWebViewLoadedForTesting(true)

        let lock = NSLock()
        var productionContentReads = 0
        vc.onProductionContentReadAttemptForTesting = {
            lock.lock()
            productionContentReads += 1
            lock.unlock()
        }
        func readCount() -> Int {
            lock.lock(); defer { lock.unlock() }
            return productionContentReads
        }

        // Write revision B: UTF-8 BOM followed by invalid UTF-8 bytes so decoding fails promptly.
        let invalidUTF8WithBOM = Data([0xEF, 0xBB, 0xBF, 0xFF, 0xFE, 0x80, 0x81])
        try invalidUTF8WithBOM.write(to: fileURL, options: .atomic)

        // Poll 1 reads B and fails -> grants 1 automatic retry.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { readCount() == 1 && vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload }) })

        // Poll 2 executes the single automatic recovery retry on B and fails.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { readCount() == 2 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        // Four more ordinary poll ticks on unchanged revision B must perform ZERO additional content reads.
        for _ in 0..<4 {
            vc.triggerFollowPollTickForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        XCTAssertEqual(readCount(), 2, "Unchanged failed revision B must not trigger repeated content reads")
        XCTAssertTrue(vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload }))

        // Manual Reload must still be able to read B explicitly.
        let manualExp = expectation(description: "manual reload on B")
        vc.triggerManualReloadForTesting { outcome in
            XCTAssertEqual(outcome, .failed)
            manualExp.fulfill()
        }
        wait(for: [manualExp], timeout: 5.0)
        XCTAssertEqual(readCount(), 3, "Manual Reload must bypass failed-revision metadata skip")

        // Writing readable revision C must proceed on an ordinary poll and clear the reload notice.
        try "# Revision C Readable\n\nBody text.\n".write(to: fileURL, atomically: true, encoding: .utf8)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil {
            readCount() >= 4 &&
            !vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload })
        })
    }

    // MARK: - Q16-02

    func testQ16_02_HeadPollDoesNotClearUnresolvedFollowTailErrorUntilTailRecovered() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-02-large.md")
        // Build a large (>2 MiB) file with UTF-8 BOM + valid ASCII head and a NUL byte in the tail.
        var data = Data([0xEF, 0xBB, 0xBF])
        let headBytes = Data(repeating: 0x61, count: 3 * 1024 * 1024)
        data.append(headBytes)
        data.append(0x00)
        try data.write(to: fileURL, options: .atomic)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let loadExp = expectation(description: "prepare large head")
        vc.preparePreviewOfFile(at: fileURL) { _ in loadExp.fulfill() }
        wait(for: [loadExp], timeout: 5.0)
        vc.markCommittedVisibleRenderForTesting()
        vc.setWebViewLoadedForTesting(true)

        // Start Follow -> forced tail read fails on undecodable tail -> Follow stops and reload notice appears.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil {
            !vc.isFollowEnabledForTesting &&
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload })
        })

        // Drive multiple normal poll ticks while Follow is off.
        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        XCTAssertTrue(
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload }),
            "Automatic head polls must NOT clear an unresolved Follow tail failure notice"
        )
        XCTAssertFalse(vc.isWebViewHiddenForTesting, "Usable head preview must remain visible")

        // Now repair the tail and restart Follow -> valid tail read must succeed and clear the reload notice.
        var repairedData = Data([0xEF, 0xBB, 0xBF])
        repairedData.append(headBytes)
        repairedData.append(Data("\n## Repaired Valid Tail\n".utf8))
        try repairedData.write(to: fileURL, options: .atomic)
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil {
            vc.isFollowEnabledForTesting &&
            !vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload })
        })
    }

    // MARK: - Q16-03

    func testQ16_03_ExhaustedTailResamplingStopsFollowSettlesSearchAndSurfacesPersistentIncident() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-03.md")
        try "# Initial Good Render\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let rev = try PreviewFileReader.revision(at: fileURL)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        let loadExp = expectation(description: "initial prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in loadExp.fulfill() }
        wait(for: [loadExp], timeout: 5.0)
        vc.markCommittedVisibleRenderForTesting()
        vc.setWebViewLoadedForTesting(true)

        let countLock = NSLock()
        var tailReadCalls = 0
        var unexpectedHeadCalls = 0
        var secondTailReached = false
        let releaseSecondTail = DispatchSemaphore(value: 0)
        defer { releaseSecondTail.signal() }

        let readCount: () -> Int = {
            countLock.lock(); defer { countLock.unlock() }
            return tailReadCalls
        }
        let headCount: () -> Int = {
            countLock.lock(); defer { countLock.unlock() }
            return unexpectedHeadCalls
        }
        let hasReachedSecondTail: () -> Bool = {
            countLock.lock(); defer { countLock.unlock() }
            return secondTailReached
        }

        vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
            guard following else {
                countLock.lock(); unexpectedHeadCalls += 1; countLock.unlock()
                throw CocoaError(.fileReadUnknown)
            }
            countLock.lock()
            tailReadCalls += 1
            let attempt = tailReadCalls
            if attempt == 2 {
                secondTailReached = true
            }
            countLock.unlock()
            if attempt == 2 {
                _ = releaseSecondTail.wait(timeout: .now() + 5)
            }
            return PreviewFileReader.Snapshot(
                content: "",
                isTruncated: false,
                revision: rev,
                changedDuringRead: true,
                tailTruncatedOrReplaced: true
            )
        }
        var searchOpenCalls = 0
        vc.searchDocumentOpener = { _, cb in
            searchOpenCalls += 1
            cb(true)
        }

        // Start Follow -> 1st tail read sees tailTruncatedOrReplaced, schedules 2nd tail read and holds inside it (Q17-16).
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { hasReachedSecondTail() })

        // Queue Find while the 2nd tail read is STILL active -> must wait on unstable tail without launching host!
        vc.triggerSearchRequestForTesting()
        XCTAssertEqual(searchOpenCalls, 0)

        // Release 2nd tail read -> 3rd tail read exhausts resamples, stops Follow, settles queued Find with .search + .reload notices!
        releaseSecondTail.signal()
        XCTAssertTrue(waitUntil {
            readCount() >= 3 &&
            !vc.isFollowEnabledForTesting &&
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .search }) &&
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .reload })
        })
        XCTAssertEqual(readCount(), 3, "Initial tail read + 2 resamples must exhaust at 3 tail attempts")
        XCTAssertEqual(headCount(), 0, "Tail exhaustion path must not issue accidental head reads")
        XCTAssertEqual(searchOpenCalls, 0, "Unstable exhausted resample must not launch search on an unverified size")

        // Next ordinary poll tick during backoff must NOT immediately start another burst.
        vc.triggerFollowPollTickForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(readCount(), 3, "Backoff must prevent an immediate new resample burst")
        XCTAssertEqual(searchOpenCalls, 0)
    }

    // MARK: - Q16-04

    func testQ16_04_FallbackPollRunsWhileOpenDescriptorStallsAndLateStartupCannotRegressBaseline() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-04.md")
        try "# Version 1\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let rev1 = try XCTUnwrap(BoundedFileReader.revision(at: fileURL))

        let openEntered = expectation(description: "openDescriptor entered")
        let releaseOpen = DispatchSemaphore(value: 0)
        let fakeFD: Int32 = 9164
        let closedLock = NSLock()
        var closedFDs: [Int32] = []
        var initialCallbacks = 0
        var polledRevisions: [BoundedFileReader.FileRevisionSnapshot] = []

        let monitor = HostFileMonitor(
            startupTimeout: 0.1,
            revisionProvider: { url in
                BoundedFileReader.revision(at: url)
            },
            openDescriptor: { _ in
                openEntered.fulfill()
                _ = releaseOpen.wait(timeout: .now() + 5)
                return fakeFD
            },
            closeDescriptor: { fd in
                closedLock.lock()
                closedFDs.append(fd)
                closedLock.unlock()
            }
        )
        defer { monitor.stop() }

        monitor.start(
            url: fileURL,
            pollingInterval: 0.1,
            isStillActive: { true },
            onInitialRevision: { _ in initialCallbacks += 1 },
            onPollRevision: { rev in polledRevisions.append(rev) },
            onWriteEvent: {},
            onRenameOrDelete: {}
        )
        wait(for: [openEntered], timeout: 3.0)

        // Update file on disk BEFORE openDescriptor ever unblocks.
        try "# Version 2 updated while openDescriptor stalled\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let rev2 = try XCTUnwrap(BoundedFileReader.revision(at: fileURL))
        XCTAssertNotEqual(rev1, rev2)

        // Fallback poll MUST deliver rev2 on the separate poll queue while openDescriptor is still blocked!
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            polledRevisions.contains(rev2) && monitor.lastObservedDiskRevision == rev2
        }, "Fallback polling must observe changed revision while openDescriptor is stalled")

        // Now unblock the stalled openDescriptor: obsolete fd must be closed and stale rev1 must not regress baseline.
        releaseOpen.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            closedLock.lock(); defer { closedLock.unlock() }
            return closedFDs.contains(fakeFD)
        }, "Late stalled descriptor must be closed once fallback owns monitoring")
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(initialCallbacks, 0, "Stale pre-stall initial revision must not fire after fallback took over")
        XCTAssertEqual(monitor.lastObservedDiskRevision, rev2, "Late startup must not regress lastObservedDiskRevision to rev1")
    }

    // MARK: - Q16-05 / H16-12

    func testQ16_05_PendingMoveClassifierCannotUndoClearMenuOrReorderNewerOpen() {
        let defaults = makeIsolatedDefaults()
        let history = RecentDocumentHistory(defaults: defaults, limit: 10)
        let docA = isolation.rootDirectory.appendingPathComponent("a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("b.md")
        let docC = isolation.rootDirectory.appendingPathComponent("c.md")
        history.record(docA)

        // Part 1: Clear Menu while rename classifier is paused -> late true must leave history empty.
        let entered1 = expectation(description: "classifier entered 1")
        let release1 = DispatchSemaphore(value: 0)
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            entered1.fulfill()
            _ = release1.wait(timeout: .now() + 5)
            return true
        }
        let done1 = expectation(description: "rename 1 done")
        history.recordMountedDocumentURLChange(from: docA, to: docB) { done1.fulfill() }
        wait(for: [entered1], timeout: 3.0)

        history.clear()
        XCTAssertTrue(history.urls.isEmpty)
        release1.signal()
        wait(for: [done1], timeout: 3.0)
        XCTAssertTrue(history.urls.isEmpty, "Late positive move classification must not resurrect entry after Clear Menu")

        // Part 2: Intervening open of docC while A -> B classifier is paused -> docC stays on top, docA removed.
        history.record(docA)
        let entered2 = expectation(description: "classifier entered 2")
        let release2 = DispatchSemaphore(value: 0)
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            entered2.fulfill()
            _ = release2.wait(timeout: .now() + 5)
            return true
        }
        let done2 = expectation(description: "rename 2 done")
        history.recordMountedDocumentURLChange(from: docA, to: docB) { done2.fulfill() }
        wait(for: [entered2], timeout: 3.0)

        history.record(docC)
        release2.signal()
        wait(for: [done2], timeout: 3.0)
        XCTAssertEqual(
            history.urls.map { $0.standardizedFileURL.path },
            [docC.standardizedFileURL.path, docB.standardizedFileURL.path],
            "Late rename removal must preserve newer document C at top and remove A in place"
        )
    }

    // MARK: - Q16-06


    // MARK: - Q16-07


    // MARK: - Q16-08

    func testQ16_08_DiagnosticHistoryTimeoutPreservesConfirmedPreferenceSave() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("q16-08-prefs.plist")
        let historyURL = isolation.rootDirectory.appendingPathComponent("q16-08-history.json")
        let sharedStore = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false)
        let history = SettingsHistoryStore(fileURL: historyURL)

        let historyBlockEntered = expectation(description: "history write entered")
        let releaseHistory = DispatchSemaphore(value: 0)
        history.beforeWriteForTesting = {
            historyBlockEntered.fulfill()
            _ = releaseHistory.wait(timeout: .now() + 5)
        }

        let prefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: history,
            reportSaveFailures: true
        )
        prefs.uiLanguage = "de"

        var results: [AppearancePreference.SharedPreferenceFlushResult] = []
        let flushDone = expectation(description: "flush settled")
        prefs.flushSharedPreferencesDetailedAsync(timeout: 0.15) { res in
            results.append(res)
            flushDone.fulfill()
        }
        wait(for: [historyBlockEntered], timeout: 3.0)
        wait(for: [flushDone], timeout: 3.0)
        releaseHistory.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(results.count, 1, "Flush completion must fire exactly once")
        XCTAssertEqual(results.first?.preferencesSaved, true, "Confirmed preference save must be preserved when history times out")
        XCTAssertEqual(results.first?.historySaved, false, "Stalled history must be reported as unsaved")
    }

    // MARK: - Q16-09

    func testQ16_09_SlowLocalLinkDoesNotStallUnrelatedHTTPSLinkAndTimesOutBoundedly() throws {
        let docA = isolation.rootDirectory.appendingPathComponent("docA.md")
        let docB = isolation.rootDirectory.appendingPathComponent("docB.md")
        try "# A".write(to: docA, atomically: true, encoding: .utf8)
        try "# B".write(to: docB, atomically: true, encoding: .utf8)

        let localProbeEntered = expectation(description: "local exists probe entered")
        let releaseLocalProbe = DispatchSemaphore(value: 0)
        LinkNavigation.localProbeTimeoutForTesting = 0.25
        LinkNavigation.localFileExistsForTesting = { path in
            if path.hasSuffix("slow-local.md") {
                localProbeEntered.fulfill()
                _ = releaseLocalProbe.wait(timeout: .now() + 5)
                return true
            }
            return FileManager.default.fileExists(atPath: path)
        }

        var localRoutes: [LinkDestinationRoute] = []
        let localSettled = expectation(description: "local link timed out")
        LinkNavigation.routeHrefAsync("slow-local.md", relativeTo: docA) { route in
            localRoutes.append(route)
            localSettled.fulfill()
        }
        wait(for: [localProbeEntered], timeout: 3.0)

        // While the local link is stalled, click an HTTPS link in another window -> must resolve immediately!
        var externalRoute: LinkDestinationRoute?
        let externalSettled = expectation(description: "https link resolved immediately")
        LinkNavigation.routeHrefAsync("https://example.org/docs", relativeTo: docB) { route in
            externalRoute = route
            externalSettled.fulfill()
        }
        wait(for: [externalSettled], timeout: 0.5)
        XCTAssertEqual(externalRoute, .externalURL(URL(string: "https://example.org/docs")!))

        // Wait for the stalled local link to settle once with `.localProbeTimedOut`.
        wait(for: [localSettled], timeout: 3.0)
        XCTAssertEqual(localRoutes, [.localProbeTimedOut("slow-local.md")])

        // Unblock the stalled local probe -> must NOT emit a second/late completion.
        releaseLocalProbe.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(localRoutes.count, 1, "Late local probe return must be suppressed after timeout")
    }

    // MARK: - Q16-10

    func testQ16_10_RepeatedFollowStatusProbeFailuresSuspendFollowAndSurfaceNotice() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-10.md")
        try "# Live Log\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let loadExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in loadExp.fulfill() }
        wait(for: [loadExp], timeout: 5.0)
        vc.markCommittedVisibleRenderForTesting()
        vc.setWebViewLoadedForTesting(true)
        vc.followStatusPollTimeoutForTesting = 0.05

        vc.startFollowingForTesting()
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        // 1. Single timeout followed by a valid reply keeps Follow active without notice.
        var mode = "timeout"
        vc.evalScriptRunnerForTesting = { _, cb in
            if mode == "timeout" {
                // Intentionally never reply -> triggers watchdog timeout.
            } else if mode == "ok" {
                cb(["paused": false, "selected": false, "copying": false], nil)
            } else {
                cb(nil, NSError(domain: "WKErrorDomain", code: 4))
            }
        }

        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { !vc.isFollowPollBusyForTesting })
        XCTAssertTrue(vc.isFollowEnabledForTesting, "Single transient timeout must keep Follow active")

        mode = "ok"
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { !vc.isFollowPollBusyForTesting })
        XCTAssertTrue(vc.isFollowEnabledForTesting)

        // 2. Three consecutive immediate errors must suspend Follow and attach a persistent .renderer notice.
        mode = "error"
        for _ in 0..<3 {
            vc.triggerFollowPollTickForTesting()
            XCTAssertTrue(waitUntil { !vc.isFollowPollBusyForTesting })
        }
        XCTAssertFalse(vc.isFollowEnabledForTesting, "Repeated status probe failures must suspend Follow")
        XCTAssertTrue(
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .renderer }),
            "Suspending Follow after repeated status failures must surface a persistent renderer reload notice"
        )
    }

    // MARK: - Q16-11


    // MARK: - Q16-12


    // MARK: - Q16-13

    func testQ16_13_VisibleQuickLookCopyButtonFollowsCommittedRenderPreferenceUntilReload() throws {
        let prefsURL = isolation.rootDirectory.appendingPathComponent("q16-13-prefs.plist")
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-13.md")
        try "```swift\nprint(42)\n```\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController(storeURL: prefsURL)
        defer { vc.viewWillDisappear() }
        vc.appearancePreferences.showCopyButtons = true
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        let firstRender = expectation(description: "first render")
        vc.triggerManualReloadForTesting { _ in firstRender.fulfill() }
        wait(for: [firstRender], timeout: 5.0)
        XCTAssertTrue(vc.effectiveBlockCopyEnabledForTesting)

        // Toggle showCopyButtons OFF externally while preview stays mounted.
        vc.appearancePreferences.showCopyButtons = false
        XCTAssertTrue(vc.effectiveBlockCopyEnabledForTesting, "Still-visible copy buttons must keep working until Reload")
        let pb = makeDisposablePasteboard(prefix: "com.flux.r16.q16-13")
        let acceptedBeforeReload = vc.handleBlockCopyBodyForTesting([
            "id": "1",
            "generation": vc.currentCopyGenerationForTesting,
            "text": "print(42)",
        ], pasteboard: pb)
        XCTAssertTrue(acceptedBeforeReload)
        XCTAssertEqual(pb.string(forType: .string), "print(42)")

        // Compact mode must still exclude copy buttons immediately.
        vc.setPreviewModeForTesting(.compact)
        XCTAssertFalse(vc.effectiveBlockCopyEnabledForTesting)
        vc.setPreviewModeForTesting(.expanded)
        XCTAssertTrue(vc.effectiveBlockCopyEnabledForTesting)

        // After Reload, the new preference takes effect and blockCopy is disabled.
        let secondRender = expectation(description: "second render")
        vc.triggerManualReloadForTesting { _ in secondRender.fulfill() }
        wait(for: [secondRender], timeout: 5.0)
        XCTAssertFalse(vc.effectiveBlockCopyEnabledForTesting, "After Reload, disabled showCopyButtons must take effect")
        let acceptedAfterReload = vc.handleBlockCopyBodyForTesting([
            "id": "2",
            "generation": vc.currentCopyGenerationForTesting,
            "text": "should not copy",
        ], pasteboard: pb)
        XCTAssertFalse(acceptedAfterReload)
    }

    // MARK: - Q16-14

    func testQ16_14_LateSearchLaunchSuccessCannotDismissNewerOversizedSearchFailure() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q16-14.md")
        try "# Small initially\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        let prepExp = expectation(description: "prepare small")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)

        var firstSearchCompletion: ((Bool) -> Void)?
        vc.searchDocumentOpener = { _, cb in
            firstSearchCompletion = cb
        }

        // First search launches host opener and waits.
        vc.triggerSearchRequestForTesting()
        XCTAssertNotNil(firstSearchCompletion)

        // Reload observes stable size > 32 MiB.
        let bigFile = isolation.rootDirectory.appendingPathComponent("q16-14-big.md")
        FileManager.default.createFile(atPath: bigFile.path, contents: Data("# Huge file head\n".utf8))
        let fh = try FileHandle(forWritingTo: bigFile)
        try fh.truncate(atOffset: UInt64(BoundedFileReader.documentLimit + 4096))
        try fh.close()
        let bigRev = try PreviewFileReader.revision(at: bigFile)
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Huge file head\n",
                isTruncated: true,
                revision: bigRev,
                changedDuringRead: false
            )
        }
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let reloadExp = expectation(description: "reload huge")
        vc.triggerManualReloadForTesting { _ in reloadExp.fulfill() }
        wait(for: [reloadExp], timeout: 5.0)

        // Second search hits local size-limit rejection BEFORE first opener returns.
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .search }))
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            vc.lastToastHintForTesting == ErrorFeedback.text(PreviewLimitNotice.revealGuidance)
        })

        // First opener now returns success late -> must NOT clear the newer oversized search notice or toast!
        firstSearchCompletion?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(
            vc.view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .search }),
            "Late success from superseded search launch must not dismiss newer local size-limit failure notice"
        )
        XCTAssertEqual(
            vc.lastToastHintForTesting,
            ErrorFeedback.text(PreviewLimitNotice.revealGuidance),
            "Late success from superseded search launch must not dismiss newer toast"
        )
    }

    // MARK: - Q16-15

    func testQ16_15_DiagramSaveHandoffOutcomesRecordDiagramExportWithDistinctGuidanceAndCopyPNG() {
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let webView = WKWebView(frame: hostView.bounds)
        let pb = makeDisposablePasteboard(prefix: "com.flux.r16.q16-15")
        let bridge = DiagramExportBridge(pasteboard: pb)
        let gen = UUID().uuidString
        let fileURL = isolation.rootDirectory.appendingPathComponent("diagram.md")

        var replies: [String] = []
        bridge.replyObserver = { _, _, status in replies.append(status) }

        // 1. Confirmed launch -> replies "openApp" with no failure notice.
        bridge.openForReadingWithOutcome = { _, cb in cb(.confirmed) }
        bridge.handleRequest(
            DiagramExportRequest(id: "1", generation: gen, action: "png", svg: "<svg></svg>"),
            webView: webView,
            generation: gen,
            fileURL: fileURL,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertEqual(replies.last, "openApp")
        XCTAssertTrue(hostView.subviews.compactMap({ $0 as? IncidentNotice }).isEmpty)

        // 2. Refused launch (.failed) -> .diagramExport incident + refusal guidance + Copy PNG recovery.
        bridge.openForReadingWithOutcome = { _, cb in cb(.failed) }
        bridge.handleRequest(
            DiagramExportRequest(id: "2", generation: gen, action: "png", svg: "<svg></svg>"),
            webView: webView,
            generation: gen,
            fileURL: fileURL,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertEqual(replies.last, "failed")
        let refusedNotice = hostView.subviews.compactMap({ $0 as? IncidentNotice }).last
        XCTAssertEqual(refusedNotice?.failureKind, .diagramExport)
        XCTAssertTrue(
            refusedNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains("Could not open this document in FluxMarkdown to save the diagram") }) == true
        )
        XCTAssertFalse(
            refusedNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains("relative to the document") }) == true,
            "Diagram handoff failure must never show link-path troubleshooting copy"
        )

        // 3. Timed-out launch (.unconfirmedTimeout) -> .diagramExport incident + distinct unconfirmed guidance.
        bridge.openForReadingWithOutcome = { _, cb in cb(.unconfirmedTimeout) }
        bridge.handleRequest(
            DiagramExportRequest(id: "3", generation: gen, action: "svg", svg: "<svg></svg>"),
            webView: webView,
            generation: gen,
            fileURL: fileURL,
            quickLook: true,
            canOpenInHostApp: true,
            noticeHostView: hostView,
            isCurrent: { true },
            reload: {}
        )
        XCTAssertEqual(replies.last, "failed")
        let timeoutNotice = hostView.subviews.compactMap({ $0 as? IncidentNotice }).last
        XCTAssertEqual(timeoutNotice?.failureKind, .diagramExport)
        XCTAssertTrue(
            timeoutNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains("did not confirm opening this document in time to save the diagram") }) == true
        )
    }

    // MARK: - Q16-16


    // MARK: - Q16-17

    func testQ16_17_OversizedPreviewLocalLinkUsesRevealGuidanceWithoutMainAppHint() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q16-17-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Oversized (>32 MiB) readable UTF-8 file: local link must show revealGuidance in both notice AND toast.
        let oversizedURL = dir.appendingPathComponent("huge.md")
        let header = Data("# Big doc\n[other](other.md)\n".utf8)
        let block = Data(repeating: 0x61, count: 1024 * 1024)
        FileManager.default.createFile(atPath: oversizedURL.path, contents: header)
        let fh = try FileHandle(forWritingTo: oversizedURL)
        _ = try fh.seekToEnd()
        // Write 3 MiB valid UTF-8 at start (past 2 MiB preview window) then pad to >32 MiB.
        for _ in 0..<3 { try fh.write(contentsOf: block) }
        try fh.truncate(atOffset: UInt64(BoundedFileReader.documentLimit) + 4096)
        try fh.close()

        let vcBig = makeIsolatedController()
        defer { vcBig.viewWillDisappear() }
        let bigPrep = expectation(description: "prepare oversized")
        vcBig.preparePreviewOfFile(at: oversizedURL) { _ in bigPrep.fulfill() }
        wait(for: [bigPrep], timeout: 5.0)

        for locale in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            LocalizationManager.apply(languageCode: locale)
            vcBig.triggerLinkClickForTesting("other.md")
            let expectedReveal = ErrorFeedback.text(PreviewLimitNotice.revealGuidance)
            XCTAssertTrue(
                waitUntil(timeout: 2.0) { vcBig.lastToastHintForTesting == expectedReveal },
                "Locale \(locale) oversized link toast must use Reveal guidance rather than main-app hint, got: \(String(describing: vcBig.lastToastHintForTesting))"
            )
            let linkNotice = vcBig.view.subviews.compactMap({ $0 as? IncidentNotice }).last { $0.failureKind == .link }
            XCTAssertNotNil(linkNotice)
            XCTAssertTrue(
                linkNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains(expectedReveal) }) == true,
                "Locale \(locale) oversized link notice must display Reveal guidance"
            )
        }

        // 2. Ordinary small file: explains Quick Look local-link limitation and offers main app.
        LocalizationManager.apply(languageCode: "en")
        let smallURL = dir.appendingPathComponent("small.md")
        try "# Small doc\n[other](other.md)\n".write(to: smallURL, atomically: true, encoding: .utf8)
        let vcSmall = makeIsolatedController()
        defer { vcSmall.viewWillDisappear() }
        let smallPrep = expectation(description: "prepare small")
        vcSmall.preparePreviewOfFile(at: smallURL) { _ in smallPrep.fulfill() }
        wait(for: [smallPrep], timeout: 5.0)

        vcSmall.triggerLinkClickForTesting("other.md")
        XCTAssertTrue(waitUntil(timeout: 2.0) { vcSmall.lastToastHintForTesting?.contains("Open in FluxMarkdown") == true })
        let smallNotice = vcSmall.view.subviews.compactMap({ $0 as? IncidentNotice }).last { $0.failureKind == .link }
        XCTAssertTrue(
            smallNotice?.allTextFieldStringsForTesting.contains(where: { $0.contains("QuickLook preview does not support link navigation") }) == true
        )
    }
}
