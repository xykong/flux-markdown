import AppKit
import Foundation
import WebKit
import XCTest

final class Round53SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r53-ql-shared")
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesStalledForTesting = nil
    }

    override func tearDown() {
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesStalledForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeIsolatedController() -> PreviewViewController {
        let vc = PreviewViewController()
        vc.appearancePreferences = isolation.preference
        return vc
    }

    private final class MockSchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        private let lock = NSLock()
        var receivedData = Data()
        private var _finished = false
        private var _error: Error?
        var finished: Bool { lock.lock(); defer { lock.unlock() }; return _finished }
        var error: Error? { lock.lock(); defer { lock.unlock() }; return _error }
        init(url: URL) { self.request = URLRequest(url: url) }
        func didReceive(_ response: URLResponse) {}
        func didReceive(_ data: Data) { lock.lock(); receivedData.append(data); lock.unlock() }
        func didFinish() { lock.lock(); _finished = true; lock.unlock() }
        func didFailWithError(_ error: Error) { lock.lock(); _error = error; lock.unlock() }
    }

    // MARK: - F-01 (P1) & F-02 (P2): Non-blocking restoration writes + bounded handoff + durable removal verification

    func testF01_And_F02_RestorationWritesAvoidMainThreadSyncAndVerifyPostRemovalDurability() throws {
        let suite = "FluxMarkdown.R53F01.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let docA = isolation.rootDirectory.appendingPathComponent("a.md")
        let docB = isolation.rootDirectory.appendingPathComponent("b.md")
        try "# A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: docB, atomically: true, encoding: .utf8)

        let manager = UpdateRestorationManager(store: defaults)
        let releaseSync = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { releaseSync.signal() } }
        let syncEntered = DispatchSemaphore(value: 0)
        var syncOnMain = false
        var blockSync = true
        let lock = NSLock()

        manager.persistenceSynchronizeForTesting = {
            if Thread.isMainThread {
                lock.lock(); syncOnMain = true; lock.unlock()
            }
            syncEntered.signal()
            lock.lock(); let shouldBlock = blockSync; lock.unlock()
            if shouldBlock {
                _ = releaseSync.wait(timeout: .now() + 5.0)
            }
            return true
        }

        // F-01: saveLastOpenedFile / handleMountedDocumentURLChange / clearLastOpenedFile / markUpdatePending
        // must return immediately on main thread even when preferences sync is stalled!
        let t0 = Date()
        manager.saveLastOpenedFile(url: docA)
        manager.handleMountedDocumentURLChange(from: docA, to: docB, isActiveWindow: true)
        manager.markUpdatePending()
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 0.1, "F-01: Main-thread restoration mutations must never block on stalled synchronize()")
        XCTAssertEqual(syncEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(manager.getLastOpenedFile()?.path, docB.path)
        XCTAssertTrue(manager.isUpdatePending())

        // Bounded Sparkle handoff returns false within deadline when cfprefsd is stalled instead of freezing!
        manager.handoffCommitTimeoutForTesting = 0.06
        let ht0 = Date()
        let handoffResult = manager.commitUpdateHandoff(activeURL: docB)
        XCTAssertFalse(handoffResult, "F-01: Stalled handoff must fail boundedly instead of hanging")
        XCTAssertLessThan(Date().timeIntervalSince(ht0), 0.5)

        lock.lock(); blockSync = false; lock.unlock()
        for _ in 0..<8 { releaseSync.signal() }
        XCTAssertTrue(manager.waitForPendingPersistenceForTesting(timeout: 2.0))
        XCTAssertTrue(manager.commitUpdateHandoff(activeURL: docB), "F-01: Healthy handoff commits atomically")
        XCTAssertFalse(syncOnMain, "F-01: Persistence synchronize must never execute on main thread")

        // F-02: Post-removal durability sync failure must report .syncFailed and preserve pendingUpdate!
        final class MockOpener: DocumentOpening {
            var opened: [URL] = []
            func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
                opened.append(url)
                completionHandler(nil, false, nil)
            }
            func openDocument(_ sender: Any?) {}
        }
        let opener = MockOpener()
        var outcomes: [UpdateRestorationManager.PendingConsumptionOutcome] = []
        manager.pendingSynchronizeForTesting = { true }
        manager.pendingPostRemovalSynchronizeForTesting = { false }
        manager.pendingConsumptionOutcomeForTesting = { outcomes.append($0) }

        manager.restoreLastOpenedFile(controller: opener, delay: 0.01)
        XCTAssertTrue(waitUntil(timeout: 2.0) { outcomes == [.syncFailed] },
                      "F-02: Post-removal sync failure must report .syncFailed, got \(outcomes)")
        XCTAssertTrue(manager.isUpdatePending(), "F-02: Failed post-removal sync must restore pendingUpdate marker")
        XCTAssertTrue(opener.opened.isEmpty)

        // When post-removal sync succeeds, marker is durably consumed and document opens once.
        outcomes.removeAll()
        manager.pendingPostRemovalSynchronizeForTesting = { true }
        manager.restoreLastOpenedFile(controller: opener, delay: 0.01)
        XCTAssertTrue(waitUntil(timeout: 2.0) { opener.opened == [docB] })
        XCTAssertEqual(outcomes, [.scheduled(docB.path)])
        XCTAssertFalse(manager.isUpdatePending())
    }

    // MARK: - F-03 (P2): Transient preference bootstrap failure retries and records normal startup upon recovery

    func testF03_TransientBootstrapFailureRetriesAndStartsAuthoritativeSessionOnRecovery() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f03-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let prefsURL = dir.appendingPathComponent("prefs.plist")
        try (["preferredAppearanceMode": "dark", "uiLanguage": "de"] as NSDictionary).write(to: prefsURL, atomically: true)
        let historyURL = dir.appendingPathComponent("history.json")
        let history = SettingsHistoryStore(fileURL: historyURL, appVersion: "1.99.999")

        let store = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: true)
        let attemptsLock = NSLock()
        var readAttempts = 0
        store.diskDataReaderForTesting = { url in
            attemptsLock.lock()
            readAttempts += 1
            let attempt = readAttempts
            attemptsLock.unlock()
            if attempt == 1 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try Data(contentsOf: url)
        }

        let suite = "FluxMarkdown.R53F03.\(UUID().uuidString)"
        let localDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { localDefaults.removePersistentDomain(forName: suite) }

        let pref = AppearancePreference(
            sharedStore: store,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            history: history,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false
        )
        pref.applyLocalLanguage = { _ in }
        pref.maxBootstrapTransientRetriesForTesting = 3
        pref.bootstrapTransientRetryDelayForTesting = 0.03

        pref.startDiagnosticSession(environment: ["appVersion": "1.99.999", "languagePreference": "system"])
        var completed = false
        pref.startAsyncHostBootstrap(migrateFromAppGroup: false) {
            completed = true
        }

        XCTAssertTrue(waitUntil(timeout: 3.0) { completed }, "F-03: Bootstrap must retry transient EIO and settle on recovery")
        XCTAssertTrue(pref.hasAuthoritativeDiskSnapshot)
        XCTAssertEqual(pref.currentMode, .dark)
        history.flush()
        let snap = history.snapshot()
        XCTAssertEqual(snap.startups.count, 1)
        XCTAssertNotEqual(snap.startups.first?.environment["preferencesState"], "unavailable",
                          "F-03: Recovered transient startup must record normal startup session, not permanent unavailable")
        XCTAssertEqual(snap.startups.first?.environment["languagePreference"], "de")
    }

    // MARK: - F-04 (P1): RendererBundleSchemeHandler isolates timed-out reads and serves healthy assets

    func testF04_RendererBundleSchemeHandlerQuarantinesStalledReadsAndServesHealthyAssets() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f04-bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<4 {
            try Data("hung-\(i)".utf8).write(to: dir.appendingPathComponent("hung-\(i).js"))
        }
        try Data("<html>ok</html>".utf8).write(to: dir.appendingPathComponent("index.html"))

        let pool = RendererBundleSchemeHandler.BundleReadAdmissionPool(maxConcurrent: 4, maxStalledTotal: 4)
        let releaseHung = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { releaseHung.signal() } }

        let handler = RendererBundleSchemeHandler(rootDirectory: dir)
        handler.admissionPoolForTesting = pool
        handler.readTimeoutForTesting = 0.06
        handler.fileReaderForTesting = { url, _ in
            if url.lastPathComponent.hasPrefix("hung-") {
                _ = releaseHung.wait(timeout: .now() + 5.0)
            }
            return try Data(contentsOf: url)
        }

        let webView = WKWebView(frame: .zero)
        var hungTasks: [MockSchemeTask] = []
        for i in 0..<4 {
            let t = MockSchemeTask(url: RendererBundleSchemeHandler.rendererURL(for: "hung-\(i).js"))
            hungTasks.append(t)
            handler.webView(webView, start: t)
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { hungTasks.allSatisfy { $0.error != nil } })
        XCTAssertEqual(pool.countsForTesting.stalled, 4)

        // Healthy index.html on a second handler sharing the SAME pool must still succeed immediately!
        let handler2 = RendererBundleSchemeHandler(rootDirectory: dir)
        handler2.admissionPoolForTesting = pool
        handler2.readTimeoutForTesting = 1.0
        handler2.fileReaderForTesting = { url, _ in try Data(contentsOf: url) }
        let healthyTask = MockSchemeTask(url: RendererBundleSchemeHandler.rendererURL(for: "index.html"))
        handler2.webView(webView, start: healthyTask)

        XCTAssertTrue(waitUntil(timeout: 2.0) { healthyTask.finished || healthyTask.error != nil })
        XCTAssertNil(healthyTask.error, "F-04: Healthy bundle asset must not starve behind 4 stalled bundle reads")
        XCTAssertEqual(healthyTask.receivedData, Data("<html>ok</html>".utf8))

        for _ in 0..<8 { releaseHung.signal() }
        XCTAssertTrue(waitUntil(timeout: 2.0) { pool.countsForTesting.stalled == 0 })
    }

    // MARK: - F-05 (P1): LocalSchemeHandler enforces global stalled ceiling across WebView rebuilds

    func testF05_LocalSchemeHandlerEnforcesGlobalPoolAcrossHandlerRebuildsAndServesHealthyPath() throws {
        let rawDir = isolation.rootDirectory.appendingPathComponent("f05-local", isDirectory: true)
        try FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
        let dir = rawDir.standardizedFileURL.resolvingSymlinksInPath()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        func makeAuth(_ file: URL) throws -> AuthorizedLocalResource {
            let st = try BoundedFileReader.statSecureNoFollow(relativeTo: dir, relativeComponents: [file.lastPathComponent])
            return AuthorizedLocalResource(
                canonicalURL: file,
                trustedRootURL: dir,
                relativeComponents: [file.lastPathComponent],
                identity: st.identity,
                rootIdentity: st.rootIdentity,
                size: st.size,
                mimeType: "image/png",
                modifiedSec: st.stat.st_mtimespec.tv_sec,
                modifiedNsec: st.stat.st_mtimespec.tv_nsec,
                changedSec: st.stat.st_ctimespec.tv_sec,
                changedNsec: st.stat.st_ctimespec.tv_nsec
            )
        }

        let hungFile = dir.appendingPathComponent("stalled.png")
        try png.write(to: hungFile)
        let hungRes = try makeAuth(hungFile)
        let healthyFile = dir.appendingPathComponent("healthy.png")
        try png.write(to: healthyFile)
        let healthyRes = try makeAuth(healthyFile)

        let globalPool = LocalSchemePhysicalReadPool(maxConcurrent: 2, maxStalledTotal: 4)
        let releaseHung = DispatchSemaphore(value: 0)
        defer { for _ in 0..<12 { releaseHung.signal() } }
        let readLock = NSLock()
        var physicalHungStarts = 0

        let webView = WKWebView(frame: .zero)
        func schemeURL(_ f: URL) -> URL {
            var c = URLComponents()
            c.scheme = "local-md"
            c.host = ""
            c.path = f.path
            return c.url!
        }

        // Rebuild 6 separate handler instances targeting the same hung image -> global stalled cap (4) stops unbounded accumulation!
        for _ in 0..<6 {
            let h = LocalSchemeHandler()
            h.physicalPoolForTesting = globalPool
            h.readTimeoutForTesting = 0.05
            h.readResourceOverride = { _, _, _ in
                readLock.lock(); physicalHungStarts += 1; readLock.unlock()
                _ = releaseHung.wait(timeout: .now() + 5.0)
                return png
            }
            h.setAuthorizedResources([hungRes], baseDirectory: dir)
            let t = MockSchemeTask(url: schemeURL(hungFile))
            h.webView(webView, start: t)
            XCTAssertTrue(waitUntil(timeout: 2.0) { t.error != nil })
            h.invalidateResources()
        }
        readLock.lock()
        let observedStarts = physicalHungStarts
        readLock.unlock()
        XCTAssertLessThanOrEqual(observedStarts, 4, "F-05: Repeated handler rebuilds must share global stalled ceiling instead of spawning unbounded workers")
        XCTAssertEqual(globalPool.counts.stalled, observedStarts)

        // Meanwhile a rebuilt handler for an UNRELATED healthy image must succeed immediately on the reserve lane!
        let healthyHandler = LocalSchemeHandler()
        healthyHandler.physicalPoolForTesting = globalPool
        healthyHandler.readTimeoutForTesting = 1.0
        healthyHandler.readResourceOverride = { _, _, _ in png }
        healthyHandler.setAuthorizedResources([healthyRes], baseDirectory: dir)
        let healthyTask = MockSchemeTask(url: schemeURL(healthyFile))
        healthyHandler.webView(webView, start: healthyTask)
        XCTAssertTrue(waitUntil(timeout: 2.0) { healthyTask.finished || healthyTask.error != nil })
        XCTAssertNil(healthyTask.error, "F-05: Healthy image on rebuilt handler must succeed via global reserve lane")
        XCTAssertEqual(healthyTask.receivedData, png)

        for _ in 0..<12 { releaseHung.signal() }
        XCTAssertTrue(waitUntil(timeout: 2.0) { globalPool.counts.stalled == 0 })
    }

    // MARK: - F-06 (P2): PhysicalReloadSlotTracker quarantines 4 timed-out reloads so healthy 5th succeeds

    func testF06_PhysicalReloadSlotTrackerQuarantinesFourTimedOutSlotsAndAdmitsHealthyFifth() throws {
        let tracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 4, maxPerPathSlots: 1, maxStalledTotal: 4)
        var tokens: [PreviewViewController.PhysicalReloadSlotTracker.SlotToken] = []
        for i in 0..<4 {
            let tok = try XCTUnwrap(tracker.tryAcquireToken(pathKey: "/stalled/\(i).md"))
            tokens.append(tok)
        }
        XCTAssertNil(tracker.tryAcquireToken(pathKey: "/healthy/doc5.md"))

        // Timeout all 4 stalled paths -> quarantine saturated at 4, healthy 5th still acquires reserve lane!
        for tok in tokens {
            tracker.markTimedOut(tok)
        }
        XCTAssertEqual(tracker.countsForTesting.stalled, 4)
        XCTAssertEqual(tracker.countsForTesting.active, 0)
        // Retrying a stalled path is still rejected/coalesced.
        XCTAssertNil(tracker.tryAcquireToken(pathKey: "/stalled/0.md"))
        // Healthy 5th path is admitted immediately!
        let healthyTok = try XCTUnwrap(tracker.tryAcquireToken(pathKey: "/healthy/doc5.md"),
                                       "F-06: Healthy 5th reload must not starve behind 4 timed-out slots")
        tracker.release(healthyTok)
        for tok in tokens { tracker.release(tok) }
        XCTAssertEqual(tracker.totalActiveCount, 0)
    }

    // MARK: - F-07 (P2): Timed-out image analysis slots move to stalled so healthy 5th runs full analysis

    @MainActor
    func testF07_FourTimedOutImageAnalysesFreeHealthyLaneForFifthDocumentFullAnalysis() throws {
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = 4
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = 1
        PreviewViewController.maxPhysicalImageAnalysesStalledForTesting = 4

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.imageAnalysisTimeoutIntervalForTesting = 0.08
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let releaseHung = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { releaseHung.signal() } }
        var enteredHungCount = 0
        var healthyRanFullAnalysis = false
        let runLock = NSLock()

        vc.imageAnalysisRunnerForTesting = { url, _, _ in
            if url.lastPathComponent.hasPrefix("f07-hung-") {
                runLock.lock(); enteredHungCount += 1; runLock.unlock()
                _ = releaseHung.wait(timeout: .now() + 5.0)
            } else if url.lastPathComponent == "f07-healthy.md" {
                runLock.lock(); healthyRanFullAnalysis = true; runLock.unlock()
            }
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: url.deletingLastPathComponent(),
                prefixAliases: []
            )
        }

        for i in 0..<4 {
            let hung = isolation.rootDirectory.appendingPathComponent("f07-hung-\(i).md")
            try "# Hung \(i)\n![a](a.png)\n".write(to: hung, atomically: true, encoding: .utf8)
            let p = expectation(description: "prep \(i)")
            vc.preparePreviewOfFile(at: hung) { _ in p.fulfill() }
            wait(for: [p], timeout: 3.0)
            if i == 0 { vc.deliverRendererReadyHandshakeForTesting() }
            XCTAssertTrue(waitUntil(timeout: 2.0) {
                runLock.lock(); defer { runLock.unlock() }
                return enteredHungCount >= i + 1
            })
            XCTAssertTrue(waitUntil(timeout: 2.0) { PreviewViewController.imageAnalysisPoolCountsForTesting.stalled >= i + 1 })
        }
        XCTAssertEqual(PreviewViewController.imageAnalysisPoolCountsForTesting.stalled, 4)
        XCTAssertEqual(PreviewViewController.imageAnalysisPoolCountsForTesting.active, 0)

        // 5th healthy document must execute FULL image analysis (not fast text-only fallback)!
        vc.imageAnalysisTimeoutIntervalForTesting = 2.0
        let healthy = isolation.rootDirectory.appendingPathComponent("f07-healthy.md")
        try "# Healthy\n![ok](ok.png)\n".write(to: healthy, atomically: true, encoding: .utf8)
        let pHealthy = expectation(description: "prep healthy")
        vc.preparePreviewOfFile(at: healthy) { _ in pHealthy.fulfill() }
        wait(for: [pHealthy], timeout: 3.0)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            runLock.lock(); defer { runLock.unlock() }
            return healthyRanFullAnalysis
        }, "F-07: Healthy 5th document must run full image analysis when 4 prior scans timed out")

        for _ in 0..<8 { releaseHung.signal() }
        XCTAssertTrue(waitUntil(timeout: 3.0) { PreviewViewController.activePhysicalImageAnalysesCountForTesting == 0 })
    }

    // MARK: - F-08 (P2): Attachment metadata inspection quarantines 4 timed-out workers and serves 5th healthy window

    @MainActor
    func testF08_AttachmentMetadataInspectionQuarantinesFourTimedOutWorkersAndServesFifthHealthyWindow() throws {
        let releaseHung = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { releaseHung.signal() } }
        let entered = DispatchSemaphore(value: 0)
        let prevDefaultTimeout = IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting
        let prevDefaultInspector = IncidentReportWindow.defaultMetadataInspectorForTesting
        defer {
            IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = prevDefaultTimeout
            IncidentReportWindow.defaultMetadataInspectorForTesting = prevDefaultInspector
        }

        var hungIDs: Set<UUID> = []
        var healthyInspected = false
        let inspectLock = NSLock()

        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = 0.06
        IncidentReportWindow.defaultMetadataInspectorForTesting = { id in
            inspectLock.lock()
            let isHung = hungIDs.contains(id)
            inspectLock.unlock()
            if isHung {
                entered.signal()
                _ = releaseHung.wait(timeout: .now() + 5.0)
                return .absent
            }
            inspectLock.lock()
            healthyInspected = true
            inspectLock.unlock()
            return .absent
        }

        var windows: [IncidentReportWindow] = []
        defer {
            for w in windows {
                w.window?.isReleasedWhenClosed = false
                w.close()
            }
        }

        // Open 4 report windows whose attachment metadata inspection hangs past timeout.
        for _ in 0..<4 {
            let inc = ErrorFeedback.capture(.fileRead, useCachedPreferences: true)
            inspectLock.lock()
            hungIDs.insert(inc.id)
            inspectLock.unlock()
            let win = IncidentReportWindow(draft: IncidentDraft(inc))
            windows.append(win)
        }
        for _ in 0..<4 {
            XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { IncidentReportWindow.attachmentInspectionCountsForTesting.stalled >= 4 })

        // 5th healthy window must complete metadata inspection cleanly instead of waiting on a raw semaphore!
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = 1.0
        let healthyInc = ErrorFeedback.capture(.fileRead, useCachedPreferences: true)
        let healthyWin = IncidentReportWindow(draft: IncidentDraft(healthyInc))
        windows.append(healthyWin)
        healthyWin.refreshAttachmentMetadataForTesting()

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            inspectLock.lock(); defer { inspectLock.unlock() }
            return healthyInspected
        }, "F-08: 5th healthy report window must inspect attachment metadata despite 4 timed-out workers")

        for _ in 0..<8 { releaseHung.signal() }
        XCTAssertTrue(waitUntil(timeout: 2.0) { IncidentReportWindow.attachmentInspectionCountsForTesting.stalled == 0 })
    }

    // MARK: - F-09 (P2): HostFileMonitor StartupAdmissionPool quarantines 2 timed-out startups so 3rd healthy doc installs

    func testF09_HostFileMonitorStartupPoolQuarantinesTwoStalledStartupsAndAdmitsThirdHealthyMonitor() throws {
        let hungA = isolation.rootDirectory.appendingPathComponent("f09-hung-a.md")
        let hungB = isolation.rootDirectory.appendingPathComponent("f09-hung-b.md")
        let healthy = isolation.rootDirectory.appendingPathComponent("f09-healthy.md")
        try "# A\n".write(to: hungA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: hungB, atomically: true, encoding: .utf8)
        try "# OK\n".write(to: healthy, atomically: true, encoding: .utf8)

        let releaseHung = DispatchSemaphore(value: 0)
        defer { for _ in 0..<6 { releaseHung.signal() } }
        let entered = DispatchSemaphore(value: 0)

        let monA = HostFileMonitor(
            startupTimeout: 0.06,
            revisionProvider: { _ in
                entered.signal()
                _ = releaseHung.wait(timeout: .now() + 5.0)
                return nil
            }
        )
        let monB = HostFileMonitor(
            startupTimeout: 0.06,
            revisionProvider: { _ in
                entered.signal()
                _ = releaseHung.wait(timeout: .now() + 5.0)
                return nil
            }
        )
        defer {
            monA.stop()
            monB.stop()
        }

        monA.start(url: hungA, pollingInterval: 5.0, isStillActive: { true }, onInitialRevision: { _ in }, onPollRevision: { _ in }, onWriteEvent: {}, onRenameOrDelete: {})
        monB.start(url: hungB, pollingInterval: 5.0, isStillActive: { true }, onInitialRevision: { _ in }, onPollRevision: { _ in }, onWriteEvent: {}, onRenameOrDelete: {})

        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 2.0) { HostFileMonitor.startupPoolCountsForTesting.stalled >= 2 })

        // 3rd healthy monitor MUST run its startup initial-revision callback immediately!
        let monC = HostFileMonitor(startupTimeout: 1.0)
        defer { monC.stop() }
        var gotInitialRev = false
        monC.start(
            url: healthy,
            pollingInterval: 5.0,
            isStillActive: { true },
            onInitialRevision: { rev in
                if rev != nil { gotInitialRev = true }
            },
            onPollRevision: { _ in },
            onWriteEvent: {},
            onRenameOrDelete: {}
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { gotInitialRev },
                      "F-09: Healthy 3rd monitor must complete startup and deliver initial revision despite 2 stalled startups")

        for _ in 0..<6 { releaseHung.signal() }
        XCTAssertTrue(waitUntil(timeout: 2.0) { HostFileMonitor.startupPoolCountsForTesting.stalled == 0 })
    }
}
