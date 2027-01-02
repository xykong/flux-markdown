import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R22MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class R22MockSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var responseCount = 0
    var dataChunks: [Data] = []
    var finishCount = 0
    var failedError: Error?
    var onResponse: (() -> Void)?
    var onData: (() -> Void)?

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    func didReceive(_ response: URLResponse) {
        responseCount += 1
        onResponse?()
    }

    func didReceive(_ data: Data) {
        dataChunks.append(data)
        onData?()
    }

    func didFinish() {
        finishCount += 1
    }

    func didFailWithError(_ error: Error) {
        failedError = error
    }
}

private final class R22MockDocumentOpener: DocumentOpening {
    var openedURLs: [URL] = []
    var chooseAnotherCalls = 0
    func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
        openedURLs.append(url)
        completionHandler(nil, false, nil)
    }
    func openDocument(_ sender: Any?) {
        chooseAnotherCalls += 1
    }
}

final class Round22SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r22-shared")
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        PreviewFileReader.headChunkReaderForTesting = nil
        PreviewFileReader.fixedWidthChunkReaderForTesting = nil
        MarkdownImageDataCollector.statSecureNoFollowForTesting = nil
        MarkdownImageDataCollector.isMissingFileForTesting = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
        R22MockURLProtocol.handler = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.window?.close()
        }
        openedWindows.removeAll()
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        PreviewFileReader.headChunkReaderForTesting = nil
        PreviewFileReader.fixedWidthChunkReaderForTesting = nil
        MarkdownImageDataCollector.statSecureNoFollowForTesting = nil
        MarkdownImageDataCollector.isMissingFileForTesting = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
        R22MockURLProtocol.handler = nil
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
        let suite = "com.markdownquicklook.r22.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedPreferences() -> AppearancePreference {
        let storeURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        return AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: storeURL, alwaysReload: false),
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
    }

    private func makeIsolatedController(preferences: AppearancePreference? = nil) -> PreviewViewController {
        let vc = PreviewViewController()
        vc.appearancePreferences = preferences ?? makeIsolatedPreferences()
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        vc.eventMonitorInstaller = { _, _ in nil }
        vc.eventMonitorRemover = { _ in }
        vc.view.frame = NSRect(x: 0, y: 0, width: 760, height: 520)
        _ = vc.view
        vc.webView?.stopLoading()
        return vc
    }

    private func makeRevision(inode: UInt64 = 42, size: UInt64, sec: Int) -> PreviewFileRevision {
        PreviewFileRevision.syntheticForTesting(size: size, modifiedSec: sec, inode: inode)
    }

    private func findButton(in view: NSView, titleContains: String) -> NSButton? {
        if let b = view as? NSButton, b.title.contains(titleContains) { return b }
        for sub in view.subviews {
            if let found = findButton(in: sub, titleContains: titleContains) { return found }
        }
        return nil
    }

    private func collectTextFieldValues(in view: NSView) -> [String] {
        var result: [String] = []
        if let tf = view as? NSTextField { result.append(tf.stringValue) }
        for sub in view.subviews {
            result.append(contentsOf: collectTextFieldValues(in: sub))
        }
        return result
    }

    // MARK: - Q22-01 (P1): Destination publication guards absent & existing targets across PDF, Diagram & Report writers


    // MARK: - Q22-02: Case-insensitive vs case-sensitive volume destination key ordering

    func testQ22_02_DestinationQueueCaseInsensitiveVsCaseSensitiveOrdering() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q22-02", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let upper = dir.appendingPathComponent("Diagram.png")
        let lower = dir.appendingPathComponent("diagram.png")

        let keyInsensitiveA = DestinationPublicationQueue.canonicalDestinationKey(for: upper, volumeCaseSensitiveOverride: { _ in false })
        let keyInsensitiveB = DestinationPublicationQueue.canonicalDestinationKey(for: lower, volumeCaseSensitiveOverride: { _ in false })
        XCTAssertEqual(keyInsensitiveA, keyInsensitiveB)

        let keySensitiveA = DestinationPublicationQueue.canonicalDestinationKey(for: upper, volumeCaseSensitiveOverride: { _ in true })
        let keySensitiveB = DestinationPublicationQueue.canonicalDestinationKey(for: lower, volumeCaseSensitiveOverride: { _ in true })
        XCTAssertNotEqual(keySensitiveA, keySensitiveB)

        let queue = DestinationPublicationQueue()
        queue.volumeCaseSensitiveOverrideForTesting = { _ in false }
        let t1 = queue.reserveTicket()
        let t2 = queue.reserveTicket()
        let firstEntered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        var order: [String] = []
        let orderLock = NSLock()

        queue.enqueueConfirmedWriteWithOutcome(ticket: t1, to: upper) { isSuperseded, done in
            firstEntered.signal()
            _ = releaseFirst.wait(timeout: .now() + 3)
            orderLock.lock()
            order.append(isSuperseded() ? "t1-superseded" : "t1-wrote")
            orderLock.unlock()
            done(isSuperseded() ? .superseded : .succeeded)
        }
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 2), .success)

        queue.enqueueConfirmedWriteWithOutcome(ticket: t2, to: lower) { isSuperseded, done in
            orderLock.lock()
            order.append(isSuperseded() ? "t2-superseded" : "t2-wrote")
            orderLock.unlock()
            done(.succeeded)
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { queue.isTicketSupersededForTesting(t1, for: upper) })
        releaseFirst.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { queue.inFlightTicketCountForTesting == 0 })
        XCTAssertEqual(order, ["t1-superseded", "t2-wrote"])
    }

    // MARK: - Q22-03: Unstable first read is rejected after retry budget and recovers on later stable read

    @MainActor
    func testQ22_03_UnstableInitialReadRejectedThenRecoversOnStableRead() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q22-03.md")
        try "# Stable Final\n".write(to: doc, atomically: true, encoding: .utf8)
        let rev1 = try PreviewFileReader.revision(at: doc)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.setWebViewLoadedForTesting(true)
        var renderScripts: [String] = []
        vc.asyncScriptRunnerForTesting = { script, done in
            renderScripts.append(script)
            done(.success(["status": ["status": "completed"]]))
        }
        var prepareCalls = 0
        vc.prepareFileReaderForTesting = { _, _, _ in
            prepareCalls += 1
            return PreviewFileReader.Snapshot(
                content: "# Partial \(prepareCalls)\n",
                isTruncated: false,
                revision: rev1,
                changedDuringRead: true
            )
        }
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in nil }

        let prep = expectation(description: "prep unstable")
        vc.preparePreviewOfFile(at: doc) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)

        XCTAssertEqual(prepareCalls, 3)
        XCTAssertTrue(renderScripts.isEmpty, "Unstable 3rd prepare snapshot must NOT be published to DOM")
        XCTAssertFalse(vc.hasCommittedUsableRenderForTesting)
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .fileRead }))

        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            PreviewFileReader.Snapshot(content: "# Stable Final\n", isTruncated: false, revision: rev1, changedDuringRead: false)
        }
        var outcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { outcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { outcome == .succeeded && vc.hasCommittedUsableRenderForTesting })
        XCTAssertEqual(renderScripts.count, 1)
    }

    // MARK: - Q22-04: Head read stopping at cap distinguishes exact cap vs cap+1

    func testQ22_04_HeadReadAtExactCapDistinguishesCompleteVsTruncated() throws {
        let limit = 64
        let exactURL = isolation.rootDirectory.appendingPathComponent("q22-04-exact.md")
        let overURL = isolation.rootDirectory.appendingPathComponent("q22-04-over.md")
        try Data(repeating: 0x61, count: limit).write(to: exactURL)
        try Data(repeating: 0x62, count: limit + 1).write(to: overURL)

        PreviewFileReader.headChunkReaderForTesting = { fh, requested in
            try fh.read(upToCount: min(requested, limit))
        }
        let exactSnap = try PreviewFileReader.read(exactURL, limit: limit)
        XCTAssertFalse(exactSnap.isTruncated)
        XCTAssertEqual(exactSnap.rawData?.count, limit)

        let overSnap = try PreviewFileReader.read(overURL, limit: limit)
        XCTAssertTrue(overSnap.isTruncated, "File of length cap+1 must be marked truncated even when first chunk returns cap bytes")
        XCTAssertNil(overSnap.rawData, "Truncated head read must never expose partial rawData")
    }

    // MARK: - Q22-05: Initial Quick Look read enforces sampled symlink policy consistently

    @MainActor
    func testQ22_05_InitialReadUsesSampledSymlinkPolicy() throws {
        let target = isolation.rootDirectory.appendingPathComponent("q22-05-real.md")
        let link = isolation.rootDirectory.appendingPathComponent("q22-05-leaf.md")
        try "# Target\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.setWebViewLoadedForTesting(true)
        vc.metadataLookupForTesting = { url in (isSymlink: false, canonicalPath: url.path) }
        var observedRejectPolicy: Bool?
        vc.prepareFileReaderWithPolicyForTesting = { url, limit, rejectSymlink, shouldCancel in
            observedRejectPolicy = rejectSymlink
            return try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSymlink, shouldCancel: shouldCancel)
        }
        let exp1 = expectation(description: "prep regular-turned-symlink")
        vc.preparePreviewOfFile(at: link) { _ in exp1.fulfill() }
        wait(for: [exp1], timeout: 5.0)
        XCTAssertEqual(observedRejectPolicy, true)
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .fileRead }))

        let vc2 = makeIsolatedController()
        defer { vc2.viewWillDisappear() }
        vc2.setWebViewLoadedForTesting(true)
        vc2.asyncScriptRunnerForTesting = { _, done in done(.success(["status": ["status": "completed"]])) }
        vc2.metadataLookupForTesting = { _ in (isSymlink: true, canonicalPath: target.path) }
        var observedRejectPolicy2: Bool?
        vc2.prepareFileReaderWithPolicyForTesting = { url, limit, rejectSymlink, shouldCancel in
            observedRejectPolicy2 = rejectSymlink
            return try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSymlink, shouldCancel: shouldCancel)
        }
        let exp2 = expectation(description: "prep genuine symlink")
        vc2.preparePreviewOfFile(at: link) { _ in exp2.fulfill() }
        wait(for: [exp2], timeout: 5.0)
        XCTAssertEqual(observedRejectPolicy2, false)
        XCTAssertTrue(waitUntil(timeout: 3.0) { vc2.hasCommittedUsableRenderForTesting })
    }

    // MARK: - Q22-06: FileRevisionSnapshot compares ctime (changedSec/changedNsec)

    func testQ22_06_FileRevisionSnapshotTracksChangeTime() throws {
        var stA = stat()
        stA.st_mode = S_IFREG | 0o600
        stA.st_dev = 1
        stA.st_ino = 99
        stA.st_size = 128
        stA.st_mtimespec = timespec(tv_sec: 1000, tv_nsec: 0)
        stA.st_ctimespec = timespec(tv_sec: 1000, tv_nsec: 0)

        var stB = stA
        stB.st_ctimespec = timespec(tv_sec: 1005, tv_nsec: 0)

        let snapA = BoundedFileReader.FileRevisionSnapshot(stA)
        let snapB = BoundedFileReader.FileRevisionSnapshot(stB)
        XCTAssertNotEqual(snapA, snapB, "Same-size same-mtime rewrite with changed ctime must not compare equal")
        XCTAssertEqual(snapB.changedSec, 1005)
    }

    // MARK: - Q22-07 & Q22-08 & Q22-09 & Q22-10: Tail prefix digest, encoding continuity, displayedEndByte, fixed-width chunk carry

    func testQ22_07_08_09_10_TailReadIntegrityAndDecodedEndByte() throws {
        // Q22-09: Incomplete trailing UTF-8 sequence reduces displayedEndByte by trimmedTrailingBytes
        let validUTF8 = Data("hello ".utf8)
        let incompleteUTF8 = validUTF8 + Data([0xE4, 0xB8])
        let decoded = try DocumentTextDecoder.decode(incompleteUTF8, truncated: true)
        XCTAssertEqual(decoded.text, "hello ")
        XCTAssertEqual(decoded.trimmedTrailingBytes, 2)

        let snap = PreviewFileReader.Snapshot(
            content: decoded.text,
            isTruncated: true,
            revision: makeRevision(size: UInt64(incompleteUTF8.count), sec: 1),
            startByte: 0,
            hasIncompleteTrailingSequence: true,
            trimmedTrailingBytes: decoded.trimmedTrailingBytes
        )
        XCTAssertEqual(snap.displayedEndByte, UInt64(validUTF8.count))

        // Q22-10: UTF-16LE tail with odd-byte partial chunk reads carries bytes across chunks cleanly
        let utf16URL = isolation.rootDirectory.appendingPathComponent("q22-10-utf16.md")
        var utf16Payload = Data([0xFF, 0xFE])
        let lines = (1...20).map { "Line \($0) 内容\n" }.joined()
        utf16Payload.append(lines.data(using: .utf16LittleEndian)!)
        try utf16Payload.write(to: utf16URL)

        var chunkSizes = [3, 1, 5, 7, 3, 1]
        PreviewFileReader.fixedWidthChunkReaderForTesting = { fh, requested in
            let nextCap = chunkSizes.isEmpty ? 3 : chunkSizes.removeFirst()
            return try fh.read(upToCount: min(requested, nextCap))
        }
        let tailSnap = try PreviewFileReader.readTail(utf16URL, window: 80)
        XCTAssertFalse(tailSnap.prefixScanBounded)
        XCTAssertTrue(tailSnap.content.contains("Line 20 内容"))

        // Q22-07 & Q22-08: Rewriting a UTF-16 file to UTF-8 with fresh tail read does NOT inherit stale UTF-16 encoding
        PreviewFileReader.fixedWidthChunkReaderForTesting = nil
        let utf8Rewrite = (1...30).map { "UTF8 rewritten line \($0)\n" }.joined()
        try Data(utf8Rewrite.utf8).write(to: utf16URL)
        let rewrittenTail = try PreviewFileReader.readTail(utf16URL, window: 80, previous: tailSnap)
        XCTAssertTrue(rewrittenTail.content.contains("UTF8 rewritten line 30"))
    }

    // MARK: - Q22-11 & Q22-12: Bounded physical prepare concurrency & retiring read isolation

    @MainActor
    func testQ22_11_12_BoundedPrepareConcurrencyAndDocIsolation() throws {
        let tracker = PreviewViewController.PhysicalReloadSlotTracker(maxTotalSlots: 2, maxPerPathSlots: 1)
        let doc1 = isolation.rootDirectory.appendingPathComponent("q22-11-1.md")
        let doc2 = isolation.rootDirectory.appendingPathComponent("q22-11-2.md")
        let doc3 = isolation.rootDirectory.appendingPathComponent("q22-11-3.md")
        for (i, u) in [doc1, doc2, doc3].enumerated() {
            try "# Doc \(i)\n".write(to: u, atomically: true, encoding: .utf8)
        }

        let lock = NSLock()
        var activeCount = 0
        var maxObservedActive = 0
        let releaseGate = DispatchSemaphore(value: 0)
        let enteredTwo = DispatchSemaphore(value: 0)

        var controllers: [PreviewViewController] = []
        let exps = (0..<3).map { expectation(description: "prep-\($0)") }
        for (idx, u) in [doc1, doc2, doc3].enumerated() {
            let vc = makeIsolatedController()
            vc.physicalPrepareTracker = tracker
            vc.setWebViewLoadedForTesting(true)
            vc.asyncScriptRunnerForTesting = { _, done in done(.success(["status": ["status": "completed"]])) }
            vc.prepareFileReaderForTesting = { url, _, _ in
                lock.lock()
                activeCount += 1
                maxObservedActive = max(maxObservedActive, activeCount)
                let cur = activeCount
                lock.unlock()
                if cur == 2 { enteredTwo.signal() }
                if idx < 2 { _ = releaseGate.wait(timeout: .now() + 3) }
                lock.lock(); activeCount -= 1; lock.unlock()
                let rev = try PreviewFileReader.revision(at: url)
                return PreviewFileReader.Snapshot(content: "# Doc \(idx)\n", isTruncated: false, revision: rev)
            }
            controllers.append(vc)
            vc.preparePreviewOfFile(at: u) { _ in exps[idx].fulfill() }
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            lock.lock(); defer { lock.unlock() }; return activeCount == 2
        })
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        lock.lock(); let peakWhileHeld = maxObservedActive; lock.unlock()
        XCTAssertLessThanOrEqual(peakWhileHeld, 2, "Physical prepare reads must stay within bounded concurrency cap")
        releaseGate.signal()
        releaseGate.signal()
        wait(for: exps, timeout: 5.0)
        for vc in controllers { vc.viewWillDisappear() }
    }

    // MARK: - Q22-13: Strict CFBoolean decoding for QuickLookFollowStatus

    func testQ22_13_StrictCFBooleanDecodingRejectsNumbers() {
        XCTAssertNil(QuickLookFollowStatus.decode(["paused": NSNumber(value: 1), "selected": NSNumber(value: 0)]))
        XCTAssertNil(QuickLookFollowStatus.decode(["paused": NSNumber(value: 0), "selected": false]))
        XCTAssertNil(QuickLookFollowStatus.decode(["paused": true, "selected": NSNumber(value: 1)]))
        XCTAssertNil(QuickLookFollowStatus.decode(["paused": true, "copying": NSNumber(value: 0)]))
        let valid = QuickLookFollowStatus.decode(["paused": kCFBooleanTrue!, "selected": kCFBooleanFalse!, "copying": kCFBooleanFalse!])
        XCTAssertEqual(valid?.paused, true)
        XCTAssertEqual(valid?.selected, false)
        XCTAssertEqual(valid?.copying, false)
    }

    // MARK: - Q22-14: HostFileMonitor expires hung poll owner & invokes onPollUnavailable

    func testQ22_14_HostFileMonitorExpiresHungPollOwner() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q22-14.md")
        try "# Monitor\n".write(to: doc, atomically: true, encoding: .utf8)

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        var pollCalls = 0
        let pollLock = NSLock()
        let unavailableExp = expectation(description: "onPollUnavailable")
        unavailableExp.assertForOverFulfill = false

        let monitor = HostFileMonitor(
            startupTimeout: 0.08,
            pollTimeout: 0.1,
            revisionProvider: { _ in
                pollLock.lock(); pollCalls += 1; let n = pollCalls; pollLock.unlock()
                if n == 1 {
                    _ = gate.wait(timeout: .now() + 3)
                }
                return nil
            },
            openDescriptor: { _ in -1 },
            closeDescriptor: { _ in }
        )
        monitor.start(
            url: doc,
            pollingInterval: 0.08,
            isStillActive: { true },
            onInitialRevision: { _ in },
            onPollRevision: { _ in },
            onWriteEvent: {},
            onRenameOrDelete: {},
            onPollUnavailable: { unavailableExp.fulfill() }
        )
        wait(for: [unavailableExp], timeout: 3.0)
        monitor.stop()
    }

    // MARK: - Q22-15: SharedPreferenceStore non-blocking refreshAsync & 2 MiB cap

    func testQ22_15_SharedPreferenceStoreNonBlockingRefreshAndCap() throws {
        let plist = isolation.rootDirectory.appendingPathComponent("q22-15.plist")
        try (["baseFontSize": 17.0] as NSDictionary).write(to: plist)

        let store = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        XCTAssertEqual(store.cachedSnapshot()["baseFontSize"] as? Double, 17.0)

        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        try (["baseFontSize": 19.0] as NSDictionary).write(to: plist)
        store.diskDataReaderForTesting = { url in
            _ = releaseRead.wait(timeout: .now() + 3)
            return try Data(contentsOf: url)
        }
        let exp = expectation(description: "refreshAsync timeout")
        var didRefresh: Bool?
        var mainAlive = false
        store.refreshAsync(timeout: 0.08) { refreshed, _ in
            didRefresh = refreshed
            exp.fulfill()
        }
        DispatchQueue.main.async { mainAlive = true }
        wait(for: [exp], timeout: 2.0)
        XCTAssertTrue(mainAlive)
        XCTAssertEqual(didRefresh, false)
    }

    // MARK: - Q22-16, Q22-17, Q22-21, Q22-22, Q22-23, Q22-54: PreviewViewController render & staging invariants

    @MainActor
    func testQ22_16_17_21_22_23_54_RenderStatusStagingAndProbePresentation() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q22-render.md")
        try "# Doc A\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.currentURL = doc
        vc.setWebViewLoadedForTesting(true)
        vc.setPendingMarkdownForTesting("# Doc A\n")
        vc.asyncScriptRunnerForTesting = { _, done in done(.success([:])) }
        let e16 = expectation(description: "q22-16 empty status")
        var out16: QuickLookReloadOutcome?
        vc.triggerPreviewRenderForTesting { out16 = $0; e16.fulfill() }
        wait(for: [e16], timeout: 3.0)
        XCTAssertEqual(out16, .failed)
        XCTAssertFalse(vc.hasCommittedUsableRenderForTesting)

        var calls17 = 0
        vc.asyncScriptRunnerForTesting = { _, done in
            calls17 += 1
            done(.success(["result": ["needsFullRender": true], "status": ["status": "completed"]]))
        }
        let e17 = expectation(description: "q22-17 no loop")
        var out17: QuickLookReloadOutcome?
        vc.triggerPreviewRenderForTesting { out17 = $0; e17.fulfill() }
        wait(for: [e17], timeout: 3.0)
        XCTAssertEqual(out17, .failed)
        XCTAssertEqual(calls17, 1)

        vc.asyncScriptRunnerForTesting = { _, done in done(.success(["result": [:], "status": ["status": "completed"]])) }
        let commitA = expectation(description: "commit A")
        vc.triggerPreviewRenderForTesting { _ in commitA.fulfill() }
        wait(for: [commitA], timeout: 3.0)
        let scopeA = vc.currentFeedbackScopeForTesting

        vc.setPendingMarkdownForTesting("# Doc B\n")
        var capturedBGen: String?
        vc.asyncScriptRunnerForTesting = { _, done in
            capturedBGen = vc.stagedFeedbackGenerationForTesting
            done(.success(["status": ["status": "superseded"]]))
        }
        let supB = expectation(description: "superseded B")
        vc.triggerPreviewRenderForTesting { _ in supB.fulfill() }
        wait(for: [supB], timeout: 3.0)
        XCTAssertNotNil(capturedBGen)
        XCTAssertNil(vc.stagedFeedbackGenerationForTesting)
        if let bGen = capturedBGen {
            vc.handleDOMCommittedForTesting(generation: bGen)
        }
        XCTAssertEqual(vc.currentFeedbackScopeForTesting, scopeA, "Late domCommitted for superseded B must not overwrite scope A")

        // Q22-22: Forced Source reload failure preserves committed A scope & copy generation
        vc.toggleViewModeForTesting()
        vc.evalScriptRunnerForTesting = { _, done in done(["ok": true, "status": "completed"], nil) }
        let srcA = expectation(description: "source A")
        vc.triggerSourceRenderForTesting { _ in srcA.fulfill() }
        wait(for: [srcA], timeout: 3.0)
        let sourceScopeA = vc.currentFeedbackScopeForTesting
        vc.setPendingMarkdownForTesting("# Source B\n")
        vc.evalScriptRunnerForTesting = { _, done in done(nil, NSError(domain: "Test", code: 1)) }
        let srcFail = expectation(description: "source B fail")
        vc.triggerSourceRenderForTesting { _ in srcFail.fulfill() }
        wait(for: [srcFail], timeout: 3.0)
        XCTAssertEqual(vc.currentFeedbackScopeForTesting, sourceScopeA, "Failed forced Source reload must preserve visible document scope")

        // Q22-23: Failing a shorter replacement render keeps prior truncation warning across unchanged polls
        let vc23 = makeIsolatedController()
        defer { vc23.viewWillDisappear() }
        let truncDoc = isolation.rootDirectory.appendingPathComponent("q22-23.md")
        try "# Truncated\n".write(to: truncDoc, atomically: true, encoding: .utf8)
        vc23.currentURL = truncDoc
        vc23.setWebViewLoadedForTesting(true)
        vc23.asyncScriptRunnerForTesting = { _, done in done(.success(["status": ["status": "completed"]])) }
        vc23.setPendingMarkdownForTesting("# Truncated\n", truncated: true, fileSize: 3 * 1024 * 1024)
        let initTrunc = expectation(description: "init truncated")
        vc23.triggerPreviewRenderForTesting { _ in initTrunc.fulfill() }
        wait(for: [initTrunc], timeout: 3.0)
        XCTAssertEqual(vc23.currentLimitNoticesForTesting().map(\.failureKind), [.previewLimit])

        let shortRev = makeRevision(size: 12, sec: 900)
        vc23.reloadFileReaderForTesting = { _, _, onlyIfChanged, prevRev, _, _, _, _ in
            if onlyIfChanged, prevRev == shortRev { return nil }
            return PreviewFileReader.Snapshot(content: "# Short\n", isTruncated: false, revision: shortRev)
        }
        vc23.asyncScriptRunnerForTesting = { _, done in done(.failure(NSError(domain: "Test", code: 2))) }
        let failShort = expectation(description: "short replacement fails")
        vc23.triggerManualReloadForTesting { _ in failShort.fulfill() }
        wait(for: [failShort], timeout: 3.0)
        XCTAssertEqual(vc23.currentLimitNoticesForTesting().map(\.failureKind), [.previewLimit], "Failed shorter replacement must preserve prior truncation notice")

        let unchangedPoll = expectation(description: "unchanged poll")
        vc23.triggerAutoPollReloadForTesting { _ in unchangedPoll.fulfill() }
        wait(for: [unchangedPoll], timeout: 3.0)
        XCTAssertEqual(vc23.currentLimitNoticesForTesting().map(\.failureKind), [.previewLimit])

        // Q22-54: Edited probe fixture returning completed with verified:false still unhides WebView
        let probeURL = isolation.rootDirectory.appendingPathComponent("flux-ql-probe-abcdef12-nonce-12345678.md")
        try "# Edited User Heading\n".write(to: probeURL, atomically: true, encoding: .utf8)
        let vc54 = makeIsolatedController()
        defer { vc54.viewWillDisappear() }
        vc54.currentURL = probeURL
        vc54.setWebViewLoadedForTesting(true)
        vc54.setWebViewHiddenForTesting(true)
        vc54.setPendingMarkdownForTesting("# Edited User Heading\n")
        vc54.asyncScriptRunnerForTesting = { _, done in
            done(.success(["verified": false, "status": ["status": "completed"]]))
        }
        let e54 = expectation(description: "edited probe render")
        vc54.triggerPreviewRenderForTesting { _ in e54.fulfill() }
        wait(for: [e54], timeout: 3.0)
        XCTAssertFalse(vc54.isWebViewHiddenForTesting, "Edited probe fixture that completed rendering must remain visible")
        XCTAssertTrue(vc54.hasCommittedUsableRenderForTesting)
    }

    // MARK: - Q22-18 & Q22-20: Bounded selection deferral & didFail navigation loss

    @MainActor
    func testQ22_18_20_SelectionDeferralBoundAndNavigationFailure() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q22-18.md")
        try "# Doc\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.currentURL = doc
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in done(.success(["status": ["status": "completed"]])) }
        vc.setPendingMarkdownForTesting("# Doc 1\n")
        let e1 = expectation(description: "commit 1")
        vc.triggerPreviewRenderForTesting { _ in e1.fulfill() }
        wait(for: [e1], timeout: 3.0)

        vc.renderTimeoutIntervalForTesting = 0.06
        vc.maxSelectionDeferralCyclesForTesting = 1
        vc.setPendingMarkdownForTesting("# Doc 2\n")
        vc.asyncScriptRunnerForTesting = { _, _ in }
        vc.evalScriptRunnerForTesting = { _, done in
            done(["status": "deferred", "selected": true], nil)
        }
        let eDeferred = expectation(description: "bounded deferral settles")
        var deferredOutcome: QuickLookReloadOutcome?
        vc.triggerPreviewRenderForTesting { deferredOutcome = $0; eDeferred.fulfill() }
        wait(for: [eDeferred], timeout: 3.0)
        XCTAssertEqual(deferredOutcome, .cancelled)
        XCTAssertFalse(vc.hasActiveRenderOwnerForTesting)
        XCTAssertFalse(vc.isWebViewHiddenForTesting)

        let vc20 = makeIsolatedController()
        defer { vc20.viewWillDisappear() }
        vc20.currentURL = doc
        vc20.setWebViewLoadedForTesting(true)
        vc20.setPendingMarkdownForTesting("# NavFail\n")
        vc20.asyncScriptRunnerForTesting = { _, _ in }
        var outcomes20: [QuickLookReloadOutcome] = []
        vc20.triggerPreviewRenderForTesting { outcomes20.append($0) }
        XCTAssertTrue(waitUntil(timeout: 2.0) { vc20.hasActiveRenderOwnerForTesting })
        if let wv = vc20.webView {
            vc20.webView(wv, didFail: nil, withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        }
        XCTAssertEqual(outcomes20, [.failed])
        XCTAssertFalse(vc20.isWebViewLoaded)
        XCTAssertTrue(vc20.isRendererReloadNeededForTesting)
    }

    // MARK: - Q22-24 & Q22-25 & Q22-26: Staged LocalSchemeHandler, async RendererBundleSchemeHandler, strict image read stability

    @MainActor
    func testQ22_24_25_26_SchemeHandlersAndStrictImageStability() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q22-24", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let imgA = dir.appendingPathComponent("a.png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        try pngBytes.write(to: imgA)
        let md = dir.appendingPathComponent("doc.md")
        try "![a](a.png)\n".write(to: md, atomically: true, encoding: .utf8)

        let analysis = MarkdownImageDataCollector.analyze(from: md, content: "![a](a.png)\n", readableRoots: [isolation.rootDirectory])
        XCTAssertEqual(analysis.authorizedResources.count, 1)

        let scheme = LocalSchemeHandler()
        _ = scheme.setAuthorizedResources(analysis.authorizedResources, baseDirectory: analysis.canonicalBaseDirectory)
        let stagedGen = scheme.stageAuthorizedResources([], baseDirectory: analysis.canonicalBaseDirectory)
        scheme.discardStagedResources(generation: stagedGen)

        let wv = WKWebView(frame: .zero)
        let task = R22MockSchemeTask(url: URL(string: "local-md://\(imgA.path)")!)
        scheme.webView(wv, start: task)
        XCTAssertTrue(waitUntil(timeout: 2.0) { task.finishCount == 1 })
        XCTAssertEqual(task.dataChunks.reduce(Data(), +), pngBytes, "Discarded staged resources must leave committed image readable")

        let res = analysis.authorizedResources[0]
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgA)
        XCTAssertThrowsError(try res.readBounded(maxBytes: 1024, verifyRevision: true))

        let bundleDir = isolation.rootDirectory.appendingPathComponent("q22-25-bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        try "<html>ok</html>".write(to: bundleDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        let bundleHandler = RendererBundleSchemeHandler(rootDirectory: bundleDir)
        let readerEntered = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        bundleHandler.fileReaderForTesting = { url, isActive in
            readerEntered.signal()
            _ = releaseReader.wait(timeout: .now() + 3)
            guard isActive() else { throw CocoaError(.userCancelled) }
            return try Data(contentsOf: url)
        }
        let bTask = R22MockSchemeTask(url: RendererBundleSchemeHandler.rendererURL(for: "index.html"))
        bundleHandler.webView(wv, start: bTask)
        XCTAssertEqual(readerEntered.wait(timeout: .now() + 2), .success)
        var mainTicked = false
        DispatchQueue.main.async { mainTicked = true }
        XCTAssertTrue(waitUntil(timeout: 1.0) { mainTicked }, "Main thread must remain responsive while bundle resource read is blocked")
        bundleHandler.webView(wv, stop: bTask)
        releaseReader.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(bTask.responseCount, 0)
        XCTAssertEqual(bTask.finishCount, 0)
        XCTAssertNil(bTask.failedError)
    }

    // MARK: - Q22-27 & Q22-28: Attribute-quoted <img> ignored & bounded filesystem probes

    @MainActor
    func testQ22_27_28_QuotedAttributeIgnoredAndBoundedProbes() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q22-27-28", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sample = dir.appendingPathComponent("sample.png")
        let real = dir.appendingPathComponent("real.png")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try png.write(to: sample)
        try png.write(to: real)
        let md = dir.appendingPathComponent("doc.md")

        let content27 = "<span title='Example <img src=\"sample.png\">'>text</span>\n<img src=\"real.png\">\n"
        try content27.write(to: md, atomically: true, encoding: .utf8)
        let res27 = MarkdownImageDataCollector.analyze(from: md, content: content27, readableRoots: [isolation.rootDirectory])
        XCTAssertEqual(res27.authorizedResources.map { URL(fileURLWithPath: $0.canonicalPath).lastPathComponent }, ["real.png"])

        var statCalls = 0
        MarkdownImageDataCollector.statSecureNoFollowForTesting = { url, _ in
            statCalls += 1
            var st = stat()
            let rc: Int32 = url.withUnsafeFileSystemRepresentation { p in
                guard let p else { return -1 }
                return lstat(p, &st)
            }
            XCTAssertEqual(rc, 0)
            let id = FileIdentity(device: st.st_dev, inode: st.st_ino)
            return (identity: id, size: UInt64(st.st_size), stat: st, rootIdentity: id)
        }
        let repeatedContent = Array(repeating: "![r](real.png)", count: 200).joined(separator: "\n")
        _ = MarkdownImageDataCollector.analyze(from: md, content: repeatedContent, readableRoots: [isolation.rootDirectory])
        XCTAssertEqual(statCalls, 1, "200 repeated references to the same image must trigger only 1 stat call")

        MarkdownImageDataCollector.statSecureNoFollowForTesting = nil
        var missingProbes = 0
        MarkdownImageDataCollector.isMissingFileForTesting = { _ in
            missingProbes += 1
            return true
        }
        let limits = MarkdownImageDataCollector.Limits(maxImageCount: 2, maxImageBytes: 1024, maxTotalBytes: 4096)
        let manyRefs = (0..<100).map { "![img\($0)](missing-\($0).png)" }.joined(separator: "\n")
        _ = MarkdownImageDataCollector.analyze(from: md, content: manyRefs, limits: limits, readableRoots: [isolation.rootDirectory])
        XCTAssertLessThanOrEqual(missingProbes, 16, "Unreadable-image guidance must bound filesystem probes")
    }

    // MARK: - Q22-29 & Q22-30: Prefixed SVG normalization & bounded concurrent diagram rasterization

    @MainActor
    func testQ22_29_30_PrefixedSVGNormalizationAndBoundedRasterization() throws {
        let prefixed = """
        <s:svg xmlns:s="http://www.w3.org/2000/svg" width="40" height="30"><s:rect width="40" height="30" fill="#ff0000"/></s:svg>
        """
        let htmlOut = try XCTUnwrap(DiagramRasterizer.rasterizationHTML(for: prefixed))
        let unprefixedOut = try XCTUnwrap(DiagramRasterizer.rasterizationHTML(for: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"30\"><rect width=\"40\" height=\"30\" fill=\"#ff0000\"/></svg>"))
        XCTAssertTrue(htmlOut.html.contains("<svg "), "Prefixed SVG root must normalize to unprefixed <svg>")
        XCTAssertTrue(htmlOut.html.contains("<rect "), "Prefixed child elements must normalize to unprefixed SVG elements")
        XCTAssertEqual(htmlOut.size, unprefixedOut.size)

        // Q22-30: Verify superseded copy cancellation & DiagramExportService concurrency ceiling
        let pb = makeDisposablePasteboard(prefix: "com.flux.r22.q22-30")
        let bridge = DiagramExportBridge(service: DiagramExportService(), pasteboard: pb)
        bridge.publicationQueue = DestinationPublicationQueue()
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let webView = WKWebView(frame: hostView.bounds)
        let gen = UUID().uuidString
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\"><rect width=\"20\" height=\"20\"/></svg>"

        var replies: [String: String] = [:]
        bridge.replyObserver = { id, _, status in replies[id] = status }
        for i in 1...3 {
            let req = try XCTUnwrap(DiagramExportRequest.decode(["id": "\(i)", "action": "copy", "svg": svg, "generation": gen], generation: gen))
            bridge.handleRequest(req, webView: webView, generation: gen, fileURL: nil, quickLook: false, noticeHostView: hostView, isCurrent: { true }, reload: {})
        }
        XCTAssertLessThanOrEqual(bridge.service.activeRasterizationCountForTesting, 2, "Live physical rasterizations must remain bounded")
        XCTAssertEqual(replies["1"], "cancelled")
        XCTAssertEqual(replies["2"], "cancelled")
        // T-F24: Wait for request 3's async copy completion to settle before teardown releases `pb`.
        _ = waitUntil(timeout: 5.0) {
            if let st = replies["3"] {
                return st != "acknowledged" && st != "retrying"
            }
            return false
        }
    }

    // MARK: - Q22-31, Q22-32, Q22-33, Q22-34, Q22-35: Paused Search recheck, failed/unknown Open limit check, coalescing & Finder reveal

    @MainActor
    func testQ22_31_32_33_34_35_SearchAndOpenLimitRechecksCoalescingAndReveal() throws {
        let doc = isolation.rootDirectory.appendingPathComponent("q22-search.md")
        try "# Small\n".write(to: doc, atomically: true, encoding: .utf8)

        let vc34 = makeIsolatedController()
        defer { vc34.viewWillDisappear() }
        vc34.currentURL = doc
        vc34.setPendingMarkdownForTesting("# Small\n", fileSize: 8)
        var searchCallbacks: [(SearchLaunchOutcome) -> Void] = []
        vc34.searchDocumentOutcomeOpener = { _, cb in searchCallbacks.append(cb) }

        vc34.triggerSearchRequestForTesting()
        vc34.triggerSearchRequestForTesting()
        XCTAssertEqual(searchCallbacks.count, 1, "Repeated equivalent Find requests while pending must coalesce to 1 open")
        searchCallbacks[0](.failed)
        vc34.triggerSearchRequestForTesting()
        XCTAssertEqual(searchCallbacks.count, 2, "Deliberate retry after completion must launch cleanly")
        searchCallbacks[1](.confirmed)

        let vc32 = makeIsolatedController()
        defer { vc32.viewWillDisappear() }
        vc32.setWebViewLoadedForTesting(true)
        vc32.prepareFileReaderForTesting = { _, _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        let prepFail = expectation(description: "prep fail")
        vc32.preparePreviewOfFile(at: doc) { _ in prepFail.fulfill() }
        wait(for: [prepFail], timeout: 5.0)

        var openCalls = 0
        vc32.readingDocumentOpener = { _, cb in openCalls += 1; cb(true) }
        let recheckGate = DispatchSemaphore(value: 0)
        var recheckCalls = 0
        let recheckLock = NSLock()
        vc32.fileReadTimeoutIntervalForTesting = 0.08
        vc32.readingLimitRecheckForTesting = { _ in
            recheckLock.lock(); recheckCalls += 1; recheckLock.unlock()
            _ = recheckGate.wait(timeout: .now() + 2)
            return UInt64(BoundedFileReader.documentLimit) + 1
        }
        let notice32 = try XCTUnwrap(vc32.currentAllNoticesForTesting().first(where: { $0.failureKind == .fileRead }))
        notice32.performPrimaryRecoveryForTesting()
        notice32.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            vc32.currentAllNoticesForTesting().count >= 1 && openCalls == 0
        })
        recheckGate.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        recheckLock.lock(); let totalRechecks = recheckCalls; recheckLock.unlock()
        XCTAssertEqual(totalRechecks, 1, "Double-click during stalled metadata recheck must coalesce")
        XCTAssertEqual(openCalls, 0, "Stalled/oversized recheck must not launch host app")

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let missingURL = isolation.rootDirectory.appendingPathComponent("gone-dir/gone.md")
        IncidentNotice.revealInspectorForTesting = { _ in
            .missingFile(parentDirectory: nil, error: NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError))
        }
        let handoffNotice = IncidentNotice.attachDocumentHandoffFailure(
            to: hostView,
            incident: ErrorIncident(kind: .fileRead, source: .quicklook),
            fileURL: missingURL,
            isOversized: true
        )
        handoffNotice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { notice in
                self.findButton(in: notice, titleContains: ErrorFeedback.text("Copy Document Path")) != nil
            }
        }, "Missing file with missing parent must present Copy Document Path recovery")
    }

    // MARK: - Q22-36, Q22-37, Q22-38, Q22-39, Q22-40, Q22-41, Q22-42: XPC claim, broker recovery, direct tracking & Quick Look feedback


    // MARK: - Q22-43, Q22-45, Q22-46, Q22-47, Q22-48: Metadata timeout, follow-up invariants, eviction & bounded history


    // MARK: - Q22-44: Verify existing attachment uses GET-only & explicit replacement clears stale association


    // MARK: - Q22-49, Q22-50, Q22-51: UpdateRestorationManager probe/lock & UsageTelemetry stat error preservation

    func testQ22_49_50_51_RestorationProbeAtomicityAndTelemetryStatErrors() throws {
        let defaults = makeIsolatedDefaults()
        let mgr = UpdateRestorationManager(store: defaults)
        let doc = isolation.rootDirectory.appendingPathComponent("q22-49.md")
        try "# Restore\n".write(to: doc, atomically: true, encoding: .utf8)

        // Q22-49: Hung availability probe times out into actionable recovery without stalling forever
        mgr.saveLastOpenedFile(url: doc)
        mgr.markUpdatePending()
        let hangGate = DispatchSemaphore(value: 0)
        defer { hangGate.signal() }
        mgr.availabilityProbeTimeoutForTesting = 0.08
        mgr.availabilityProbeForTesting = { _ in
            _ = hangGate.wait(timeout: .now() + 2)
            return .available
        }
        let timeoutExp = expectation(description: "restore probe timeout")
        var timedOutIncident: ErrorIncident?
        mgr.unavailablePresenterForTesting = { inc, _, _, _, _ in
            timedOutIncident = inc
            timeoutExp.fulfill()
        }
        mgr.restorationFailurePresenterForTesting = { inc, _ in
            timedOutIncident = inc
            timeoutExp.fulfill()
        }
        mgr.restoreLastOpenedFile(controller: R22MockDocumentOpener(), delay: 0.01)
        wait(for: [timeoutExp], timeout: 3.0)
        XCTAssertNotNil(timedOutIncident)

        // Permission failure routes distinctly from missing file
        mgr.saveLastOpenedFile(url: doc)
        mgr.markUpdatePending()
        mgr.availabilityProbeForTesting = { _ in
            .failed(CocoaError(.fileReadNoPermission) as NSError)
        }
        let permExp = expectation(description: "restore permission denied")
        var permIncident: ErrorIncident?
        mgr.unavailablePresenterForTesting = { inc, _, _, _, _ in
            permIncident = inc
            permExp.fulfill()
        }
        mgr.restorationFailurePresenterForTesting = { inc, _ in
            permIncident = inc
            permExp.fulfill()
        }
        mgr.restoreLastOpenedFile(controller: R22MockDocumentOpener(), delay: 0.01)
        wait(for: [permExp], timeout: 3.0)
        XCTAssertNotNil(permIncident)

        // Q22-50: Atomic compare-and-update keeps active save B when inactive rename A->A2 runs
        let docA = isolation.rootDirectory.appendingPathComponent("a.md")
        let docA2 = isolation.rootDirectory.appendingPathComponent("a2.md")
        let docB = isolation.rootDirectory.appendingPathComponent("b.md")
        try "# B\n".write(to: docB, atomically: true, encoding: .utf8)
        mgr.saveLastOpenedFile(url: docA)
        mgr.saveLastOpenedFile(url: docB)
        mgr.handleMountedDocumentURLChange(from: docA, to: docA2, isActiveWindow: false)
        XCTAssertEqual(mgr.getLastOpenedFile()?.path, docB.path, "Inactive rename of A must not overwrite active document B")

        // Q22-51: Transient stat error on existing opted-out telemetry file preserves opted-out state
        let telDir = isolation.rootDirectory.appendingPathComponent("q22-51-tel", isDirectory: true)
        let tel = UsageTelemetry(directory: telDir)
        XCTAssertTrue(tel.setEnabled(false))
        let snap1 = try XCTUnwrap(tel.readSnapshot())
        XCTAssertFalse(snap1.enabled)
        let savedID = snap1.installationID

        tel.fileStatForTesting = { _ in .error(EIO) }
        XCTAssertNil(tel.readSnapshot(), "Transient stat I/O failure must return nil instead of recreating enabled state")
        tel.fileStatForTesting = nil
        let snapAfter = try XCTUnwrap(tel.readSnapshot())
        XCTAssertFalse(snapAfter.enabled)
        XCTAssertEqual(snapAfter.installationID, savedID)
    }

    // MARK: - Q22-52, Q22-53, Q22-55, Q22-56, Q22-57, Q22-58, Q22-59: Sizing, Probe, Direction, Inline Save, Link, MRU & Menu

}
