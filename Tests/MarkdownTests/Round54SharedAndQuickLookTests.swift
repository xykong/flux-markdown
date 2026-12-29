import AppKit
import Foundation
import WebKit
import XCTest

final class Round54SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r54-ql-shared")
    }

    override func tearDown() {
        LaunchDocumentRestoration.enabledReaderForTesting = nil
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 2.0, _ predicate: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - F-01 (P1): Reserve-lane timeouts obey hard physical-worker cap across all 5 pools

    func testF01_ReserveLaneTimeoutsEnforceHardPhysicalWorkerCeilingAcrossAllPools() throws {
        // 1. BoundedProbeAdmission (including pathless DiagnosticEnvironment.refreshAsync):
        let probePool = BoundedProbeAdmission(maxActive: 2, maxStalledTotal: 4)
        var heldTickets: [BoundedProbeAdmission.Ticket] = []
        for i in 0..<4 {
            let t = try XCTUnwrap(probePool.tryAcquire(pathKey: "/hung/\(i)"))
            t.markTimedOut()
            heldTickets.append(t)
        }
        XCTAssertEqual(probePool.counts.stalled, 4)

        // Reserve ticket admitted once, then times out -> stalled hits hard ceiling 5 (4 + 1).
        let reserveTicket = try XCTUnwrap(probePool.tryAcquire(pathKey: "/reserve-hung"))
        reserveTicket.markTimedOut()
        heldTickets.append(reserveTicket)
        XCTAssertEqual(probePool.counts.stalled, 5)

        // Subsequent pathless & distinct-path requests MUST be rejected while reserve is stalled!
        XCTAssertNil(probePool.tryAcquire(pathKey: nil), "F-01: Pathless reserve must not overflow after reserve timeout")
        XCTAssertNil(probePool.tryAcquire(pathKey: "/healthy-next"), "F-01: Distinct-path reserve must not overflow after reserve timeout")
        XCTAssertEqual(probePool.counts.stalled, 5)

        // Once the stalled reserve physically returns, the reserve lane reopens cleanly!
        reserveTicket.finishPhysicalWork()
        XCTAssertEqual(probePool.counts.stalled, 4)
        let recovered = try XCTUnwrap(probePool.tryAcquire(pathKey: "/healthy-after-return"))
        recovered.finishPhysicalWork()
        for t in heldTickets.dropLast() { t.finishPhysicalWork() }
        XCTAssertEqual(probePool.counts.stalled, 0)

        // 2. RendererBundleSchemeHandler.BundleReadAdmissionPool:
        let bundlePool = RendererBundleSchemeHandler.BundleReadAdmissionPool(maxConcurrent: 2, maxStalledTotal: 4)
        let rootDirectory = try XCTUnwrap(isolation).rootDirectory
        let bundleDir = rootDirectory.appendingPathComponent("f01-bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        let bundleFile = bundleDir.appendingPathComponent("a.js")
        try Data("ok".utf8).write(to: bundleFile)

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

        let releaseBundle = DispatchSemaphore(value: 0)
        defer { for _ in 0..<12 { releaseBundle.signal() } }
        let bundleStartsLock = NSLock()
        var bundlePhysicalStarts = 0
        let webView = WKWebView(frame: .zero)
        let handler = RendererBundleSchemeHandler(rootDirectory: bundleDir)
        handler.admissionPoolForTesting = bundlePool
        handler.readTimeoutForTesting = 0.05
        handler.fileReaderForTesting = { _, _ in
            bundleStartsLock.lock(); bundlePhysicalStarts += 1; bundleStartsLock.unlock()
            _ = releaseBundle.wait(timeout: .now() + 5.0)
            return Data("ok".utf8)
        }
        for i in 0..<7 {
            let asset = bundleDir.appendingPathComponent("f-\(i).js")
            try Data("ok".utf8).write(to: asset)
            let t = StubTask(url: URL(string: "flux-renderer://bundle/f-\(i).js")!)
            handler.webView(webView, start: t)
            XCTAssertTrue(waitUntil(timeout: 2.0) { t.error != nil })
        }
        bundleStartsLock.lock()
        let observedBundleStarts = bundlePhysicalStarts
        bundleStartsLock.unlock()
        XCTAssertLessThanOrEqual(observedBundleStarts, 5, "F-01: Bundle pool physical reads must cap at maxStalledTotal(4) + maxReserveStalled(1) = 5")
        XCTAssertLessThanOrEqual(bundlePool.countsForTesting.stalled, 5)

        // 3. LocalSchemePhysicalReadPool:
        let localPool = LocalSchemePhysicalReadPool(maxConcurrent: 2, maxStalledTotal: 4)
        let localQ = DispatchQueue(label: "r54.f01.local")
        let dummyHandler = LocalSchemeHandler()
        var localGroups: [UUID] = []
        for i in 0..<4 {
            let gid = UUID()
            let acquired = localPool.acquireOrEnqueue(.init(
                handlerID: UUID(), generation: 1, canonicalPath: "/local/hung-\(i).png",
                groupID: gid, queue: localQ, handler: dummyHandler, isLive: { true }, execute: {}
            ))
            XCTAssertTrue(acquired)
            localPool.retireActiveToStalled(groupID: gid)
            localGroups.append(gid)
        }
        XCTAssertEqual(localPool.counts.stalled, 4)

        // One reserve read acquired on a fresh handler/generation, then times out -> hits cap 5.
        let reserveGid = UUID()
        XCTAssertTrue(localPool.acquireOrEnqueue(.init(
            handlerID: UUID(), generation: 1, canonicalPath: "/local/reserve-hung.png",
            groupID: reserveGid, queue: localQ, handler: dummyHandler, isLive: { true }, execute: {}
        )))
        localPool.retireActiveToStalled(groupID: reserveGid)
        XCTAssertEqual(localPool.counts.stalled, 5)

        // Further distinct handlers/paths MUST NOT acquire another reserve while reserve is stalled!
        let overflowGid = UUID()
        XCTAssertFalse(localPool.acquireOrEnqueue(.init(
            handlerID: UUID(), generation: 1, canonicalPath: "/local/overflow.png",
            groupID: overflowGid, queue: localQ, handler: dummyHandler, isLive: { true }, execute: {}
        )))
        localPool.finishPhysicalRead(groupID: reserveGid)
        for gid in localGroups { localPool.finishPhysicalRead(groupID: gid) }

        // 4. PhysicalReloadSlotTracker:
        let reloadTracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 2, maxPerPathSlots: 1, maxStalledTotal: 4)
        var reloadTokens: [PreviewViewController.PhysicalReloadSlotTracker.SlotToken] = []
        for i in 0..<4 {
            let tok = try XCTUnwrap(reloadTracker.tryAcquireToken(pathKey: "/reload/hung-\(i).md"))
            reloadTracker.markTimedOut(tok)
            reloadTokens.append(tok)
        }
        let reloadReserve = try XCTUnwrap(reloadTracker.tryAcquireToken(pathKey: "/reload/reserve-hung.md"))
        reloadTracker.markTimedOut(reloadReserve)
        XCTAssertEqual(reloadTracker.countsForTesting.stalled, 5)
        XCTAssertNil(reloadTracker.tryAcquireToken(pathKey: "/reload/overflow.md"), "F-01: Reload reserve must not overflow after reserve timeout")
        reloadTracker.release(reloadReserve)
        for tok in reloadTokens { reloadTracker.release(tok) }

        // 5. PhysicalImageAnalysisLimiter:
        let imgLimiter = PreviewViewController.PhysicalImageAnalysisLimiter()
        imgLimiter.maxGlobalOverrideForTesting = 2
        imgLimiter.maxStalledOverrideForTesting = 4
        var imgTokens: [UUID] = []
        for i in 0..<4 {
            guard case .acquired(let tok) = imgLimiter.acquireOrWait(pathKey: "/img/hung-\(i).md", onAcquired: { _ in }) else {
                XCTFail("Expected slot acquisition")
                return
            }
            imgLimiter.markTimedOut(tok)
            imgTokens.append(tok)
        }
        guard case .acquired(let imgReserve) = imgLimiter.acquireOrWait(pathKey: "/img/reserve-hung.md", onAcquired: { _ in }) else {
            XCTFail("Expected reserve acquisition")
            return
        }
        imgLimiter.markTimedOut(imgReserve)
        XCTAssertEqual(imgLimiter.bucketCounts.stalled, 5)
        if case .acquired = imgLimiter.acquireOrWait(pathKey: "/img/overflow.md", onAcquired: { _ in }) {
            XCTFail("F-01: Image analysis reserve must not overflow after reserve timeout")
        }
        imgLimiter.release(imgReserve)
        for tok in imgTokens { imgLimiter.release(tok) }
    }

    // MARK: - F-02 (P1): Deferred local preferences never block main thread on stalled UserDefaults

    @MainActor
    func testF02_QuickLookLocalPreferencesServeCachedValuesAndPersistOffMainWithoutBlocking() throws {
        let rootDirectory = try XCTUnwrap(isolation).rootDirectory
        let suiteName = "Round54.F02.\(UUID().uuidString)"
        let localDefaults = UserDefaults(suiteName: suiteName)!
        defer { localDefaults.removePersistentDomain(forName: suiteName) }

        let sharedFile = rootDirectory.appendingPathComponent("f02-shared.plist")
        let sharedStore = SharedPreferenceStore(fileURL: sharedFile, alwaysReload: true, deferInitialDiskLoad: true)
        let pref = AppearancePreference(
            sharedStore: sharedStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false,
            deferLocalStoreIO: true
        )

        let writeLock = NSLock()
        var recordedWrites: [(key: String, onMain: Bool)] = []
        pref.localPrefsDebounceForTesting = 0.02
        pref.localStoreWriteObserverForTesting = { key, _ in
            writeLock.lock()
            recordedWrites.append((key: key, onMain: Thread.isMainThread))
            writeLock.unlock()
        }

        // Set & read quickLookSize, zoomLevel, scrollPositions on main thread:
        // immediate in-memory coherence + coalesced off-main writes!
        let start = CFAbsoluteTimeGetCurrent()
        pref.quickLookSize = CGSize(width: 960, height: 720)
        pref.zoomLevel = 1.5
        pref.setScrollPosition(for: "/tmp/doc.md", value: 420)
        _ = pref.cachedSystemInterfaceStyle
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertLessThan(elapsed, 0.1, "F-02: Main-thread Quick Look preference access must be purely in-memory")
        XCTAssertEqual(pref.quickLookSize, CGSize(width: 960, height: 720))
        XCTAssertEqual(pref.zoomLevel, 1.5, accuracy: 0.001)
        XCTAssertEqual(pref.getScrollPosition(for: "/tmp/doc.md"), 420)

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            writeLock.lock(); defer { writeLock.unlock() }
            return recordedWrites.count >= 3
        }, "F-02: Debounced local writes must complete off-main")

        writeLock.lock()
        let writes = recordedWrites
        writeLock.unlock()
        XCTAssertTrue(writes.allSatisfy { !$0.onMain }, "F-02: All deferred Quick Look preference writes must execute off the main thread")

        // Stalled AppleInterfaceStyle refresh times out boundedly on background queue without blocking main!
        let stallGate = DispatchSemaphore(value: 0)
        defer { stallGate.signal() }
        pref.localStoreStringReaderForTesting = { _ in
            _ = stallGate.wait(timeout: .now() + 2.0)
            return "Dark"
        }
        var refreshed = false
        let refreshStart = CFAbsoluteTimeGetCurrent()
        pref.refreshSystemInterfaceStyleAsync(timeout: 0.05) { _ in
            refreshed = true
        }
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - refreshStart, 0.05)
        XCTAssertTrue(waitUntil(timeout: 1.0) { refreshed }, "F-02: System appearance refresh must settle within deadline")
    }

    // MARK: - F-03 (P2): Deferred ReadingJourneyStore merges late hydration after watchdog & notifies Quick Look

    @MainActor
    func testF03_DeferredReadingJourneyMergesLateHydrationAfterWatchdogAndPreservesLocalEdits() throws {
        let suiteName = "Round54.F03.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let savedPath = "/tmp/r54-f03-late.md"
        let savedSnap = ReadingSnapshot(id: "sec-2", hash: "abc", index: 2, top: 10, scrollY: 540, zoom: 1.35)
        let localPath = "/tmp/r54-f03-local.md"
        let localSnap = ReadingSnapshot(id: "sec-1", hash: "def", index: 1, top: 0, scrollY: 120, zoom: 1.1)

        struct RawEntry: Codable { let path: String; let state: ReadingSnapshot }
        let encoded = try JSONEncoder().encode([RawEntry(path: savedPath, state: savedSnap)])

        let loaderGate = DispatchSemaphore(value: 0)
        defer { loaderGate.signal() }

        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                _ = loaderGate.wait(timeout: .now() + 3.0)
                return encoded
            },
            initialLoadTimeoutForTesting: 0.04,
            persistenceWriterForTesting: { _ in }
        )

        // Watchdog settles promptly while disk read is still slow.
        XCTAssertTrue(waitUntil(timeout: 1.0) { !store.isInitialLoadPendingForTesting })
        XCTAssertNil(store.state(canonicalPath: savedPath))

        // Local save before late hydration finishes must be preserved when disk data arrives.
        store.save(localSnap, for: URL(fileURLWithPath: localPath), canonicalPath: localPath)

        var notifiedChanged = false
        let obs = NotificationCenter.default.addObserver(forName: ReadingJourneyStore.changed, object: nil, queue: .main) { _ in
            notifiedChanged = true
        }
        defer { NotificationCenter.default.removeObserver(obs) }

        // Release slow preferences daemon -> late valid hydration merges untouched savedPath & notifies!
        loaderGate.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { notifiedChanged && store.state(canonicalPath: savedPath) != nil },
                      "F-03: Late valid ReadingJourney hydration must merge and post ReadingJourneyStore.changed")
        XCTAssertEqual(store.state(canonicalPath: savedPath)?.scrollY, 540)
        XCTAssertEqual(store.state(canonicalPath: savedPath)?.zoom, 1.35)
        XCTAssertEqual(store.state(canonicalPath: localPath)?.scrollY, 120, "F-03: Local edits must survive late hydration merge")
    }

    // MARK: - F-04 (P2): Update restoration never reads LaunchDocumentRestoration synchronously on main thread

    @MainActor
    func testF04_UpdateRestorationPrefCheckRunsOffMainAndNeverBlocksMainThreadWhenStalled() throws {
        let suiteName = "Round54.F04.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let rootDirectory = try XCTUnwrap(isolation).rootDirectory
        let targetFile = rootDirectory.appendingPathComponent("r54-f04.md")
        try "# Restore me\n".write(to: targetFile, atomically: true, encoding: .utf8)
        defaults.set(targetFile.path, forKey: "lastOpenedFilePath")
        defaults.set(true, forKey: "pendingUpdate")

        let checkLock = NSLock()
        var readerCalledOnMain = false
        var readerCalls = 0
        let stallSecondCheck = DispatchSemaphore(value: 0)
        defer { stallSecondCheck.signal() }

        LaunchDocumentRestoration.enabledReaderForTesting = { _ in
            checkLock.lock()
            readerCalls += 1
            let callIndex = readerCalls
            if Thread.isMainThread { readerCalledOnMain = true }
            checkLock.unlock()
            if callIndex >= 2 {
                // Stall post-consumption re-check to prove bounded fallback without main-thread freeze!
                _ = stallSecondCheck.wait(timeout: .now() + 2.0)
            }
            return true
        }

        final class SpyController: DocumentOpening {
            var openedURLs: [URL] = []
            func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
                openedURLs.append(url)
                completionHandler(nil, false, nil)
            }
            func openDocument(_ sender: Any?) {}
        }

        let mgr = UpdateRestorationManager(store: defaults)
        mgr.persistenceSynchronizeForTesting = { true }
        mgr.restorationPrefCheckTimeoutForTesting = 0.05
        let spy = SpyController()

        let start = CFAbsoluteTimeGetCurrent()
        mgr.restoreLastOpenedFile(controller: spy, delay: 0.02)
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 0.05, "F-04: restoreLastOpenedFile must return immediately on main thread")

        XCTAssertTrue(waitUntil(timeout: 2.5) { !spy.openedURLs.isEmpty },
                      "F-04: Stalled re-check must fall back cleanly to verified cached enabled state and reopen document")
        checkLock.lock()
        let sawMainThreadRead = readerCalledOnMain
        checkLock.unlock()
        XCTAssertFalse(sawMainThreadRead, "F-04: LaunchDocumentRestoration preference read must NEVER execute on the main thread")
    }
}
