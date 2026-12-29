import AppKit
import Foundation
import WebKit
import XCTest

private final class Round59MockUploadProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
        guard let fn else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
            return
        }
        do {
            let (resp, data) = try fn(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class Round59SpyDefaults: UserDefaults {
    private let spyLock = NSLock()
    private var storage: [String: Any] = [:]
    var onStringLookup: ((String, Bool) -> Void)?
    var mainThreadStringLookups: [String] = []
    var totalStringLookups: [String] = []

    init() {
        super.init(suiteName: nil)!
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        spyLock.lock()
        if let value { storage[defaultName] = value } else { storage.removeValue(forKey: defaultName) }
        spyLock.unlock()
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        spyLock.lock()
        storage[defaultName] = value
        spyLock.unlock()
    }

    override func removeObject(forKey defaultName: String) {
        spyLock.lock()
        storage.removeValue(forKey: defaultName)
        spyLock.unlock()
    }

    override func bool(forKey defaultName: String) -> Bool {
        spyLock.lock()
        let v = storage[defaultName] as? Bool ?? false
        spyLock.unlock()
        return v
    }

    override func object(forKey defaultName: String) -> Any? {
        spyLock.lock()
        let v = storage[defaultName]
        spyLock.unlock()
        return v
    }

    override func string(forKey defaultName: String) -> String? {
        let isMain = Thread.isMainThread
        spyLock.lock()
        totalStringLookups.append(defaultName)
        if isMain { mainThreadStringLookups.append(defaultName) }
        let hook = onStringLookup
        let v = storage[defaultName] as? String
        spyLock.unlock()
        hook?(defaultName, isMain)
        return v
    }

    override func synchronize() -> Bool { true }
}

private final class Round59DummyOpener: DocumentOpening {
    var openedURLs: [URL] = []
    func openDocument(withContentsOf url: URL, display displayDocument: Bool, completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
        openedURLs.append(url)
        completionHandler(nil, false, nil)
    }
    func openDocument(_ sender: Any?) {}
}

final class Round59SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r59-ql-shared")
    }

    override func tearDown() {
        PrivateFileWriter.durableFileSyncHookForTesting = nil
        PrivateFileWriter.durableDirSyncHookForTesting = nil
        PrivateFileWriter.postCommitUnlinkHookForTesting = nil
        PrivateFileWriter.resetUnresolvedPostCommitCleanupsForTesting()
        MarkdownImageDataCollector.onInlineReadAttemptForTesting = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        RecentDocumentHistory.moveProbeTimeoutForTesting = nil
        LocalizationManager.appleLanguagesReaderForTesting = nil
        ErrorFeedback.resetCachedQuickLookProbeResultForTesting()
        FeedbackAttachmentJob.directoryOverride = nil
        Round59MockUploadProtocol.lock.lock()
        Round59MockUploadProtocol.handler = nil
        Round59MockUploadProtocol.lock.unlock()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        super.tearDown()
    }

    private func makeIsolatedDefaults(_ tag: String) throws -> UserDefaults {
        let suite = "Round59.\(tag).\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            throw TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable(suite)
        }
        isolatedDefaultSuites.append(suite)
        return d
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - Q-F01 (P1): Atomic BundleReadAdmissionPool ticket transition never strands stalled record

    func testQ59_01_BundleReadAdmissionConcurrentStopAndFinishLeavesZeroCountersAndReadmitsPath() {
        let pool = RendererBundleSchemeHandler.BundleReadAdmissionPool(
            maxConcurrent: 1,
            maxStalledTotal: 4
        )
        let queueA = DispatchQueue(label: "r59.q01.stop", attributes: .concurrent)
        let queueB = DispatchQueue(label: "r59.q01.finish", attributes: .concurrent)

        for i in 0..<200 {
            let path = "/bundle/index.html"
            let acquired = pool.tryAcquireForTesting(pathKey: path)
            XCTAssertNotNil(acquired, "Iteration \(i) must readmit path immediately")
            guard let ticket = acquired else { return }

            let startGate = DispatchGroup()
            startGate.enter()
            let doneGroup = DispatchGroup()
            doneGroup.enter()
            queueA.async {
                startGate.wait()
                ticket.markTimedOut()
                doneGroup.leave()
            }
            doneGroup.enter()
            queueB.async {
                startGate.wait()
                ticket.finishPhysicalWork()
                doneGroup.leave()
            }
            startGate.leave()
            XCTAssertEqual(doneGroup.wait(timeout: .now() + 2.0), .success)

            let counts = pool.countsForTesting
            XCTAssertEqual(counts.active, 0, "Iteration \(i): active count must return to 0")
            XCTAssertEqual(counts.stalled, 0, "Iteration \(i): stalled count must return to 0 with no orphan record")
            XCTAssertEqual(counts.pending, 0, "Iteration \(i): pending count must return to 0")
        }

        let finalTicket = pool.tryAcquireForTesting(pathKey: "/bundle/index.html")
        XCTAssertNotNil(finalTicket)
        finalTicket?.finishPhysicalWork()
        XCTAssertEqual(pool.countsForTesting.active, 0)
        XCTAssertEqual(pool.countsForTesting.stalled, 0)
    }

    // MARK: - Q-F02 (P1): Stopping Follow retires blocked tail-read slot so 5th healthy document reloads

    @MainActor
    func testQ59_02_StoppingFollowOnFourBlockedTailReadsAdmitsHealthyFifthReload() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let tracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 4, maxPerPathSlots: 1, maxStalledTotal: 16)
        let stallGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { stallGate.signal() } }

        let enteredLock = NSLock()
        var enteredPaths: Set<String> = []
        var controllers: [PreviewViewController] = []

        for i in 0..<4 {
            let fileURL = rootDir.appendingPathComponent("follow-hung-\(i).md")
            try "# Initial \(i)\n".write(to: fileURL, atomically: true, encoding: .utf8)

            let vc = PreviewViewController()
            vc.physicalReloadTracker = tracker
            vc.fileReadTimeoutIntervalForTesting = 15.0
            vc.loadView()
            let prepDone = expectation(description: "prepare hung \(i)")
            vc.preparePreviewOfFile(at: fileURL) { _ in prepDone.fulfill() }
            wait(for: [prepDone], timeout: 3.0)
            vc.enableFollowAndSimulateCommittedForTesting(content: "# Initial \(i)\n")

            vc.reloadFileReaderForTesting = { url, _, _, _, _, _, _, _ in
                enteredLock.lock()
                enteredPaths.insert(url.lastPathComponent)
                enteredLock.unlock()
                _ = stallGate.wait(timeout: .now() + 5.0)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            }
            vc.triggerFollowTailReloadForTesting()
            let name = fileURL.lastPathComponent
            XCTAssertTrue(waitUntil(timeout: 2.0) {
                enteredLock.lock(); defer { enteredLock.unlock() }
                return enteredPaths.contains(name)
            }, "Follow tail read \(i) must enter physical reload reader")

            // Stop Follow before the 15s deadline: must retire physical slot to stalled!
            vc.stopFollowingForTesting()
            controllers.append(vc)
        }

        XCTAssertEqual(tracker.countsForTesting.active, 0, "All 4 stopped Follow tail reads must vacate active slots")
        XCTAssertEqual(tracker.countsForTesting.stalled, 4, "All 4 stopped Follow tail reads must move into stalled quarantine")

        let healthyURL = rootDir.appendingPathComponent("healthy-fifth-reload.md")
        try "# Healthy Before\n".write(to: healthyURL, atomically: true, encoding: .utf8)
        let healthyVC = PreviewViewController()
        healthyVC.physicalReloadTracker = tracker
        healthyVC.fileReadTimeoutIntervalForTesting = 3.0
        healthyVC.loadView()
        let prep5 = expectation(description: "prepare healthy 5th")
        healthyVC.preparePreviewOfFile(at: healthyURL) { _ in prep5.fulfill() }
        wait(for: [prep5], timeout: 3.0)
        healthyVC.setWebViewLoadedForTesting(true)
        healthyVC.evalScriptRunnerForTesting = { _, cb in cb(["status": "completed"], nil) }
        healthyVC.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }

        try "# Healthy After Reload\n".write(to: healthyURL, atomically: true, encoding: .utf8)
        let reloadDone = expectation(description: "5th healthy reload completes")
        var reloadOutcome: QuickLookReloadOutcome?
        healthyVC.triggerManualReloadForTesting { outcome in
            reloadOutcome = outcome
            reloadDone.fulfill()
        }
        wait(for: [reloadDone], timeout: 3.0)
        XCTAssertEqual(reloadOutcome, .succeeded, "5th healthy document must reload without starving behind stopped Follow readers")
        XCTAssertEqual(healthyVC.pendingMarkdownForTesting, "# Healthy After Reload\n")

        for _ in 0..<4 { stallGate.signal() }
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            tracker.countsForTesting.active == 0 && tracker.countsForTesting.stalled == 0
        })
        _ = controllers
    }

    // MARK: - Q-F03 (P1): Early ReadingJourneyStore.save before deferred hydration persists merged [C, A, B]

    func testQ59_03_EarlySaveBeforeDeferredHydrationPersistsMergedHistoryOnDisk() throws {
        let defaults = try makeIsolatedDefaults("q03")
        let snapA = ReadingSnapshot(id: "h1-a", hash: "ha", index: 1, top: 10, scrollY: 120, zoom: 1.0)
        let snapB = ReadingSnapshot(id: "h1-b", hash: "hb", index: 2, top: 20, scrollY: 240, zoom: 1.25)
        let snapC = ReadingSnapshot(id: "h1-c", hash: "hc", index: 3, top: 30, scrollY: 360, zoom: 1.1)

        struct SeedEntry: Codable {
            var path: String
            var state: ReadingSnapshot
        }
        let seededData = try JSONEncoder().encode([
            SeedEntry(path: "/tmp/q03-A.md", state: snapA),
            SeedEntry(path: "/tmp/q03-B.md", state: snapB),
        ])

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }

        let writesLock = NSLock()
        var writtenPayloads: [Data] = []

        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return seededData
            },
            initialLoadTimeoutForTesting: 2.0,
            persistenceWriterForTesting: { (data: Data) in
                writesLock.lock()
                writtenPayloads.append(data)
                writesLock.unlock()
                defaults.set(data, forKey: "readingSnapshots.v1")
            }
        )

        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        store.save(snapC, for: URL(fileURLWithPath: "/tmp/q03-C.md"), canonicalPath: "/tmp/q03-C.md")

        loaderRelease.signal()
        XCTAssertTrue(store.waitForPersistenceForTesting(timeout: 2.0))

        writesLock.lock()
        let finalData = writtenPayloads.last
        writesLock.unlock()
        let decoded = try JSONDecoder().decode([SeedEntry].self, from: try XCTUnwrap(finalData))
        XCTAssertEqual(decoded.map(\.path), ["/tmp/q03-C.md", "/tmp/q03-A.md", "/tmp/q03-B.md"],
                       "Final persisted snapshot MUST contain merged [C, A, B] instead of overwriting with [C]")
        XCTAssertEqual(store.state(canonicalPath: "/tmp/q03-A.md")?.scrollY, 120)
        XCTAssertEqual(store.state(canonicalPath: "/tmp/q03-B.md")?.scrollY, 240)
        XCTAssertEqual(store.state(canonicalPath: "/tmp/q03-C.md")?.scrollY, 360)
    }

    // MARK: - Q-F04 (P1): Failed local synchronize() stays pending and actually retries on Retry

    @MainActor
    func testQ59_04_FailedLocalSynchronizeRemainsPendingAndRetriesUntilSuccess() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let plistURL = rootDir.appendingPathComponent("q04-shared.plist")
        let defaults = try makeIsolatedDefaults("q04")
        let sharedStore = SharedPreferenceStore(fileURL: plistURL)
        let pref = AppearancePreference(
            sharedStore: sharedStore,
            localStore: defaults,
            migrateFromAppGroup: false,
            deferLocalStoreIO: false
        )
        pref.hostWindowFrameDebounceForTesting = 0.02

        var syncAttempts = 0
        var shouldSucceed = false
        pref.localStoreSynchronizeForTesting = {
            syncAttempts += 1
            return shouldSucceed
        }

        pref.hostWindowFrame = NSRect(x: 100, y: 120, width: 900, height: 700)
        XCTAssertTrue(pref.hasPendingLocalPreferenceWrites)

        let firstFlush = expectation(description: "first flush fails sync")
        var firstOK = true
        pref.flushLocalPreferencesAsync(timeout: 2.0) { ok in
            firstOK = ok
            firstFlush.fulfill()
        }
        wait(for: [firstFlush], timeout: 3.0)
        XCTAssertFalse(firstOK, "First flush must fail when local synchronize returns false")
        XCTAssertEqual(syncAttempts, 1)
        XCTAssertTrue(pref.hasPendingLocalPreferenceWrites, "Unsynchronized local write must remain pending")

        // Retry WITHOUT another edit while synchronizer still fails: must actually re-invoke synchronize!
        let secondRetry = expectation(description: "retry while still failing")
        var secondOK = true
        pref.retrySaveSharedPreferencesAsync { ok in
            secondOK = ok
            secondRetry.fulfill()
        }
        wait(for: [secondRetry], timeout: 3.0)
        XCTAssertFalse(secondOK, "Retry must NOT claim success while local synchronize still fails")
        XCTAssertEqual(syncAttempts, 2, "Retry must actually call localStoreSynchronizeForTesting a second time")
        XCTAssertTrue(pref.hasPendingLocalPreferenceWrites)

        shouldSucceed = true
        let thirdRetry = expectation(description: "retry succeeds")
        var thirdOK = false
        pref.retrySaveSharedPreferencesAsync { ok in
            thirdOK = ok
            thirdRetry.fulfill()
        }
        wait(for: [thirdRetry], timeout: 3.0)
        XCTAssertTrue(thirdOK, "Retry must succeed once local synchronize succeeds")
        XCTAssertEqual(syncAttempts, 3)
        XCTAssertFalse(pref.hasPendingLocalPreferenceWrites)
    }

    // MARK: - Q-F05 (P1): Bundled KaTeX WOFF2 @font-face in Mermaid SVG passes Copy PNG, Save PNG & Save SVG

    func testQ59_05_BundledWOFF2FontFaceInMermaidSVGSucceedsForSVGAndPNGWhileExternalURLFails() {
        let validMathSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" width="240" height="80" viewBox="0 0 240 80">
          <style>
            @font-face {
              font-family: "KaTeX_Main";
              src: url("data:font/woff2;base64,d09GMgABAAAAAA==") format("woff2");
            }
            @font-face {
              font-family: "KaTeX_Math";
              src: url('data:application/font-woff2;base64,d09GMgABBBBBBB==') format('woff2');
            }
            .katex { font-family: KaTeX_Main, serif; }
          </style>
          <foreignObject x="10" y="10" width="200" height="50">
            <div xmlns="http://www.w3.org/1999/xhtml"><span class="katex">E = mc^2</span></div>
          </foreignObject>
        </svg>
        """
        let plan = DiagramRasterizer.rasterizationPlan(validMathSVG)
        XCTAssertNotNil(plan, "Bundled data:font/woff2;base64 @font-face inside <style> must be accepted")

        let externalFontSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" width="240" height="80" viewBox="0 0 240 80">
          <style>
            @font-face {
              font-family: "Evil";
              src: url("https://example.com/font.woff2") format("woff2");
            }
          </style>
          <rect width="200" height="60" fill="#fff"/>
        </svg>
        """
        XCTAssertNil(DiagramRasterizer.rasterizationPlan(externalFontSVG),
                     "External font URLs in <style> must still be rejected")

        let service = DiagramExportService()
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        service.rasterizeOverride = { _, completion in
            completion(.success(fakePNG))
            return {}
        }

        let svgDone = expectation(description: "SVG export succeeds")
        var svgResult: Result<Data, Error>?
        service.prepareData(DiagramExportRequest(
            id: "1", generation: "g1", action: "svg", svg: validMathSVG
        )) { res in
            svgResult = res
            svgDone.fulfill()
        }
        wait(for: [svgDone], timeout: 3.0)
        if case .success(let bytes) = svgResult {
            XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("data:font/woff2;base64,"))
        } else {
            XCTFail("Expected SVG export with bundled WOFF2 @font-face to succeed, got \(String(describing: svgResult))")
        }

        let pngDone = expectation(description: "PNG copy export succeeds")
        var pngResult: Result<Data, Error>?
        service.prepareData(DiagramExportRequest(
            id: "2", generation: "g1", action: "copy", svg: validMathSVG
        )) { res in
            pngResult = res
            pngDone.fulfill()
        }
        wait(for: [pngDone], timeout: 3.0)
        if case .success(let bytes) = pngResult {
            XCTAssertEqual(bytes, fakePNG)
        } else {
            XCTFail("Expected Copy PNG export with bundled WOFF2 @font-face to succeed, got \(String(describing: pngResult))")
        }
    }

    // MARK: - Q-F06 (P1): Sparse lazy LineIndex avoids scanning/allocating millions of indices on early-line error

    func testQ59_06_LazySparseLineIndexCapsCheckpointsAndStopsAtRequestedEarlyLine() {
        let prefix = "```mermaid\ngraph TD\n  A -->\n```\n"
        let massiveNewlines = String(repeating: "\n", count: 200_000)
        let doc = prefix + massiveNewlines

        let index = FeedbackMaterialContext.LineIndex(document: doc)
        XCTAssertEqual(index.storedCheckpointCountForTesting, 1)

        let ctx = FeedbackMaterialContext.captured(
            document: doc,
            url: URL(fileURLWithPath: "/tmp/huge-newlines.md"),
            first: 1,
            last: 4,
            lineIndex: index
        )
        XCTAssertEqual(ctx.sample, "```mermaid\ngraph TD\n  A -->\n```")
        XCTAssertEqual(index.storedCheckpointCountForTesting, 1,
                       "Early-line error must NOT scan or allocate checkpoints across 200,000 trailing newlines")

        let wrappedCtx = FeedbackMaterialContext.captured(
            document: doc,
            url: URL(fileURLWithPath: "/tmp/huge-newlines.mmd"),
            first: 2,
            last: 4,
            virtualWrapperLeadingLines: 1,
            virtualWrapperTrailingLines: 1,
            lineIndex: index
        )
        XCTAssertEqual(wrappedCtx.sample, "```mermaid\ngraph TD\n  A -->")
        XCTAssertEqual(index.storedCheckpointCountForTesting, 1,
                       "Wrapped early-line clamping must NOT force an EOF scan")

        XCTAssertEqual(index.sliceLines(first: 50_000, last: 50_000, maxUTF8Bytes: 6000), "")
        XCTAssertLessThanOrEqual(index.storedCheckpointCountForTesting, 64)
    }

    // MARK: - Q-F07 (P1): Failed attachment journal durability barrier aborts before POST starts

    func testQ59_07_FailedAttachmentJournalDurabilityBarrierPreventsPOST() async throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let uploadsDir = rootDir.appendingPathComponent("q07-uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = uploadsDir

        let incident = ErrorFeedback.capture(.renderer, stage: "q07-durable")
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(
            document: "# Durable Test\n",
            sample: nil,
            originalURL: nil,
            provenance: "test",
            displayName: "doc.md"
        )
        draft.includeDocument = true
        let zipURL = try draft.prepareDocumentAttachment()
        let zipBytes = try Data(contentsOf: zipURL)
        let zipSHA = FeedbackAttachmentClient.digest(zipBytes)

        let revGen = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id)
        let prepared = try await FeedbackAttachmentCoordinator.shared.prepare(
            draft,
            zip: zipURL,
            expectedZipSHA256: zipSHA,
            expectedRevocationGeneration: revGen
        )

        var postCount = 0
        Round59MockUploadProtocol.lock.lock()
        Round59MockUploadProtocol.handler = { req in
            if req.httpMethod == "POST" {
                postCount += 1
            }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }
        Round59MockUploadProtocol.lock.unlock()

        PrivateFileWriter.durableDirSyncHookForTesting = { _ in
            errno = EIO
            return -1
        }
        defer { PrivateFileWriter.durableDirSyncHookForTesting = nil }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round59MockUploadProtocol.self]
        let client = FeedbackAttachmentClient(configuration: cfg)

        do {
            _ = try await FeedbackAttachmentCoordinator.shared.upload(
                incident: incident.id,
                expectedKey: prepared.key,
                expectedSHA256: zipSHA,
                sharePublic: false,
                client: client
            )
            XCTFail("Upload must fail when pre-POST journal durability sync fails")
        } catch {
            // Expected durability failure before POST.
        }
        XCTAssertEqual(postCount, 0, "POST must NEVER start when pre-POST journal durability barrier fails")
        XCTAssertNoThrow(try FeedbackAttachmentJob.loadMetadata(incident.id))
    }

    // MARK: - Q-F08 (P2): Automatic post-render save does not mark interaction or overwrite hydrated state

    func testQ59_08_AutomaticRenderSaveDeferredWhileHydrationPendingAndDoesNotMarkInteraction() throws {
        let defaults = try makeIsolatedDefaults("q08")
        let docPath = "/tmp/q08-doc.md"
        let docURL = URL(fileURLWithPath: docPath)
        let savedSnap = ReadingSnapshot(id: "section-5", hash: "s5", index: 5, top: 40, scrollY: 820, zoom: 1.25)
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
            initialLoadTimeoutForTesting: 2.0
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(store.isInitialLoadPendingForTesting)

        let docID = ReadingJourneyStore.documentID(canonicalPath: docPath)
        let autoTopBody: [String: Any] = [
            "action": "save",
            "generation": "gen-1",
            "documentId": docID,
            "automatic": true,
            "state": ["id": "top", "hash": "t0", "index": 0, "top": 0.0, "scrollY": 0.0, "zoom": 1.0]
        ]

        let badGenResult = ReadingJourneyBridge.handleBody(
            autoTopBody, webView: nil, url: docURL, canonicalPath: docPath,
            generation: "wrong-gen", allowNavigation: false, allowSave: true,
            allowSynchronousPathResolution: false, store: store
        )
        XCTAssertFalse(badGenResult.accepted)
        XCTAssertFalse(badGenResult.isUserInteraction)

        let autoResult = ReadingJourneyBridge.handleBody(
            autoTopBody, webView: nil, url: docURL, canonicalPath: docPath,
            generation: "gen-1", allowNavigation: false, allowSave: true,
            allowSynchronousPathResolution: false, store: store
        )
        XCTAssertTrue(autoResult.accepted)
        XCTAssertFalse(autoResult.isUserInteraction, "Automatic initial render save must NOT count as user interaction")

        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isInitialLoadPendingForTesting })
        XCTAssertEqual(store.state(canonicalPath: docPath)?.scrollY, 820,
                       "Hydrated saved position must NOT be overwritten by an automatic render save")

        let userBody: [String: Any] = [
            "action": "save",
            "generation": "gen-1",
            "documentId": docID,
            "state": ["id": "section-7", "hash": "s7", "index": 7, "top": 12.0, "scrollY": 990.0, "zoom": 1.25]
        ]
        let userResult = ReadingJourneyBridge.handleBody(
            userBody, webView: nil, url: docURL, canonicalPath: docPath,
            generation: "gen-1", allowNavigation: false, allowSave: true,
            allowSynchronousPathResolution: false, store: store
        )
        XCTAssertTrue(userResult.accepted)
        XCTAssertTrue(userResult.isUserInteraction)
        XCTAssertEqual(store.state(canonicalPath: docPath)?.scrollY, 990)
    }

    // MARK: - Q-F09 (P2): Early record during first-run migration preserves migrated entries

    @MainActor
    func testQ59_09_FirstRunMigrationPreservedWhenDocumentOpenedBeforeHydrationBothOrdersAndClear() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urlA = rootDir.appendingPathComponent("q09-A.md")
        let urlB = rootDir.appendingPathComponent("q09-B.md")
        let urlC = rootDir.appendingPathComponent("q09-C.md")
        for u in [urlA, urlB, urlC] { try "# doc\n".write(to: u, atomically: true, encoding: .utf8) }

        // Order 1: migrate([A, B]) then early record(C) while initial defaults read is delayed.
        let defaults1 = try makeIsolatedDefaults("q09-1")
        let gate1 = DispatchSemaphore(value: 0)
        let entered1 = DispatchSemaphore(value: 0)
        defer { gate1.signal() }
        let hist1 = RecentDocumentHistory(defaults: defaults1, deferDefaultsIO: true, defaultsReaderForTesting: {
            entered1.signal()
            _ = gate1.wait(timeout: .now() + 2.0)
            return nil
        })
        XCTAssertEqual(entered1.wait(timeout: .now() + 2.0), .success)
        hist1.migrate([urlA, urlB])
        hist1.record(urlC)
        gate1.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { hist1.urls.count == 3 })
        XCTAssertEqual(hist1.urls.map { $0.lastPathComponent }, ["q09-C.md", "q09-A.md", "q09-B.md"])

        // Order 2: early record(C) BEFORE migrate([A, B]) while initial defaults read is delayed.
        let defaults2 = try makeIsolatedDefaults("q09-2")
        let gate2 = DispatchSemaphore(value: 0)
        let entered2 = DispatchSemaphore(value: 0)
        defer { gate2.signal() }
        let hist2 = RecentDocumentHistory(defaults: defaults2, deferDefaultsIO: true, defaultsReaderForTesting: {
            entered2.signal()
            _ = gate2.wait(timeout: .now() + 2.0)
            return nil
        })
        XCTAssertEqual(entered2.wait(timeout: .now() + 2.0), .success)
        hist2.record(urlC)
        hist2.migrate([urlA, urlB])
        gate2.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { hist2.urls.count == 3 })
        XCTAssertEqual(hist2.urls.map { $0.lastPathComponent }, ["q09-C.md", "q09-A.md", "q09-B.md"])

        // Order 3: explicit clear() cancels pending migration so old entries do NOT resurrect!
        let defaults3 = try makeIsolatedDefaults("q09-3")
        let gate3 = DispatchSemaphore(value: 0)
        let entered3 = DispatchSemaphore(value: 0)
        defer { gate3.signal() }
        let hist3 = RecentDocumentHistory(defaults: defaults3, deferDefaultsIO: true, defaultsReaderForTesting: {
            entered3.signal()
            _ = gate3.wait(timeout: .now() + 2.0)
            return nil
        })
        XCTAssertEqual(entered3.wait(timeout: .now() + 2.0), .success)
        hist3.migrate([urlA, urlB])
        hist3.clear()
        gate3.signal()
        let flushDone = expectation(description: "clear flush finishes")
        hist3.waitForPendingPersistenceAsync(timeout: 2.0) { _ in flushDone.fulfill() }
        wait(for: [flushDone], timeout: 3.0)
        XCTAssertTrue(hist3.urls.isEmpty, "Explicit Clear Menu must not resurrect migrated entries")
    }

    // MARK: - Q-F10 (P2): Pre-hydration move/replacement does not resurrect obsolete path on hydration

    @MainActor
    func testQ59_10_PreHydrationMoveAndReplaceFilterObsoletePathOnHydration() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urlA = rootDir.appendingPathComponent("q10-A.md")
        let urlB = rootDir.appendingPathComponent("q10-B.md")
        let urlX = rootDir.appendingPathComponent("q10-X.md")
        for u in [urlA, urlB, urlX] { try "# doc\n".write(to: u, atomically: true, encoding: .utf8) }

        let defaults = try makeIsolatedDefaults("q10")
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        defer { gate.signal() }

        let hist = RecentDocumentHistory(defaults: defaults, deferDefaultsIO: true, defaultsReaderForTesting: {
            entered.signal()
            _ = gate.wait(timeout: .now() + 2.0)
            return [urlA.standardizedFileURL.path, urlX.standardizedFileURL.path]
        })
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)

        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in true }
        hist.record(urlA)
        let moveDone = expectation(description: "pre-hydration move settled")
        hist.recordMountedDocumentURLChange(from: urlA, to: urlB) {
            moveDone.fulfill()
        }
        wait(for: [moveDone], timeout: 2.0)
        XCTAssertEqual(hist.urls.map { $0.lastPathComponent }, ["q10-B.md"])

        gate.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { hist.urls.count == 2 })
        XCTAssertEqual(hist.urls.map { $0.lastPathComponent }, ["q10-B.md", "q10-X.md"],
                       "Obsolete path A replaced before hydration must NOT be resurrected by hydration")
    }

    // MARK: - Q-F11 (P2): Stuck move probe does not block fast local move probes or Clear Menu

    @MainActor
    func testQ59_11_StuckMoveProbeDoesNotBlockFastMoveProbeOrClearMenu() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let hungOld = rootDir.appendingPathComponent("q11-hung-old.md")
        let hungNew = rootDir.appendingPathComponent("q11-hung-new.md")
        let fastOld = rootDir.appendingPathComponent("q11-fast-old.md")
        let fastNew = rootDir.appendingPathComponent("q11-fast-new.md")
        for u in [hungOld, hungNew, fastOld, fastNew] { try "# doc\n".write(to: u, atomically: true, encoding: .utf8) }

        let defaults = try makeIsolatedDefaults("q11")
        let hist = RecentDocumentHistory(defaults: defaults, deferDefaultsIO: false)
        hist.record(hungOld)
        hist.record(fastOld)

        let hungEntered = DispatchSemaphore(value: 0)
        let hungRelease = DispatchSemaphore(value: 0)
        defer { hungRelease.signal() }

        RecentDocumentHistory.moveProbeTimeoutForTesting = 0.2
        RecentDocumentHistory.mountedMoveClassifierForTesting = { old, _ in
            if old.lastPathComponent == "q11-hung-old.md" {
                hungEntered.signal()
                _ = hungRelease.wait(timeout: .now() + 3.0)
                return true
            }
            return true
        }

        let hungSettled = expectation(description: "hung probe times out cleanly")
        hist.recordMountedDocumentURLChange(from: hungOld, to: hungNew) {
            hungSettled.fulfill()
        }
        XCTAssertEqual(hungEntered.wait(timeout: .now() + 2.0), .success)

        let fastSettled = expectation(description: "fast move probe settles immediately")
        hist.recordMountedDocumentURLChange(from: fastOld, to: fastNew) {
            fastSettled.fulfill()
        }
        wait(for: [fastSettled], timeout: 1.5)
        XCTAssertFalse(hist.urls.map { $0.lastPathComponent }.contains("q11-fast-old.md"),
                       "Fast move probe must remove obsolete path without waiting behind blocked probe")
        XCTAssertTrue(hist.urls.map { $0.lastPathComponent }.contains("q11-fast-new.md"))

        hist.clear()
        XCTAssertTrue(hist.urls.isEmpty)
        wait(for: [hungSettled], timeout: 2.0)
        hungRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 0.5) { hist.urls.isEmpty })
    }

    // MARK: - Q-F12 (P2): Pre-hydration Quick Look scroll save merges with legacy scroll positions

    @MainActor
    func testQ59_12_PreHydrationScrollSaveMergesWithLegacyPositionsAndClearStaysCleared() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let plistURL = rootDir.appendingPathComponent("q12-shared.plist")
        let defaults = try makeIsolatedDefaults("q12")
        let sharedStore = SharedPreferenceStore(fileURL: plistURL)

        let legacyPayload: [[String: Any]] = [
            ["path": "/tmp/legacy-1.md", "scrollY": 420.0],
            ["path": "/tmp/legacy-2.md", "scrollY": 840.0],
        ]
        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        defer { readRelease.signal() }

        let pref = AppearancePreference(
            sharedStore: sharedStore,
            localStore: defaults,
            migrateFromAppGroup: false,
            deferLocalStoreIO: true,
            localStoreArrayReaderForTesting: { _ in
                readEntered.signal()
                _ = readRelease.wait(timeout: .now() + 2.0)
                return legacyPayload
            }
        )
        pref.localPrefsDebounceForTesting = 0.02
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)
        pref.setScrollPosition(for: "/tmp/new-doc.md", value: 150.0)

        readRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            pref.getScrollPosition(for: "/tmp/legacy-1.md") == 420.0
        }, "Legacy scroll position must be preserved via pre-hydration merge")
        XCTAssertEqual(pref.getScrollPosition(for: "/tmp/new-doc.md"), 150.0)
        XCTAssertEqual(pref.getScrollPosition(for: "/tmp/legacy-2.md"), 840.0)

        // Separate clear test: clearScrollPositions() before hydration must stay cleared!
        let defaults2 = try makeIsolatedDefaults("q12-clear")
        let clearEntered = DispatchSemaphore(value: 0)
        let clearRelease = DispatchSemaphore(value: 0)
        defer { clearRelease.signal() }
        let pref2 = AppearancePreference(
            sharedStore: sharedStore,
            localStore: defaults2,
            migrateFromAppGroup: false,
            deferLocalStoreIO: true,
            localStoreArrayReaderForTesting: { _ in
                clearEntered.signal()
                _ = clearRelease.wait(timeout: .now() + 2.0)
                return legacyPayload
            }
        )
        XCTAssertEqual(clearEntered.wait(timeout: .now() + 2.0), .success)
        pref2.clearScrollPositions()
        clearRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { pref2.hasHydratedLocalPreferences })
        XCTAssertNil(pref2.getScrollPosition(for: "/tmp/legacy-1.md"),
                     "Explicit clearScrollPositions before hydration must NOT resurrect legacy entries")
    }

    // MARK: - Q-F13 (P2) & Q-F21 (P3): Explicit shared "system" wins in both read orders & deferred activeLanguage is "bundle-default"

    @MainActor
    func testQ59_13_And_21_ExplicitSharedSystemWinsBothReadOrdersAndDeferredStartupActiveLanguageIsBundleDefault() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }

        func runOrder(sharedFirst: Bool) throws -> (applied: [String], observed: [String], startupActiveLang: String?) {
            let defaults = try makeIsolatedDefaults("q13-\(sharedFirst)")
            defaults.set(["de"], forKey: "AppleLanguages")
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "system")

            let plistURL = rootDir.appendingPathComponent("q13-\(sharedFirst)-\(UUID().uuidString).plist")
            try (["uiLanguage": "system", "theme": "dark"] as NSDictionary).write(to: plistURL)

            let appleGate = DispatchSemaphore(value: 0)
            let appleEntered = DispatchSemaphore(value: 0)
            defer { appleGate.signal() }
            if sharedFirst {
                LocalizationManager.appleLanguagesReaderForTesting = { _ in
                    appleEntered.signal()
                    _ = appleGate.wait(timeout: .now() + 2.0)
                    return ["de"]
                }
            } else {
                LocalizationManager.appleLanguagesReaderForTesting = { _ in ["de"] }
            }

            let historyURL = rootDir.appendingPathComponent("q13-history-\(UUID().uuidString).json")
            let history = SettingsHistoryStore(fileURL: historyURL)
            let sharedStore = SharedPreferenceStore(fileURL: plistURL)
            let pref = AppearancePreference(
                sharedStore: sharedStore,
                localStore: defaults,
                migrateFromAppGroup: false,
                history: history,
                useCachedInitialRead: true,
                deferHostBootstrap: false,
                deferLocalStoreIO: false
            )
            var applied: [String] = []
            var observed: [String] = []
            pref.applyLocalLanguage = { code in
                applied.append(code)
                LocalizationManager.apply(languageCode: code)
            }
            pref.applyObservedLanguage = { code in
                observed.append(code)
                LocalizationManager.apply(languageCode: code)
            }
            pref.startDiagnosticSession(environment: [
                "languagePreference": "system",
                "activeLanguage": "bundle-default",
            ])

            if !sharedFirst {
                LocalizationManager.hydratePersistedLaunchPreferenceAsync(defaults: defaults)
                XCTAssertTrue(waitUntil(timeout: 2.0) {
                    LocalizationManager.hasHydratedPersistedLaunchPreference(defaults: defaults)
                })
            }

            let bootstrapDone = expectation(description: "bootstrap \(sharedFirst)")
            pref.startAsyncHostBootstrap(migrateFromAppGroup: false, legacyDefaults: nil, lockTimeout: 1.0) {
                bootstrapDone.fulfill()
            }
            if sharedFirst {
                LocalizationManager.hydratePersistedLaunchPreferenceAsync(defaults: defaults)
                wait(for: [bootstrapDone], timeout: 3.0)
                _ = appleEntered.wait(timeout: .now() + 1.0)
                appleGate.signal()
                XCTAssertTrue(waitUntil(timeout: 2.0) {
                    LocalizationManager.hasHydratedPersistedLaunchPreference(defaults: defaults)
                })
            } else {
                wait(for: [bootstrapDone], timeout: 3.0)
            }

            _ = pref.observePreferenceChanges()
            let activeLang = history.snapshot().startups.last?.environment["activeLanguage"]
            return (applied, observed, activeLang)
        }

        let orderA = try runOrder(sharedFirst: true)
        let orderB = try runOrder(sharedFirst: false)
        XCTAssertEqual(orderA.applied.last, "system", "Shared-first order must apply explicit shared 'system'")
        XCTAssertEqual(orderB.applied.last, "system", "AppleLanguages-first order must apply explicit shared 'system'")
        XCTAssertTrue(orderA.observed.isEmpty, "Next activation must NOT spuriously flip language (shared-first)")
        XCTAssertTrue(orderB.observed.isEmpty, "Next activation must NOT spuriously flip language (AppleLanguages-first)")
        XCTAssertEqual(orderA.startupActiveLang, "bundle-default",
                       "Q-F21: Deferred startup with system language must record 'bundle-default', never 'invalid'")
        XCTAssertEqual(orderB.startupActiveLang, "bundle-default",
                       "Q-F21: Deferred startup with system language must record 'bundle-default', never 'invalid'")
    }

    // MARK: - Q-F14 (P2): Late startup environment update persists during blocked write and after completed flush

    func testQ59_14_LateStartupEnvironmentUpdatePersistsDuringAndAfterInitialFlush() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let historyURL = rootDir.appendingPathComponent("q14-history.json")
        let store = SettingsHistoryStore(fileURL: historyURL)
        store.startSession(
            settings: ["uiLanguage": "system"],
            environment: ["languagePreference": "system", "applicationLanguages": "unknown"]
        )

        // Phase 1: Flush initial placeholder to disk, then deliver late environment update AFTER flush.
        store.flush()
        store.updateCurrentSessionStartupEnvironment(["applicationLanguages": "zh-Hans,en"])
        store.flush()
        XCTAssertEqual(store.snapshot().startups.last?.environment["applicationLanguages"], "zh-Hans,en")

        let reloaded1 = SettingsHistoryStore(fileURL: historyURL)
        XCTAssertEqual(reloaded1.snapshot().startups.last?.environment["applicationLanguages"], "zh-Hans,en",
                       "Late update after completed flush must replace placeholder on disk")

        // Phase 2: Deliver another update DURING a blocked write and verify it is NOT retired!
        let writeEntered = DispatchSemaphore(value: 0)
        let writeRelease = DispatchSemaphore(value: 0)
        defer { writeRelease.signal() }
        var armed = true
        store.beforeWriteForTesting = {
            if armed {
                armed = false
                writeEntered.signal()
                _ = writeRelease.wait(timeout: .now() + 2.0)
            }
        }
        store.updateCurrentSessionStartupEnvironment(["applicationLanguages": "de,en"])
        let flushDone = expectation(description: "blocked flush returns")
        DispatchQueue.global(qos: .utility).async {
            store.flush()
            flushDone.fulfill()
        }
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2.0), .success)
        store.updateCurrentSessionStartupEnvironment(["applicationLanguages": "fr,en"])
        writeRelease.signal()
        wait(for: [flushDone], timeout: 3.0)

        store.flush()
        let reloaded2 = SettingsHistoryStore(fileURL: historyURL)
        XCTAssertEqual(reloaded2.snapshot().startups.last?.environment["applicationLanguages"], "fr,en",
                       "Update arriving during an in-flight write must survive and persist on disk")
    }

    // MARK: - Q-F15 (P2): UpdateRestorationManager recovery clear never synchronously reads defaults on main under lock

    @MainActor
    func testQ59_15_UpdateRestorationRecoveryClearNeverReadsDefaultsSynchronouslyOnMain() throws {
        let spy = Round59SpyDefaults()
        let missingPath = "/tmp/q15-unavailable.md"
        spy.set(true, forKey: "pendingUpdate")
        spy.set(missingPath, forKey: "lastOpenedFilePath")

        let manager = UpdateRestorationManager(store: spy)
        let opener = Round59DummyOpener()
        let recoveryDone = expectation(description: "EIO restoration finishes recovery")
        manager.availabilityProbeForTesting = { _ in
            .failed(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
        }
        manager.unavailablePresenterForTesting = { _, _, _, _, _ in
            recoveryDone.fulfill()
        }
        manager.restorationFailurePresenterForTesting = { _, _ in
            recoveryDone.fulfill()
        }
        manager.restoreLastOpenedFile(controller: opener, delay: 0.02)
        wait(for: [recoveryDone], timeout: 3.0)
        XCTAssertTrue(opener.openedURLs.isEmpty)
        XCTAssertTrue(spy.mainThreadStringLookups.isEmpty,
                      "Recovery clear after EIO probe must NEVER read UserDefaults synchronously on main thread; saw \(spy.mainThreadStringLookups)")

        let spy2 = Round59SpyDefaults()
        spy2.set("/tmp/q15-old.md", forKey: "lastOpenedFilePath")
        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        defer { readRelease.signal() }
        spy2.onStringLookup = { key, isMain in
            XCTAssertFalse(isMain, "Uncached clearLastOpenedFile(ifMatchingPath:) must never read defaults on main thread")
            if key == "lastOpenedFilePath" {
                readEntered.signal()
                _ = readRelease.wait(timeout: .now() + 2.0)
            }
        }
        let manager2 = UpdateRestorationManager(store: spy2)
        manager2.clearLastOpenedFile(ifMatchingPath: "/tmp/q15-old.md")
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)
        manager2.saveLastOpenedFile(url: URL(fileURLWithPath: "/tmp/q15-new.md"))
        readRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            spy2.object(forKey: "lastOpenedFilePath") as? String == "/tmp/q15-new.md"
        }, "Delayed uncached clear must NEVER erase a subsequently opened document")
    }

    // MARK: - Q-F16 (P2): Queued HostFileMonitor cancelled/bounded on startup fallback so healthy monitor installs

    @MainActor
    func testQ59_16_TimedOutQueuedFileMonitorsDoNotStarveHealthyFifthMonitor() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urls = try (0..<5).map { idx -> URL in
            let u = rootDir.appendingPathComponent("q16-\(idx).md")
            try "# Monitor \(idx)\n".write(to: u, atomically: true, encoding: .utf8)
            return u
        }

        let blockGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { blockGate.signal() } }
        let enteredLock = NSLock()
        var enteredFirstTwo: Set<String> = []
        var lateQueuedOpenCount = 0

        let firstTwo = (0..<2).map { _ in
            HostFileMonitor(
                startupTimeout: 10.0,
                revisionProvider: { _ in nil },
                openDescriptor: { url in
                    enteredLock.lock()
                    enteredFirstTwo.insert(url.lastPathComponent)
                    enteredLock.unlock()
                    _ = blockGate.wait(timeout: .now() + 5.0)
                    return -1
                }
            )
        }
        let queuedTwo = (0..<2).map { _ in
            HostFileMonitor(
                startupTimeout: 0.08,
                revisionProvider: { _ in nil },
                openDescriptor: { _ in
                    enteredLock.lock()
                    lateQueuedOpenCount += 1
                    enteredLock.unlock()
                    _ = blockGate.wait(timeout: .now() + 5.0)
                    return -1
                }
            )
        }
        let fifthInstalled = expectation(description: "healthy 5th monitor opens descriptor and installs event source")
        let fifth = HostFileMonitor(
            startupTimeout: 2.0,
            openDescriptor: { url in
                let fd = Darwin.open(url.path, O_EVTONLY)
                if fd >= 0 { fifthInstalled.fulfill() }
                return fd
            }
        )
        defer {
            for m in firstTwo + queuedTwo + [fifth] { m.stop() }
        }

        for i in 0..<2 {
            firstTwo[i].start(
                url: urls[i],
                pollingInterval: 10.0,
                isStillActive: { true },
                onInitialRevision: { _ in },
                onPollRevision: { _ in },
                onWriteEvent: {},
                onRenameOrDelete: {}
            )
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            enteredLock.lock(); defer { enteredLock.unlock() }
            return enteredFirstTwo.count == 2
        })

        for i in 0..<2 {
            queuedTwo[i].start(
                url: urls[2 + i],
                pollingInterval: 10.0,
                isStillActive: { true },
                onInitialRevision: { _ in },
                onPollRevision: { _ in },
                onWriteEvent: {},
                onRenameOrDelete: {}
            )
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            queuedTwo.allSatisfy { $0.isStartupFallbackActiveForTesting }
        }, "Both queued monitors must enter startup fallback")

        blockGate.signal()
        blockGate.signal()

        fifth.start(
            url: urls[4],
            pollingInterval: 10.0,
            isStillActive: { true },
            onInitialRevision: { _ in },
            onPollRevision: { _ in },
            onWriteEvent: {},
            onRenameOrDelete: {}
        )
        wait(for: [fifthInstalled], timeout: 3.0)
        enteredLock.lock()
        let lateOpens = lateQueuedOpenCount
        enteredLock.unlock()
        XCTAssertEqual(lateOpens, 0, "Queued monitors retired on fallback must not run physical open after capacity frees")
    }

    // MARK: - Q-F17 (P2): Rejected inline image referenced via multiple URL aliases is read only once

    func testQ59_17_RejectedInlineImageReadOnlyOnceAcrossMultipleQueryStringAliases() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let mdURL = rootDir.appendingPathComponent("q17.md")
        let bigImgURL = rootDir.appendingPathComponent("big.png")
        let smallImgURL = rootDir.appendingPathComponent("small.png")
        try Data(repeating: 0x41, count: 16_384).write(to: bigImgURL)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: smallImgURL)

        let md = """
        ![](big.png?v=1)
        ![](big.png?v=2)
        ![](big.png?v=3)
        ![](big.png?v=4)
        ![](big.png?v=5)
        ![](small.png?a=1)
        ![](small.png?a=2)
        """
        try md.write(to: mdURL, atomically: true, encoding: .utf8)

        // IPC budget rejects big.png's serialized JSON data URL (~21.8 KiB > 16 KiB) while accepting small.png.
        let limits = MarkdownImageDataCollector.Limits(
            maxImageCount: 20,
            maxImageBytes: 32_768,
            maxTotalBytes: 65_536,
            maxInlineTotalBytes: 32_768,
            maxSerializedIPCBytes: 16_384
        )

        var readsByName: [String: Int] = [:]
        MarkdownImageDataCollector.onInlineReadAttemptForTesting = { url in
            readsByName[url.lastPathComponent, default: 0] += 1
        }
        defer { MarkdownImageDataCollector.onInlineReadAttemptForTesting = nil }

        let result = MarkdownImageDataCollector.analyze(
            from: mdURL,
            content: md,
            limits: limits
        )
        XCTAssertEqual(readsByName["big.png"], 1,
                       "Rejected over-budget canonical image must be read only ONCE across all 5 URL aliases")
        XCTAssertEqual(readsByName["small.png"], 1,
                       "Accepted canonical image must be read once and shared across aliases")
        XCTAssertNotNil(result.inlinePayload.aliases["small.png?a=1"])
        XCTAssertNotNil(result.inlinePayload.aliases["small.png?a=2"])
        XCTAssertNil(result.inlinePayload.aliases["big.png?v=1"])
    }

    // MARK: - Q-F18 (P2): DiagramExportService validates SVG off-main and cancels superseded copy

    @MainActor
    func testQ59_18_DiagramExportValidatesOffMainAndCancelsPendingCopyValidation() {
        let service = DiagramExportService()
        let validSVG = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"120\" height=\"60\" viewBox=\"0 0 120 60\"><rect width=\"120\" height=\"60\" fill=\"#fff\"/></svg>"

        let valEntered = DispatchSemaphore(value: 0)
        let valRelease = DispatchSemaphore(value: 0)
        defer { valRelease.signal() }

        var observedIsMainValues: [Bool] = []
        let obsLock = NSLock()
        service.onValidationThreadForTesting = { isMain in
            obsLock.lock()
            observedIsMainValues.append(isMain)
            let isFirst = (observedIsMainValues.count == 1)
            obsLock.unlock()
            if isFirst {
                valEntered.signal()
                _ = valRelease.wait(timeout: .now() + 2.0)
            }
        }
        service.rasterizeOverride = { _, completion in
            completion(.success(Data([0x89, 0x50, 0x4E, 0x47])))
            return {}
        }

        let copyCancelled = expectation(description: "first copy cancelled during validation")
        var copyResult: Result<Data, Error>?
        service.prepareData(DiagramExportRequest(
            id: "1", generation: "g1", action: "copy", svg: validSVG
        )) { res in
            copyResult = res
            copyCancelled.fulfill()
        }
        XCTAssertEqual(valEntered.wait(timeout: .now() + 2.0), .success)

        let saveDone = expectation(description: "confirmed save succeeds")
        var saveResult: Result<Data, Error>?
        service.prepareData(DiagramExportRequest(
            id: "2", generation: "g1", action: "svg", svg: validSVG
        )) { res in
            saveResult = res
            saveDone.fulfill()
        }

        service.cancelPendingCopies()
        valRelease.signal()

        wait(for: [copyCancelled, saveDone], timeout: 3.0)
        if case .failure(let err) = copyResult {
            XCTAssertEqual((err as NSError).code, CocoaError.userCancelled.rawValue)
        } else {
            XCTFail("Pending copy validation should be cancelled by cancelPendingCopies()")
        }
        if case .success = saveResult {
            // Expected.
        } else {
            XCTFail("Confirmed save must not be cancelled by cancelPendingCopies(); got \(String(describing: saveResult))")
        }
        obsLock.lock()
        let mains = observedIsMainValues
        obsLock.unlock()
        XCTAssertFalse(mains.isEmpty)
        XCTAssertTrue(mains.allSatisfy { !$0 }, "SVG validation MUST run off the main thread")
    }

    // MARK: - Q-F19 (P2): Cached image-error capture never reads probe defaults synchronously on main

    @MainActor
    func testQ59_19_CachedImageCaptureNeverReadsProbeDefaultsSynchronouslyOnMain() {
        let spy = Round59SpyDefaults()
        spy.set("rendered", forKey: "quickLookLastProbeResult")
        let prevProvider = ErrorFeedback.probeDefaultsProvider
        ErrorFeedback.probeDefaultsProvider = { spy }
        ErrorFeedback.resetCachedQuickLookProbeResultForTesting()
        defer {
            ErrorFeedback.probeDefaultsProvider = prevProvider
            ErrorFeedback.resetCachedQuickLookProbeResultForTesting()
        }

        let beforeHydration = ErrorFeedback.capture(.images, stage: "q19-before", useCachedPreferences: true)
        XCTAssertTrue(spy.mainThreadStringLookups.isEmpty,
                      "Cached image-error capture must NEVER read probe defaults synchronously on main thread")
        XCTAssertTrue(beforeHydration.isValid)
        XCTAssertTrue(beforeHydration.previewTest == "unavailable" || beforeHydration.previewTest == "rendered")

        for outcome in ["rendered", "unconfirmed", "evidence-unavailable", "setup-failed"] {
            ErrorFeedback.updateCachedQuickLookProbeResult(outcome)
            let captured = ErrorFeedback.capture(.images, stage: "q19-\(outcome)", useCachedPreferences: true)
            XCTAssertEqual(captured.previewTest, outcome)
            XCTAssertTrue(captured.isValid)
        }
        XCTAssertTrue(spy.mainThreadStringLookups.isEmpty,
                      "Cached captures must never perform main-thread UserDefaults lookups")
    }

    // MARK: - Q-F20 (P2): Failed post-commit staging unlink is tracked and cleaned up safely on retry

    func testQ59_20_FailedPostCommitStagingUnlinkIsTrackedAndCleanedWithIdentityCheck() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let destURL = rootDir.appendingPathComponent("q20-report.md")
        let oldBytes = Data("# Old Report\n".utf8)
        let newBytes = Data("# New Report\n".utf8)
        try oldBytes.write(to: destURL)
        let approvedRev = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: destURL))

        PrivateFileWriter.resetUnresolvedPostCommitCleanupsForTesting()
        PrivateFileWriter.postCommitUnlinkHookForTesting = { _ in
            errno = EIO
            return -1
        }

        _ = try PrivateFileWriter.writeAtomicWithExpectation(
            newBytes,
            to: destURL,
            expectation: .replaceExisting(approvedRev)
        )
        XCTAssertEqual(try Data(contentsOf: destURL), newBytes,
                       "Destination must already hold committed replacement bytes")
        let tracked = PrivateFileWriter.unresolvedPostCommitCleanupURLs
        XCTAssertEqual(tracked.count, 1, "Failed post-commit staging unlink must be tracked")
        let leftoverStaging = try XCTUnwrap(tracked.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: leftoverStaging.path))

        PrivateFileWriter.postCommitUnlinkHookForTesting = nil
        let removed = PrivateFileWriter.retryUnresolvedPostCommitCleanups()
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftoverStaging.path))
        XCTAssertTrue(PrivateFileWriter.unresolvedPostCommitCleanupURLs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: destURL), newBytes)
    }
}
