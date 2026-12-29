import AppKit
import Foundation
import WebKit
import XCTest

final class Round58SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r58-ql-shared")
    }

    override func tearDown() {
        LocalizationManager.appleLanguagesReaderForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        TabMRUSwitching.resetCacheForTesting()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - Q58-01 (P1): Canceled physical prepare/reload reads retire slots so healthy 5th document loads

    @MainActor
    func testQ58_01_CanceledPreparePhysicalReadsRetireActiveSlotsAndAdmitHealthyFifthDocument() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let tracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 4, maxPerPathSlots: 1, maxStalledTotal: 16)
        let vc = PreviewViewController()
        vc.physicalPrepareTracker = tracker
        vc.fileReadTimeoutIntervalForTesting = 10.0 // Long timeout so cancellation happens well before timeout!
        vc.loadView()

        let stallGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { stallGate.signal() } }
        let enteredLock = NSLock()
        var enteredPaths: Set<String> = []

        var hungURLs: [URL] = []
        for i in 0..<4 {
            let u = rootDir.appendingPathComponent("hung-\(i).md")
            try "# Hung \(i)\n".write(to: u, atomically: true, encoding: .utf8)
            hungURLs.append(u)
        }
        let healthyURL = rootDir.appendingPathComponent("healthy-fifth.md")
        try "# Healthy Fifth Document\n".write(to: healthyURL, atomically: true, encoding: .utf8)

        vc.prepareFileReaderWithPolicyForTesting = { url, _, _, _ in
            if url.lastPathComponent.hasPrefix("hung-") {
                enteredLock.lock()
                enteredPaths.insert(url.lastPathComponent)
                enteredLock.unlock()
                _ = stallGate.wait(timeout: .now() + 5.0)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            }
            return try PreviewFileReader.read(url, limit: 2_000_000)
        }

        // Switch across 4 stalled documents BEFORE their logical timeout fires.
        for (idx, u) in hungURLs.enumerated() {
            vc.preparePreviewOfFile(at: u) { _ in }
            let targetName = u.lastPathComponent
            XCTAssertTrue(waitUntil(timeout: 2.0) {
                enteredLock.lock(); defer { enteredLock.unlock() }
                return enteredPaths.contains(targetName)
            }, "Hung document \(idx) should enter physical prepare reader")
        }

        // Immediately switch to a 5th healthy document: canceled physical slots must have been retired
        // into stalled quarantine so the 5th healthy document acquires an active slot without starving!
        let healthyDone = expectation(description: "healthy 5th document completes")
        var healthyError: Error?
        vc.preparePreviewOfFile(at: healthyURL) { err in
            healthyError = err
            healthyDone.fulfill()
        }
        wait(for: [healthyDone], timeout: 3.0)
        XCTAssertNil(healthyError)
        XCTAssertEqual(vc.pendingMarkdownForTesting, "# Healthy Fifth Document\n")
        XCTAssertEqual(tracker.countsForTesting.stalled, 4, "4 canceled stalled reads must be accounted in stalled quarantine")

        // Late completion of the 4 hung reads must cleanly drop stalled count back to 0 without underflow!
        for _ in 0..<4 { stallGate.signal() }
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            tracker.countsForTesting.active == 0 && tracker.countsForTesting.stalled == 0
        })
    }

    // MARK: - Q58-02 (P1): Slow AppleLanguages read reconciles even when shared plist defaults to "system" first

    @MainActor
    func testQ58_02_SlowAppleLanguagesReconcilesAfterAuthoritativeDefaultSystemSharedBootstrap() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let suiteName = "Round58.Q02.\(UUID().uuidString)"
        let localDefaults = UserDefaults(suiteName: suiteName)!
        defer { localDefaults.removePersistentDomain(forName: suiteName) }

        localDefaults.set(["de"], forKey: "AppleLanguages")
        LocalizationManager.resetForTesting(defaults: localDefaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }

        // Shared plist exists authoritatively with NO explicit uiLanguage override (resolves to "system").
        let plistURL = rootDir.appendingPathComponent("q02-shared.plist")
        try (["theme": "dark"] as NSDictionary).write(to: plistURL)

        let appleLangGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { appleLangGate.signal() } }
        LocalizationManager.appleLanguagesReaderForTesting = { _ in
            _ = appleLangGate.wait(timeout: .now() + 5.0)
            return ["de"]
        }

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false, deferInitialDiskLoad: true)
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false,
            deferLocalStoreIO: true
        )
        pref.applyLocalLanguage = { code in
            LocalizationManager.apply(languageCode: code)
            LocalizationManager.applyAppleLanguages(for: code, defaults: localDefaults)
        }

        // Cold-launch bounded wait times out (0.04s) while AppleLanguages read is still blocked.
        let initialResolved = LocalizationManager.resolveColdLaunchBootstrapLanguage(
            preference: pref,
            defaults: localDefaults,
            timeout: 0.04
        )
        XCTAssertEqual(initialResolved, "system")
        LocalizationManager.bootstrap(initialPreference: initialResolved, preservePersistedOverride: true)

        // Authoritative shared bootstrap completes FIRST with default "system" (no explicit override).
        let bootstrapDone = expectation(description: "shared bootstrap done")
        pref.startAsyncHostBootstrap(migrateFromAppGroup: false) {
            bootstrapDone.fulfill()
        }
        wait(for: [bootstrapDone], timeout: 2.0)

        // Persisted AppleLanguages must NOT have been wiped while the slow read was still pending!
        XCTAssertEqual(localDefaults.stringArray(forKey: "AppleLanguages"), ["de"])

        // Now release the slow AppleLanguages read -> must reconcile runtime bundle & launchPreference to "de"!
        for _ in 0..<4 { appleLangGate.signal() }
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            LocalizationManager.activeLanguage == "de" && LocalizationManager.launchPreference == "de"
        }, "Late AppleLanguages hydration must reconcile 'de' after authoritative default-system shared bootstrap")
        XCTAssertEqual(localDefaults.stringArray(forKey: "AppleLanguages"), ["de"])
    }

    // MARK: - Q58-03 (P2): Hard-exhausted pools fail fast instead of hanging behind stalled reserve

    @MainActor
    func testQ58_03_HardExhaustedPoolsFailFastInsteadOfHangingBehindUnavailableReserve() throws {
        // 1. BoundedProbeAdmission: acquire(until: now + 5s) returns nil immediately when hard-exhausted!
        let probePool = BoundedProbeAdmission(maxActive: 1, maxStalledTotal: 2)
        let pt1 = try XCTUnwrap(probePool.tryAcquire(pathKey: "/p/1"))
        pt1.markTimedOut()
        let pt2 = try XCTUnwrap(probePool.tryAcquire(pathKey: "/p/2"))
        pt2.markTimedOut()
        let pRes = try XCTUnwrap(probePool.tryAcquire(pathKey: "/p/res"))
        pRes.markTimedOut()
        XCTAssertTrue(probePool.isAdmissionExhausted)
        let t0 = CFAbsoluteTimeGetCurrent()
        let rejected = probePool.acquire(until: .now() + 5.0, pathKey: "/p/healthy")
        let probeElapsed = CFAbsoluteTimeGetCurrent() - t0
        XCTAssertNil(rejected)
        XCTAssertLessThan(probeElapsed, 0.25, "Hard-exhausted BoundedProbeAdmission must fail fast instead of waiting 5s")
        pRes.finishPhysicalWork(); pt1.finishPhysicalWork(); pt2.finishPhysicalWork()

        // 2. PhysicalReloadSlotTracker: marks isAdmissionExhausted and immediately wakes waiting callers!
        let reloadTracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 1, maxPerPathSlots: 1, maxStalledTotal: 2)
        let rt1 = try XCTUnwrap(reloadTracker.tryAcquireToken(pathKey: "/r/1"))
        reloadTracker.markTimedOut(rt1)
        let rt2 = try XCTUnwrap(reloadTracker.tryAcquireToken(pathKey: "/r/2"))
        reloadTracker.markTimedOut(rt2)
        let rRes = try XCTUnwrap(reloadTracker.tryAcquireToken(pathKey: "/r/res"))
        var waiterNotified = false
        reloadTracker.addCapacityWaiter(id: UUID(), pathKey: "/r/healthy") {
            waiterNotified = true
        }
        reloadTracker.markTimedOut(rRes)
        XCTAssertTrue(reloadTracker.isAdmissionExhausted)
        XCTAssertTrue(waitUntil(timeout: 1.0) { waiterNotified }, "Queued waiter must wake immediately on reserve exhaustion")
        reloadTracker.release(rRes); reloadTracker.release(rt1); reloadTracker.release(rt2)

        // 3. LocalSchemePhysicalReadPool: invokes onExhausted immediately for incoming & queued items!
        let localPool = LocalSchemePhysicalReadPool(maxConcurrent: 1, maxStalledTotal: 2)
        let localQ = DispatchQueue(label: "r58.q03.local")
        let dummyLocal = LocalSchemeHandler()
        let lg1 = UUID(), lg2 = UUID(), lRes = UUID()
        XCTAssertTrue(localPool.acquireOrEnqueue(.init(handlerID: UUID(), generation: 1, canonicalPath: "/l/1", groupID: lg1, queue: localQ, handler: dummyLocal, isLive: { true }, execute: {})))
        localPool.retireActiveToStalled(groupID: lg1)
        XCTAssertTrue(localPool.acquireOrEnqueue(.init(handlerID: UUID(), generation: 1, canonicalPath: "/l/2", groupID: lg2, queue: localQ, handler: dummyLocal, isLive: { true }, execute: {})))
        localPool.retireActiveToStalled(groupID: lg2)
        XCTAssertTrue(localPool.acquireOrEnqueue(.init(handlerID: UUID(), generation: 1, canonicalPath: "/l/res", groupID: lRes, queue: localQ, handler: dummyLocal, isLive: { true }, execute: {})))
        var queuedExhausted = false
        XCTAssertFalse(localPool.acquireOrEnqueue(.init(handlerID: UUID(), generation: 1, canonicalPath: "/l/q", groupID: UUID(), queue: localQ, handler: dummyLocal, isLive: { true }, execute: {}, onExhausted: { queuedExhausted = true })))
        localPool.retireActiveToStalled(groupID: lRes)
        XCTAssertTrue(localPool.isAdmissionExhausted)
        XCTAssertTrue(queuedExhausted, "Queued local read must receive immediate onExhausted when reserve stalls")
        var incomingExhausted = false
        XCTAssertFalse(localPool.acquireOrEnqueue(.init(handlerID: UUID(), generation: 1, canonicalPath: "/l/new", groupID: UUID(), queue: localQ, handler: dummyLocal, isLive: { true }, execute: {}, onExhausted: { incomingExhausted = true })))
        XCTAssertTrue(incomingExhausted, "Incoming local read must receive immediate onExhausted when pool is hard-exhausted")
        localPool.finishPhysicalRead(groupID: lRes); localPool.finishPhysicalRead(groupID: lg1); localPool.finishPhysicalRead(groupID: lg2)

        // 4. RendererBundleSchemeHandler.BundleReadAdmissionPool: fails immediately (<< 5s timeout) with EAGAIN!
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let bundleDir = rootDir.appendingPathComponent("q03-bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        for name in ["s1.js", "s2.js", "res.js", "fast-fail.js"] {
            try Data("ok".utf8).write(to: bundleDir.appendingPathComponent(name))
        }
        final class StubTask: NSObject, WKURLSchemeTask {
            let request: URLRequest
            private let lock = NSLock()
            private var _error: Error?
            var error: Error? { lock.lock(); defer { lock.unlock() }; return _error }
            init(url: URL) { self.request = URLRequest(url: url) }
            func didReceive(_ response: URLResponse) {}
            func didReceive(_ data: Data) {}
            func didFinish() {}
            func didFailWithError(_ error: Error) { lock.lock(); _error = error; lock.unlock() }
        }
        let bundlePool = RendererBundleSchemeHandler.BundleReadAdmissionPool(maxConcurrent: 1, maxStalledTotal: 2)
        let bundleGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<6 { bundleGate.signal() } }
        let webView = WKWebView(frame: .zero)
        let bundleHandler = RendererBundleSchemeHandler(rootDirectory: bundleDir)
        bundleHandler.admissionPoolForTesting = bundlePool
        bundleHandler.readTimeoutForTesting = 0.05
        bundleHandler.fileReaderForTesting = { _, _ in
            _ = bundleGate.wait(timeout: .now() + 5.0)
            return Data("ok".utf8)
        }
        for name in ["s1.js", "s2.js", "res.js"] {
            let t = StubTask(url: URL(string: "flux-renderer://bundle/\(name)")!)
            bundleHandler.webView(webView, start: t)
            XCTAssertTrue(waitUntil(timeout: 2.0) { t.error != nil })
        }
        XCTAssertTrue(bundlePool.isAdmissionExhausted)
        bundleHandler.readTimeoutForTesting = 5.0
        let fastFailStart = CFAbsoluteTimeGetCurrent()
        let fastFailTask = StubTask(url: URL(string: "flux-renderer://bundle/fast-fail.js")!)
        bundleHandler.webView(webView, start: fastFailTask)
        XCTAssertTrue(waitUntil(timeout: 1.0) { fastFailTask.error != nil })
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - fastFailStart, 0.5, "Hard-exhausted bundle pool must fail immediately instead of waiting 5s")
        XCTAssertEqual((fastFailTask.error as NSError?)?.code, Int(EAGAIN))

        // 5. PhysicalImageAnalysisLimiter: returns .exhausted immediately and fires onExhausted on queued waiters!
        let imgLimiter = PreviewViewController.PhysicalImageAnalysisLimiter()
        imgLimiter.maxGlobalOverrideForTesting = 1
        imgLimiter.maxStalledOverrideForTesting = 2
        guard case .acquired(let it1) = imgLimiter.acquireOrWait(pathKey: "/i/1", onAcquired: { _ in }) else { XCTFail(); return }
        imgLimiter.markTimedOut(it1)
        guard case .acquired(let it2) = imgLimiter.acquireOrWait(pathKey: "/i/2", onAcquired: { _ in }) else { XCTFail(); return }
        imgLimiter.markTimedOut(it2)
        guard case .acquired(let iRes) = imgLimiter.acquireOrWait(pathKey: "/i/res", onAcquired: { _ in }) else { XCTFail(); return }
        var imgWaiterExhausted = false
        guard case .waiting = imgLimiter.acquireOrWait(pathKey: "/i/queued", onExhausted: { imgWaiterExhausted = true }, onAcquired: { _ in }) else { XCTFail(); return }
        imgLimiter.markTimedOut(iRes)
        XCTAssertTrue(imgLimiter.isAdmissionExhausted)
        XCTAssertTrue(imgWaiterExhausted)
        if case .exhausted = imgLimiter.acquireOrWait(pathKey: "/i/new", onAcquired: { _ in }) {
            // Expected fast-fail exhaustion
        } else {
            XCTFail("Hard-exhausted PhysicalImageAnalysisLimiter must immediately return .exhausted")
        }
        imgLimiter.release(iRes); imgLimiter.release(it1); imgLimiter.release(it2)
    }

    // MARK: - Q58-04 (P2): RecentDocumentHistory and TabMRUSwitching avoid main-thread UserDefaults I/O

    @MainActor
    func testQ58_04_RecentDocumentHistoryAndTabMRUSwitchingOperateOffMainWithPendingDrain() throws {
        let suiteName = "Round58.Q04.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. RecentDocumentHistory with deferred IO: zero main-thread UserDefaults writes + quit drain!
        // `.shared` opts into deferred off-main I/O, while direct instances default to synchronous persistence
        // for isolated tests and short-lived CLI integration probes (R60 B-F14: inspect side-effect-free
        // construction policy without touching process-wide `.standard` defaults).
        XCTAssertTrue(RecentDocumentHistory.defaultSharedUsesDeferredDefaultsIO)
        XCTAssertFalse(RecentDocumentHistory(defaults: defaults).usesDeferredDefaultsIOForTesting)
        let writeGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { writeGate.signal() } }
        let writeLock = NSLock()
        var writesOnMain: [Bool] = []
        var persistedSnapshots: [[String]] = []

        let history = RecentDocumentHistory(defaults: defaults, limit: 5, deferDefaultsIO: true)
        history.defaultsWriterForTesting = { paths in
            writeLock.lock()
            writesOnMain.append(Thread.isMainThread)
            writeLock.unlock()
            _ = writeGate.wait(timeout: .now() + 2.0)
            writeLock.lock()
            persistedSnapshots.append(paths)
            writeLock.unlock()
        }

        let docA = URL(fileURLWithPath: "/tmp/q58-a.md")
        let t0 = CFAbsoluteTimeGetCurrent()
        history.record(docA)
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - t0, 0.1, "record() must not block main thread")
        XCTAssertEqual(history.urls, [docA], "In-memory cache must reflect record() immediately")
        XCTAssertTrue(history.hasPendingPersistence)

        var drainedOK: Bool?
        history.waitForPendingPersistenceAsync(timeout: 2.0) { ok in
            drainedOK = ok
        }
        writeGate.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { drainedOK == true })
        XCTAssertFalse(history.hasPendingPersistence)
        writeLock.lock()
        XCTAssertTrue(writesOnMain.allSatisfy { !$0 }, "All deferred history writes must execute off-main")
        XCTAssertEqual(persistedSnapshots.last, [docA.standardizedFileURL.path])
        writeLock.unlock()

        // 2. TabMRUSwitching: off-main hydration + non-blocking setEnabled/isEnabled + drain!
        TabMRUSwitching.resetCacheForTesting(store: defaults)
        var readerOnMain: Bool?
        TabMRUSwitching.readerForTesting = { _ in
            readerOnMain = Thread.isMainThread
            return false
        }
        var hydratedVal: Bool?
        TabMRUSwitching.hydrateAsync(in: defaults) { val in
            hydratedVal = val
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { hydratedVal == false })
        XCTAssertEqual(readerOnMain, false, "TabMRUSwitching hydration must execute off-main")
        XCTAssertFalse(TabMRUSwitching.isEnabled(in: defaults))

        var tabWriteOnMain: Bool?
        let tabWriteGate = DispatchSemaphore(value: 0)
        defer { tabWriteGate.signal() }
        TabMRUSwitching.writerForTesting = { _, _ in
            tabWriteOnMain = Thread.isMainThread
            _ = tabWriteGate.wait(timeout: .now() + 2.0)
        }
        TabMRUSwitching.setEnabled(true, in: defaults)
        XCTAssertTrue(TabMRUSwitching.isEnabled(in: defaults), "setEnabled must update cached value immediately")
        XCTAssertTrue(TabMRUSwitching.hasPendingPersistence)
        var tabDrained: Bool?
        TabMRUSwitching.waitForPendingPersistenceAsync(timeout: 2.0) { ok in tabDrained = ok }
        tabWriteGate.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { tabDrained == true })
        XCTAssertEqual(tabWriteOnMain, false, "TabMRUSwitching writes must execute off-main")
        XCTAssertFalse(TabMRUSwitching.hasPendingPersistence)
    }
}
