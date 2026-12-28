import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

final class Round45SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r45-shared")
        PrivateFileWriter.forceCrossVolumePreservedCopyForTesting = false
        PrivateFileWriter.onPreservedCrossVolumeChunkCopiedForTesting = nil
        IncidentDraft.afterRetireLeafBeforeParentCleanupForTesting = nil
    }

    override func tearDown() {
        PrivateFileWriter.forceCrossVolumePreservedCopyForTesting = false
        PrivateFileWriter.onPreservedCrossVolumeChunkCopiedForTesting = nil
        IncidentDraft.afterRetireLeafBeforeParentCleanupForTesting = nil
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
        vc.suppressRendererReadyForTesting = true
        return vc
    }

    // MARK: - F-01 (P1): Cancelled Quick Look update is never marked displayed when render promise resolves before cancel reply

    @MainActor
    func testF01_CancelledQuickLookUpdateDoesNotPromoteBWhenRenderResolvesBeforeCancelReply() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f01.md")
        try "# Revision A\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.renderTimeoutIntervalForTesting = 0.08
        vc.maxSelectionDeferralCyclesForTesting = 1

        var pendingRenderCallback: ((Result<Any, Error>) -> Void)?
        var pendingCancelReply: ((Any?, Error?) -> Void)?
        var renderCallCount = 0

        vc.asyncScriptRunnerForTesting = { _, cb in
            renderCallCount += 1
            if renderCallCount == 1 {
                cb(.success(["status": ["status": "completed"]]))
            } else {
                pendingRenderCallback = cb
            }
        }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("cancelPendingRender") {
                pendingCancelReply = cb
            } else if script.contains("quickLookFollowStatus") {
                cb(["active": false, "paused": false, "hasSelectionOrCopy": true], nil)
            } else {
                cb(nil, nil)
            }
        }

        let prepExp = expectation(description: "prepare A")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        vc.simulateRendererReadyForTesting()
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { renderCallCount == 1 && vc.lastCommittedPreviewContentForTesting == "# Revision A\n" })
        let revA = try XCTUnwrap(vc.previewRevisionForTesting)

        // Update disk to B and trigger reload while selection is active.
        try "# Revision B (longer content)\n".write(to: fileURL, atomically: true, encoding: .utf8)
        var reloadOutcome: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { reloadOutcome = $0 }
        XCTAssertTrue(waitUntil { pendingRenderCallback != nil && pendingCancelReply != nil })

        // Deliver the aborted render promise callback (carrying global `status: completed` for restored A)
        // BEFORE delivering `cancelPendingRender`'s reply `{ cancelled: true, committed: false }`.
        let renderCB = try XCTUnwrap(pendingRenderCallback)
        let cancelCB = try XCTUnwrap(pendingCancelReply)
        pendingRenderCallback = nil
        pendingCancelReply = nil

        renderCB(.success(["status": ["status": "completed"]]))
        cancelCB(["cancelled": true, "committed": false], nil)

        XCTAssertTrue(waitUntil { reloadOutcome != nil })
        XCTAssertEqual(reloadOutcome, .cancelled)
        XCTAssertEqual(vc.lastCommittedPreviewContentForTesting, "# Revision A\n", "F-01: Must keep A displayed, never promote cancelled B")
        XCTAssertEqual(vc.previewRevisionForTesting, revA, "F-01: Native previewRevision must remain at A so B is not skipped")
    }

    // MARK: - F-02 (P1): Cancelling attachment preparation before commit resumes immediately and unblocks revoke

    func testF02_CancellingAttachmentPrepareResumesImmediatelyAndUnblocksRevoke() async throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f02-attach", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let zipURL = dir.appendingPathComponent("repro.zip")
        let zipData = Data("PK\u{03}\u{04}dummy-zip-bytes".utf8)
        try zipData.write(to: zipURL)
        let zipSHA = FeedbackAttachmentClient.digest(zipData)

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        let coordinator = FeedbackAttachmentCoordinator()
        let revGen = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id)

        let workerEntered = DispatchSemaphore(value: 0)
        let releaseWorker = DispatchSemaphore(value: 0)
        defer { releaseWorker.signal() }

        let prepTask = Task {
            try await coordinator.prepare(
                draft,
                zip: zipURL,
                expectedZipSHA256: zipSHA,
                expectedRevocationGeneration: revGen,
                timeout: 15.0,
                onWorkerThread: { _ in
                    workerEntered.signal()
                    _ = releaseWorker.wait(timeout: .now() + 10.0)
                }
            )
        }

        XCTAssertEqual(workerEntered.wait(timeout: .now() + 3.0), .success)
        prepTask.cancel()

        // Preparation MUST settle immediately with CancellationError while the worker is still held!
        let cancelStart = Date()
        do {
            _ = try await prepTask.value
            XCTFail("F-02: Cancelled preparation must throw CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 2.0, "F-02: Cancelled prepare must not wait for 15s timeout or stalled worker")
        }

        // Revoke for the SAME incident MUST proceed promptly while the old worker is still blocked!
        let client = FeedbackAttachmentClient(configuration: .ephemeral)
        let revokeStart = Date()
        let revokeOutcome = try await coordinator.revoke(incident: incident.id, client: client)
        XCTAssertLessThan(Date().timeIntervalSince(revokeStart), 2.0, "F-02: Revoke must acquire incident immediately after cancelled prepare releases queue")
        XCTAssertEqual(revokeOutcome, .notFound)

        // Releasing the stalled worker afterwards must neither crash/double-resume nor commit a job.
        releaseWorker.signal()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
    }

    // MARK: - F-03 (P2): Suppressed deferred refresh skips repeated reads while selected and stays silent after dismissal

    @MainActor
    func testF03_PausedQuickLookRefreshSkipsRepeatedReadsWhileSelectedAndHonorsDismissal() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f03.md")
        try "# Revision A\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.renderTimeoutIntervalForTesting = 0.06
        vc.maxSelectionDeferralCyclesForTesting = 1

        var renderCount = 0
        var physicalReadCount = 0
        var selectionActive = true
        vc.onProductionContentReadAttemptForTesting = { physicalReadCount += 1 }
        vc.asyncScriptRunnerForTesting = { _, cb in
            renderCount += 1
            if renderCount == 1 {
                cb(.success(["status": ["status": "completed"]]))
            }
            // Subsequent renders simulate waiting on selection until deadline cancels them.
        }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("cancelPendingRender") {
                cb(["cancelled": true, "committed": false], nil)
            } else if script.contains("quickLookFollowStatus") {
                cb(["active": false, "paused": false, "hasSelectionOrCopy": selectionActive], nil)
            } else {
                cb(nil, nil)
            }
        }

        let prepExp = expectation(description: "prepare A")
        vc.preparePreviewOfFile(at: fileURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        vc.simulateRendererReadyForTesting()
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { renderCount == 1 })

        try "# Revision B updated\n".write(to: fileURL, atomically: true, encoding: .utf8)
        var outcome1: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome1 = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { outcome1 != nil })
        XCTAssertEqual(outcome1, .cancelled)
        let readsAfterFirstDefer = physicalReadCount
        let rendersAfterFirstDefer = renderCount
        let noticesBefore = vc.currentAllNoticesForTesting()
        XCTAssertEqual(noticesBefore.count, 1)

        // Subsequent poll while selection is still active MUST skip full read & render for suppressed B!
        var outcome2: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome2 = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { outcome2 != nil })
        XCTAssertEqual(physicalReadCount, readsAfterFirstDefer, "F-03: Must not repeat full reads for still-suppressed B")
        XCTAssertEqual(renderCount, rendersAfterFirstDefer, "F-03: Must not re-submit render for still-suppressed B")

        // Dismiss the notice -> subsequent poll even after selection clears must NOT re-read/re-attach B.
        if let notice = noticesBefore.first {
            notice.triggerCloseForTesting()
        }
        selectionActive = false
        var outcome3: QuickLookReloadOutcome?
        vc.triggerAutoPollReloadForTesting { outcome3 = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { outcome3 != nil })
        XCTAssertEqual(physicalReadCount, readsAfterFirstDefer, "F-03: Dismissed revision B must stay skipped")
        XCTAssertEqual(vc.currentAllNoticesForTesting().count, 0, "F-03: Dismissed notice must not reattach")
    }

    // MARK: - F-04 (P2): Find re-probes live size when no file monitor is running after initial read failure

    @MainActor
    func testF04_FindReprobesLiveSizeAfterInitialFailureWhenFileShrinksBelowLimit() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f04.md")
        try "# Placeholder\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.prepareFileReaderForTesting = { _, _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }

        var probeSizes: [UInt64] = [33 * 1024 * 1024, 1 * 1024 * 1024]
        var probeCallCount = 0
        vc.searchSizeRecheckForTesting = { _ in
            probeCallCount += 1
            return probeSizes.isEmpty ? 1024 : probeSizes.removeFirst()
        }
        var hostLaunchCount = 0
        vc.searchDocumentOutcomeOpener = { _, done in
            hostLaunchCount += 1
            done(.confirmed)
        }

        let prepExp = expectation(description: "prepare fails initially")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)

        // First Cmd+F observes 33 MiB -> rejected. Wait for the main-thread completion to finish
        // before issuing the second Cmd+F so the second request is not coalesced into the first.
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil { probeCallCount == 1 && !vc.isSearchSizeRecheckInFlightForTesting })
        XCTAssertEqual(hostLaunchCount, 0)

        // Second Cmd+F after file shrank to 1 MiB MUST re-probe (since no file monitor is running) and launch!
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil { probeCallCount == 2 && hostLaunchCount == 1 })
        XCTAssertEqual(probeCallCount, 2, "F-04: Must re-probe live size without an active file monitor")
        XCTAssertEqual(hostLaunchCount, 1, "F-04: Shrunk 1 MiB file must launch host search")
    }

    // MARK: - F-05 (P2): Queued newer-generation image B2 acquires free reserve slot behind blocked A5

    func testF05_QueuedNewerGenerationImageStartsImmediatelyOnFreeReserveSlotBehindIneligibleA5() throws {
        let rawDir = isolation.rootDirectory.appendingPathComponent("f05-imgs", isDirectory: true)
        try FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
        let dir = rawDir.standardizedFileURL.resolvingSymlinksInPath()
        var urls: [URL] = []
        for idx in 1...7 {
            let u = dir.appendingPathComponent("img-\(idx).png")
            try Data("PNG\(idx)".utf8).write(to: u)
            urls.append(u)
        }
        func makeAuth(_ slice: ArraySlice<URL>) throws -> [AuthorizedLocalResource] {
            try slice.map { u in
                let statInfo = try BoundedFileReader.statSecureNoFollow(
                    relativeTo: dir,
                    relativeComponents: [u.lastPathComponent]
                )
                return AuthorizedLocalResource(
                    canonicalURL: u,
                    trustedRootURL: dir,
                    relativeComponents: [u.lastPathComponent],
                    identity: statInfo.identity,
                    rootIdentity: statInfo.rootIdentity,
                    size: statInfo.size,
                    mimeType: "image/png",
                    modifiedSec: statInfo.stat.st_mtimespec.tv_sec,
                    modifiedNsec: statInfo.stat.st_mtimespec.tv_nsec,
                    changedSec: statInfo.stat.st_ctimespec.tv_sec,
                    changedNsec: statInfo.stat.st_ctimespec.tv_nsec
                )
            }
        }

        let handler = LocalSchemeHandler()
        handler.readTimeoutForTesting = 2.0
        handler.setAuthorizedResources(try makeAuth(urls[0..<5]), baseDirectory: dir, renderVersion: 1)

        let aWorkersStarted = DispatchSemaphore(value: 0)
        let releaseAWorkers = DispatchSemaphore(value: 0)
        defer { for _ in 0..<5 { releaseAWorkers.signal() } }

        let b2Started = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var activeCount = 0
        var maxObservedActive = 0

        handler.readResourceOverride = { resource, _, _ in
            lock.lock()
            activeCount += 1
            maxObservedActive = max(maxObservedActive, activeCount)
            lock.unlock()
            defer {
                lock.lock()
                activeCount -= 1
                lock.unlock()
            }
            let name = resource.canonicalURL.lastPathComponent
            if name == "img-1.png" || name == "img-2.png" || name == "img-3.png" || name == "img-4.png" {
                aWorkersStarted.signal()
                _ = releaseAWorkers.wait(timeout: .now() + 5.0)
            } else if name == "img-7.png" {
                b2Started.signal()
            }
            return Data("OK:\(name)".utf8)
        }

        final class MockTask: NSObject, WKURLSchemeTask {
            let request: URLRequest
            private let lock = NSLock()
            private var _isDone = false
            var isDone: Bool { lock.lock(); defer { lock.unlock() }; return _isDone }
            var error: Error?
            var receivedData = Data()
            init(url: URL) { self.request = URLRequest(url: url) }
            func didReceive(_ response: URLResponse) {}
            func didReceive(_ data: Data) { receivedData.append(data) }
            func didFinish() { lock.lock(); _isDone = true; lock.unlock() }
            func didFailWithError(_ error: Error) { lock.lock(); self.error = error; _isDone = true; lock.unlock() }
        }
        func schemeURL(_ file: URL, v: Int) -> URL {
            var c = URLComponents()
            c.scheme = "local-md"
            c.host = ""
            c.path = file.path
            c.queryItems = [URLQueryItem(name: "v", value: "\(v)")]
            return c.url!
        }

        let dummyWebView = WKWebView(frame: .zero)
        // Start A1..A4 (occupying all 4 normal slots) and queue A5 behind them.
        var aTasks: [MockTask] = []
        for idx in 0..<4 {
            let t = MockTask(url: schemeURL(urls[idx], v: 1))
            aTasks.append(t)
            handler.webView(dummyWebView, start: t)
        }
        for _ in 0..<4 {
            XCTAssertEqual(aWorkersStarted.wait(timeout: .now() + 2.0), .success)
        }
        let a5 = MockTask(url: schemeURL(urls[4], v: 1))
        handler.webView(dummyWebView, start: a5)

        // Stage generation B (v=2) and start B1 (takes reserve slot #5) and B2 (queues behind A5!).
        let genB = handler.stageAuthorizedResources(try makeAuth(urls[5..<7]), baseDirectory: dir, renderVersion: 2)
        let b1 = MockTask(url: schemeURL(urls[5], v: 2))
        let b2 = MockTask(url: schemeURL(urls[6], v: 2))
        handler.webView(dummyWebView, start: b1)
        handler.webView(dummyWebView, start: b2)
        XCTAssertTrue(waitUntil(timeout: 2.0) { b1.isDone })
        XCTAssertNil(b1.error)

        // Commit B while A1..A4 remain physically blocked -> B2 MUST start immediately BEFORE A1..A4 unblock!
        XCTAssertTrue(handler.commitStagedResources(generation: genB))
        XCTAssertEqual(b2Started.wait(timeout: .now() + 1.5), .success, "F-05: B2 must start on the free reserve slot while A1..A4 are still blocked")
        XCTAssertTrue(waitUntil(timeout: 2.0) { b2.isDone })
        XCTAssertNil(b2.error)
        XCTAssertEqual(String(data: b2.receivedData, encoding: .utf8), "OK:img-7.png")
        XCTAssertLessThanOrEqual(maxObservedActive, 5, "F-05: Global 5-worker ceiling must still hold")
        // Release blocked A workers before test exits so background threads finish cleanly.
        for _ in 0..<4 { releaseAWorkers.signal() }
        handler.waitForResourceQueueForTesting()
    }

    // MARK: - F-06 (P2): Cross-volume preserved copy rejects concurrent in-place rewrite or truncation

    func testF06_CrossVolumePreservedCopyRejectsConcurrentInPlaceRewriteAndLeavesSourceIntact() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06-cross", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = dir.appendingPathComponent(".flux-preserved-test.md")
        let dst = dir.appendingPathComponent("recovered.md")
        let chunkA = Data(repeating: 0x41, count: 256 * 1024)
        let chunkB = Data(repeating: 0x42, count: 256 * 1024)
        var initial = Data()
        initial.append(chunkA)
        initial.append(chunkB)
        try initial.write(to: src)

        PrivateFileWriter.forceCrossVolumePreservedCopyForTesting = true
        var mutated = false
        PrivateFileWriter.onPreservedCrossVolumeChunkCopiedForTesting = { copiedBytes in
            guard !mutated, copiedBytes >= 256 * 1024 else { return }
            mutated = true
            // Sleep slightly so APFS mtime/ctime advances cleanly, then rewrite in place with same size!
            Thread.sleep(forTimeInterval: 0.02)
            let fd = Darwin.open(src.path, O_WRONLY | O_NOFOLLOW)
            if fd >= 0 {
                defer { Darwin.close(fd) }
                let replacement = Data(repeating: 0x5A, count: 512 * 1024)
                _ = replacement.withUnsafeBytes { raw in
                    Darwin.pwrite(fd, raw.baseAddress, raw.count, 0)
                }
            }
        }

        XCTAssertThrowsError(try PrivateFileWriter.savePreservedConflictFile(from: src, to: dst)) { err in
            XCTAssertEqual(err as? DestinationPublicationError, .destinationChanged)
        }
        XCTAssertTrue(mutated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.path), "F-06: Must never publish a torn cross-volume copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.path), "F-06: Original preserved source must remain intact")
    }

    // MARK: - F-07 (P2): Deferred history loads do not block main thread and merge intervening records

    func testF07_DeferredHistoryLoadsDoNotBlockMainThreadAndMergeInterveningRecords() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-hist", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. ErrorIncidentStore deferred initial load
        let incFile = dir.appendingPathComponent("error-incidents.json")
        let oldIncident = ErrorIncident(kind: .renderer, source: .app)
        try JSONEncoder().encode([oldIncident]).write(to: incFile)

        let incReadEntered = DispatchSemaphore(value: 0)
        let releaseIncRead = DispatchSemaphore(value: 0)
        defer { releaseIncRead.signal() }
        var incLoaded = false

        let initStart = Date()
        let incStore = ErrorIncidentStore(
            fileURL: incFile,
            asyncPersistence: true,
            deferInitialDiskLoad: true,
            initialDiskReaderForTesting: { url in
                incReadEntered.signal()
                _ = releaseIncRead.wait(timeout: .now() + 5.0)
                return try Data(contentsOf: url)
            },
            onDeferredLoadComplete: { incLoaded = true }
        )
        XCTAssertLessThan(Date().timeIntervalSince(initStart), 0.5, "F-07: ErrorIncidentStore init must not block main thread")
        XCTAssertEqual(incReadEntered.wait(timeout: .now() + 2.0), .success)

        // Record a new incident while initial disk read is still blocked.
        let liveIncident = ErrorIncident(kind: .fileSave, source: .app)
        incStore.record(liveIncident)
        releaseIncRead.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { incLoaded })
        let allIDs = Set(incStore.incidents.map(\.id))
        XCTAssertTrue(allIDs.contains(oldIncident.id), "F-07: Loaded disk incident must be present after deferred load")
        XCTAssertTrue(allIDs.contains(liveIncident.id), "F-07: Intervening recorded incident must survive deferred load merge")

        // 2. SettingsHistoryStore deferred initial load
        let setFile = dir.appendingPathComponent("settings-history.json")
        let seedStore = SettingsHistoryStore(fileURL: setFile, appVersion: "1.0.0")
        seedStore.record(key: "preferredAppearanceMode", oldValue: "system", newValue: "light", source: .settings)
        seedStore.flush()

        let setReadEntered = DispatchSemaphore(value: 0)
        let releaseSetRead = DispatchSemaphore(value: 0)
        defer { releaseSetRead.signal() }
        var setLoaded = false

        let setStart = Date()
        let histStore = SettingsHistoryStore(
            fileURL: setFile,
            appVersion: "1.0.0",
            deferInitialDiskLoad: true,
            initialDiskReaderForTesting: { url in
                setReadEntered.signal()
                _ = releaseSetRead.wait(timeout: .now() + 5.0)
                return try Data(contentsOf: url)
            },
            onDeferredLoadComplete: { setLoaded = true }
        )
        XCTAssertLessThan(Date().timeIntervalSince(setStart), 0.5, "F-07: SettingsHistoryStore init must not block main thread")
        XCTAssertEqual(setReadEntered.wait(timeout: .now() + 2.0), .success)
        histStore.record(key: "preferredAppearanceMode", oldValue: "light", newValue: "dark", source: .settings)
        releaseSetRead.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { setLoaded })
        XCTAssertEqual(histStore.snapshot().knownSettings["preferredAppearanceMode"], "dark")
        XCTAssertGreaterThanOrEqual(histStore.snapshot().events.count, 2)
    }

    // MARK: - F-08 (P2): Queued bootstrap snapshot never undoes a Settings button currentMode write

    @MainActor
    func testF08_QueuedBootstrapSnapshotDoesNotUndoSettingsCurrentModeWrite() throws {
        let prefURL = isolation.rootDirectory.appendingPathComponent("f08-prefs.plist")
        let seeded: [String: Any] = ["markdownAppearanceMode": AppearanceMode.light.rawValue]
        let seededData = try PropertyListSerialization.data(fromPropertyList: seeded, format: .binary, options: 0)
        try seededData.write(to: prefURL)

        let store = SharedPreferenceStore(fileURL: prefURL, alwaysReload: false, deferInitialDiskLoad: true)
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: isolation.defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false
        )
        let bootstrapApplied = expectation(description: "bootstrap applied")
        pref.startAsyncHostBootstrap(migrateFromAppGroup: false) {
            bootstrapApplied.fulfill()
        }
        // Immediately choose Dark via `currentMode` setter (the exact Settings button mutation path)
        // BEFORE the queued async bootstrap completion runs on MainActor!
        pref.currentMode = .dark
        wait(for: [bootstrapApplied], timeout: 3.0)
        XCTAssertEqual(pref.currentMode, .dark, "F-08: Queued Light bootstrap snapshot must NEVER revert Dark chosen via currentMode")
    }

    // MARK: - F-09 (P2): Retiring older temp ZIP uses atomic rmdir and never deletes sibling newer ZIP

    func testF09_RetireTemporaryAttachmentDoesNotDeleteConcurrentNewerSiblingZIP() throws {
        let root = isolation.rootDirectory.appendingPathComponent("f09-att", isDirectory: true)
        let incidentDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let leafA = incidentDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let leafB = incidentDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: leafA, withIntermediateDirectories: true)
        let zipA = leafA.appendingPathComponent("FluxMarkdown-reproduction.zip")
        try Data("OLD_ZIP_A".utf8).write(to: zipA)
        let zipB = leafB.appendingPathComponent("FluxMarkdown-reproduction.zip")

        IncidentDraft.afterRetireLeafBeforeParentCleanupForTesting = { dir in
            guard dir.standardizedFileURL.path == incidentDir.standardizedFileURL.path else { return }
            // Simulate preparation B creating its leaf and writing its ZIP right before A cleans up parent!
            try? FileManager.default.createDirectory(at: leafB, withIntermediateDirectories: true)
            try? Data("NEW_ZIP_B".utf8).write(to: zipB)
        }

        IncidentDraft.retireTemporaryAttachment(at: zipA, in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leafA.path), "Retired leaf A must be removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: zipB.path), "F-09: Concurrent newer leaf B ZIP must survive parent rmdir")
        XCTAssertEqual(try Data(contentsOf: zipB), Data("NEW_ZIP_B".utf8))
    }

    // MARK: - F-10 (P3): Referenced folder colliding with reserved root ZIP entry is rejected up front

    func testF10_ReferencedFolderCollidingWithReservedRootZIPEntryRejectedUpFront() {
        XCTAssertNil(FeedbackReproduction.relativeName("diagnostics.txt/plot.png"), "F-10: Directory named diagnostics.txt must be rejected")
        XCTAssertNil(FeedbackReproduction.relativeName("DIAGNOSTICS.TXT/sub/plot.png"), "F-10: Case-folded reserved first component must be rejected")
        XCTAssertNil(FeedbackReproduction.relativeName("document.md/chart.png"), "F-10: Directory named document.md must be rejected")
        XCTAssertEqual(FeedbackReproduction.relativeName("assets/plot.png"), "assets/plot.png", "F-10 control: Ordinary nested image remains allowed")
        XCTAssertEqual(FeedbackReproduction.relativeName("figs/diagnostics.txt"), "figs/diagnostics.txt", "F-10 control: Non-root filename remains allowed")
    }

    // MARK: - F-11 (P3): Completed XPC requests release callback captures immediately without waiting for timeout

    func testF11_CompletedXPCRequestReleasesCallbackCapturesImmediately() {
        final class LifetimeProbe {}
        weak var weakProbe: LifetimeProbe?
        var outcome: SearchLaunchOutcome?
        var invokeCount = 0

        autoreleasepool {
            let probe = LifetimeProbe()
            weakProbe = probe
            SearchLaunchClient.performWithProxyForTesting(
                { reply in
                    // Deliver immediate reply AND attempt a duplicate reply (must fire once).
                    reply(.confirmed)
                    reply(.failed)
                },
                timeout: 20.0,
                completion: { res in
                    _ = probe
                    invokeCount += 1
                    outcome = res
                }
            )
        }

        XCTAssertTrue(waitUntil(timeout: 2.0) { outcome != nil })
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(invokeCount, 1)
        XCTAssertTrue(waitUntil(timeout: 1.0) { weakProbe == nil }, "F-11: Callback captures must be released immediately after delivery without waiting 20s")
    }
}
