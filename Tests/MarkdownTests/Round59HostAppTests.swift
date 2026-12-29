import AppKit
import Foundation
import WebKit
import XCTest

private final class Round59HostMockURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var requestCount = 0
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requestCount += 1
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

final class Round59HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r59-host-app")
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveIndexReaderForTesting = nil
            GeneralFeedbackDraftStore.failedSaveLockTimeoutForTesting = nil
            GeneralFeedbackDraftStore.failedSaveLockMonotonicClockForTesting = nil
            FeedbackMaterialWindow.spillLockTimeoutForTesting = nil
            FeedbackMaterialWindow.spillLockMonotonicClockForTesting = nil
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
        }
        QuickLookRegistration.monotonicClockForTesting = nil
        LocalizationManager.appleLanguagesReaderForTesting = nil
        RecentDocumentOpenSequencer.shared.resetForTesting()
        Round59HostMockURLProtocol.lock.lock()
        Round59HostMockURLProtocol.requestCount = 0
        Round59HostMockURLProtocol.handler = nil
        Round59HostMockURLProtocol.lock.unlock()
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
        let suite = "Round59Host.\(tag).\(UUID().uuidString)"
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

    private func writeFailedSaveIndex(
        to dir: URL,
        entries: [[String: Any]]
    ) throws {
        let payload: [String: Any] = ["version": 1, "entries": entries]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try data.write(to: dir.appendingPathComponent("failed-saves-index.json"), options: .atomic)
    }

    private func makeIndexEntryDict(
        id: UUID,
        originIncidentID: UUID,
        text: String,
        filename: String,
        generation: UInt64
    ) -> [String: Any] {
        let bytes = Data(text.utf8)
        let digest = FeedbackAttachmentClient.digest(bytes)
        return [
            "id": id.uuidString,
            "originIncidentID": originIncidentID.uuidString,
            "originNotesRevision": 1,
            "originDiagnosticsRevision": 1,
            "originDiagnosticsContentRevision": 1,
            "originSaveRequestID": 1,
            "snapshotDigestSHA256": digest,
            "snapshotByteSize": bytes.count,
            "spilledFilename": filename,
            "storageGeneration": generation,
            "metadataRevision": 1,
            "defaultFilename": "FluxMarkdown-report.md",
            "isArchivedOldestDraft": false,
            "needsMaterialReassembly": false,
            "unverifiableMaterialBaseline": false,
            "materialsDriftDetected": false,
            "materialReadFailed": false,
            "includeFailureDiagnostics": true,
            "isOverflow": false,
        ]
    }

    // MARK: - H-F01 (P1): Damaged indexed target & damaged pending marker never sweep intact sibling

    @MainActor
    func testH59_01_DamagedIndexedTargetAndDamagedPendingMarkerPreserveIntactSibling() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let spillDirA = rootDir.appendingPathComponent("h01-caseA", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDirA, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDirA

        let rowID = UUID()
        let originID = UUID()
        let fullText = "Incident: \(originID.uuidString)\n\nImportant intact user report body."
        let g1Name = "failed-save-\(rowID.uuidString)-g1.md"
        let g2Name = "failed-save-\(rowID.uuidString)-g2.md"
        let g1URL = spillDirA.appendingPathComponent(g1Name)
        let g2URL = spillDirA.appendingPathComponent(g2Name)

        // Case A: Index points to truncated g2 while intact g1 matches exact length + digest!
        try Data(fullText.utf8).write(to: g1URL)
        try Data("Incident: truncated".utf8).write(to: g2URL)
        try writeFailedSaveIndex(to: spillDirA, entries: [
            makeIndexEntryDict(id: rowID, originIncidentID: originID, text: fullText, filename: g2Name, generation: 2)
        ])

        let storeA = GeneralFeedbackDraftStore()
        let doneA = expectation(description: "reconcile case A")
        storeA.reconcilePersistedFailedSavesOnLaunch { doneA.fulfill() }
        wait(for: [doneA], timeout: 3.0)

        XCTAssertTrue(FileManager.default.fileExists(atPath: g1URL.path), "Intact g1 copy MUST survive startup repair")
        let rowA = try XCTUnwrap(storeA.failedReportSaves.first { $0.id == rowID })
        XCTAssertFalse(rowA.snapshotCorrupted, "Repaired row from intact g1 must not remain corrupted")
        XCTAssertEqual(rowA.spilledSnapshotURL?.lastPathComponent, g1Name)

        // Case B: Index points to intact g1 and dead-PID pending marker points to truncated g2 across 2 launches!
        let spillDirB = rootDir.appendingPathComponent("h01-caseB", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDirB, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDirB
        let rowIDB = UUID()
        let originIDB = UUID()
        let g1BName = "failed-save-\(rowIDB.uuidString)-g1.md"
        let g2BName = "failed-save-\(rowIDB.uuidString)-g2.md"
        let g1BURL = spillDirB.appendingPathComponent(g1BName)
        let g2BURL = spillDirB.appendingPathComponent(g2BName)
        try Data(fullText.utf8).write(to: g1BURL)
        try Data("truncated-g2".utf8).write(to: g2BURL)
        let g1Entry = makeIndexEntryDict(id: rowIDB, originIncidentID: originIDB, text: fullText, filename: g1BName, generation: 1)
        try writeFailedSaveIndex(to: spillDirB, entries: [g1Entry])

        let g2Entry = makeIndexEntryDict(id: rowIDB, originIncidentID: originIDB, text: fullText, filename: g2BName, generation: 2)
        let markerPayload: [String: Any] = [
            "version": 1,
            "id": rowIDB.uuidString,
            "spilledFilename": g2BName,
            "storageGeneration": 2,
            "snapshotByteSize": Data(fullText.utf8).count,
            "snapshotDigestSHA256": FeedbackAttachmentClient.digest(Data(fullText.utf8)),
            "ownerPID": 999999, // Dead PID
            "record": g2Entry,
        ]
        let markerURL = spillDirB.appendingPathComponent("failed-save-pending-\(rowIDB.uuidString)-g2.json")
        try JSONSerialization.data(withJSONObject: markerPayload).write(to: markerURL)

        for launch in 1...2 {
            let s = GeneralFeedbackDraftStore()
            let done = expectation(description: "launch \(launch)")
            s.reconcilePersistedFailedSavesOnLaunch { done.fulfill() }
            wait(for: [done], timeout: 3.0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: g1BURL.path), "Launch \(launch): intact g1 must NEVER be swept")
            let row = try XCTUnwrap(s.failedReportSaves.first { $0.id == rowIDB })
            XCTAssertFalse(row.snapshotCorrupted, "Launch \(launch): damaged marker must not displace verified g1")
            XCTAssertEqual(row.spilledSnapshotURL?.lastPathComponent, g1BName)
        }
    }

    // MARK: - H-F02 (P1): Retry spill cleanup revalidates under lock and never deletes restored active file

    @MainActor
    func testH59_02_RetrySpillCleanupRevalidatesIndexAndNeverDeletesRestoredActiveReport() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let spillDir = rootDir.appendingPathComponent("h02-shared-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let rowID = UUID()
        let originID = UUID()
        let fullText = "Incident: \(originID.uuidString)\n\nReport restored by Instance B."
        let g1Name = "failed-save-\(rowID.uuidString)-g1.md"
        let g2Name = "failed-save-\(rowID.uuidString)-g2.md"
        let g1URL = spillDir.appendingPathComponent(g1Name)
        let g2URL = spillDir.appendingPathComponent(g2Name)
        try Data(fullText.utf8).write(to: g1URL)
        try Data(fullText.utf8).write(to: g2URL)
        try writeFailedSaveIndex(to: spillDir, entries: [
            makeIndexEntryDict(id: rowID, originIncidentID: originID, text: fullText, filename: g2Name, generation: 2)
        ])

        // Instance A tries to sweep g1; inject permission error once so A records a pending cleanup failure!
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = { url in
            if url.lastPathComponent == g1Name {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            try FileManager.default.removeItem(at: url)
        }
        let storeA = GeneralFeedbackDraftStore()
        let doneA = expectation(description: "instance A scan")
        storeA.reconcilePersistedFailedSavesOnLaunch { doneA.fulfill() }
        wait(for: [doneA], timeout: 3.0)
        XCTAssertEqual(storeA.failedSpillCleanupFailures.count, 1)
        let cleanupFailureID = try XCTUnwrap(storeA.failedSpillCleanupFailures.first?.id)

        // Now g2 disappears and Instance B reconciles, repairing the index to point to g1!
        GeneralFeedbackDraftStore.failedSaveSpillRemoverForTesting = nil
        try FileManager.default.removeItem(at: g2URL)
        let storeB = GeneralFeedbackDraftStore()
        let doneB = expectation(description: "instance B restores g1")
        storeB.reconcilePersistedFailedSavesOnLaunch { doneB.fulfill() }
        wait(for: [doneB], timeout: 3.0)
        XCTAssertEqual(storeB.failedReportSaves.first(where: { $0.id == rowID })?.spilledSnapshotURL?.lastPathComponent, g1Name)

        // Clicking Try Again in Instance A MUST revalidate under lock, see g1 is active in index,
        // retire the obsolete cleanup item, and NEVER delete g1!
        let retryDone = expectation(description: "instance A retry cleanup")
        var retryOK = false
        storeA.retryFailedSpillCleanup(cleanupFailureID) { ok in
            retryOK = ok
            retryDone.fulfill()
        }
        wait(for: [retryDone], timeout: 3.0)
        XCTAssertTrue(retryOK)
        XCTAssertTrue(storeA.failedSpillCleanupFailures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: g1URL.path),
                      "Retry cleanup MUST NOT unlink g1 after Instance B restored it into the live index!")
    }

    // MARK: - H-F03 (P1): Deferred follow-up pauses polling & registration until opt-out read settles

    @MainActor
    func testH59_03_DeferredFollowUpHoldsPollingAndRegistrationWhenOptOutReadDelayedPastWatchdog() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let defaults = try makeIsolatedDefaults("h03")
        let historyURL = rootDir.appendingPathComponent("h03-followup.json")

        var initialState = FeedbackFollowUpState()
        let incID = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        initialState.register(incident: incID, date: createdAt)
        let issue77 = FeedbackIssue(number: 77, title: "Test", body: "", author: "reporter", createdAt: createdAt)
        try initialState.associate(incident: incID, candidates: [issue77], manual: true)
        try initialState.save(to: historyURL)

        Round59HostMockURLProtocol.lock.lock()
        Round59HostMockURLProtocol.requestCount = 0
        Round59HostMockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data("[]".utf8))
        }
        Round59HostMockURLProtocol.lock.unlock()

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round59HostMockURLProtocol.self]
        let session = URLSession(configuration: cfg)

        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        defer { readRelease.signal() }

        let controller = FeedbackFollowUpController(
            file: historyURL,
            session: session,
            defaults: defaults,
            deferInitialLoad: true,
            followRepliesReaderForTesting: {
                readEntered.signal()
                _ = readRelease.wait(timeout: .now() + 2.0)
                return false
            },
            followRepliesHydrationTimeoutForTesting: 0.08
        )
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)
        // Trigger refresh and register while preference is still unresolved & delayed past watchdog!
        controller.refresh(force: true)
        let extraIncident = ErrorFeedback.capture(.renderer, stage: "h03-extra", useCachedPreferences: true)
        controller.register(extraIncident)

        // Wait past the 0.08s watchdog while reader is still blocked.
        _ = waitUntil(timeout: 0.25) { false }
        Round59HostMockURLProtocol.lock.lock()
        let reqsBeforeResolve = Round59HostMockURLProtocol.requestCount
        Round59HostMockURLProtocol.lock.unlock()
        XCTAssertEqual(reqsBeforeResolve, 0, "No GitHub request may start while saved opt-out preference is unresolved")
        XCTAssertFalse(controller.state.reports.contains(where: { $0.incident == extraIncident.id }),
                       "New registration must wait until followReplies preference resolves")

        // Release delayed opt-out read (`false`): controller resolves to disabled with ZERO requests and drops registration!
        readRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { controller.isFollowRepliesPrefResolvedForTesting && !controller.followRepliesEnabled })
        _ = waitUntil(timeout: 0.15) { false }
        Round59HostMockURLProtocol.lock.lock()
        let reqsAfterResolve = Round59HostMockURLProtocol.requestCount
        Round59HostMockURLProtocol.lock.unlock()
        XCTAssertEqual(reqsAfterResolve, 0, "Resolved opt-out must NEVER contact GitHub")
        XCTAssertFalse(controller.state.reports.contains(where: { $0.incident == extraIncident.id }))
    }

    // MARK: - H-F04 (P1): Large Source render builds payload off-main and passes prevContent once via structured args

    @MainActor
    func testH59_04_SourceRenderBuildsPayloadOffMainAndPassesStructuredArgumentsWithSinglePrevContent() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("h04-large.md")
        let rev1 = String(repeating: "Line A 0123456789abcdef\n", count: 8000)
        let rev2 = rev1 + "Added final line\n"
        try rev1.write(to: docURL, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coord = MarkdownWebView.Coordinator()
        coord.currentWebView = webView
        coord.isWebViewLoaded = true
        defer { coord.teardown(webView: webView) }

        var prepareThreads: [Bool] = []
        let threadLock = NSLock()
        coord.onPrepareRenderContentThreadForTesting = { isMain in
            threadLock.lock()
            prepareThreads.append(isMain)
            threadLock.unlock()
        }

        var capturedCalls: [(script: String, args: [String: Any])] = []
        coord.renderStructuredCallForTesting = { script, args, cb in
            capturedCalls.append((script, args))
            cb(.success(["status": "completed"]))
        }

        // First render (rev1) commits baseline (fileURL: nil avoids background HostFileMonitor disk-reload race).
        coord.render(
            webView: webView,
            content: rev1,
            fileURL: nil,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedCalls.count == 1 && coord.lastCommittedContentForTesting?.content == rev1 })

        // Second render (rev2) changes 1 line in Source view!
        coord.render(
            webView: webView,
            content: rev2,
            fileURL: nil,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedCalls.count == 2 && coord.lastCommittedContentForTesting?.content == rev2 })

        let second = capturedCalls[1]
        XCTAssertLessThan(second.script.utf8.count, 1024,
                          "Structured callAsyncJavaScript template must stay tiny instead of interpolating document strings")
        XCTAssertEqual(second.args["content"] as? String, rev2)
        XCTAssertEqual(second.args["prev"] as? String, rev1)
        let opts = try XCTUnwrap(second.args["options"] as? [String: Any])
        XCTAssertNil(opts["prevContent"],
                     "Source mode must NOT duplicate prevContent inside options when passed as dedicated `prev` argument")
        threadLock.lock()
        let mains = prepareThreads
        threadLock.unlock()
        XCTAssertEqual(mains.count, 2)
        XCTAssertTrue(mains.allSatisfy { !$0 }, "prepareRenderContent must execute off MainActor")
    }

    // MARK: - H-F05 (P2): Slow notified-log read holds duplicate notification and preserves history

    @MainActor
    func testH59_05_SlowNotifiedLogReadHoldsDuplicateNotificationsAndPreservesHistory() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let defaults = try makeIsolatedDefaults("h05")
        let historyURL = rootDir.appendingPathComponent("h05-followup.json")

        let incID = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let issue = FeedbackIssue(number: 88, title: "Issue 88", body: "", author: "reporter", createdAt: createdAt)
        let reply = FeedbackReply(id: 5001, author: "maintainer", body: "Fixed", createdAt: Date(timeIntervalSince1970: 1_700_000_100))
        var state = FeedbackFollowUpState()
        state.register(incident: incID, date: createdAt)
        try state.associate(incident: incID, candidates: [issue], manual: true)
        state.merge(number: issue.number, replies: [reply])
        try state.save(to: historyURL)
        let unreadID = try XCTUnwrap(state.unread.first?.id)

        let logRelease = DispatchSemaphore(value: 0)
        defer { logRelease.signal() }

        let controller = FeedbackFollowUpController(
            file: historyURL,
            defaults: defaults,
            deferInitialLoad: true,
            followRepliesReaderForTesting: { true },
            notifiedLogReaderForTesting: {
                _ = logRelease.wait(timeout: .now() + 2.0)
                return ["older-reply-1", unreadID]
            },
            followRepliesHydrationTimeoutForTesting: 0.06
        )

        var deliveredIDs: [String] = []
        controller.notificationAdder = { req, cb in
            if let rid = req.content.userInfo["reply"] as? String {
                deliveredIDs.append(rid)
            }
            cb(nil)
        }

        // Wait for history load & watchdog timeout while notifiedLog is still delayed!
        XCTAssertTrue(waitUntil(timeout: 2.0) { !controller.state.unread.isEmpty })
        _ = waitUntil(timeout: 0.12) { false }
        controller.notifyNewReplies()
        XCTAssertTrue(deliveredIDs.isEmpty, "Notification scheduling must hold while notifiedLog is unresolved")

        // Release delayed log containing `unreadID`: must NOT fire duplicate alert!
        logRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { controller.isNotifiedLogResolvedForTesting })
        _ = waitUntil(timeout: 0.15) { false }
        XCTAssertTrue(deliveredIDs.isEmpty, "Already-announced reply in delayed notifiedLog must NEVER be notified again")
    }

    // MARK: - H-F06 (P2) & H-F16 (P3): Accepted notification writes tracked in quit flush & timed-out waiters removed

    @MainActor
    func testH59_06_And_16_AcceptedNotificationWritesTrackedInQuitFlushAndTimedOutWaitersRemoved() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let defaults = try makeIsolatedDefaults("h06")
        let historyURL = rootDir.appendingPathComponent("h06-followup.json")

        let incID = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let issue = FeedbackIssue(number: 99, title: "Issue 99", body: "", author: "reporter", createdAt: createdAt)
        let reply = FeedbackReply(id: 6001, author: "maintainer", body: "Reply", createdAt: Date(timeIntervalSince1970: 1_700_000_200))
        var state = FeedbackFollowUpState()
        state.register(incident: incID, date: createdAt)
        try state.associate(incident: incID, candidates: [issue], manual: true)
        state.merge(number: issue.number, replies: [reply])
        try state.save(to: historyURL)

        let controller = FeedbackFollowUpController(
            file: historyURL,
            defaults: defaults,
            deferInitialLoad: true,
            followRepliesReaderForTesting: { true },
            notifiedLogReaderForTesting: { [] }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            controller.isFollowRepliesPrefResolvedForTesting
                && controller.isNotifiedLogResolvedForTesting
                && !controller.state.unread.isEmpty
        })

        // Block followRepliesPrefWriteQueue to observe quit flush & waiter cleanup!
        let writeEntered = DispatchSemaphore(value: 0)
        let writeRelease = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { writeRelease.signal() } }
        var blockedOnce = false
        let blockLock = NSLock()
        controller.followRepliesPrefWriteHookForTesting = { _ in
            blockLock.lock()
            let shouldBlock = !blockedOnce
            blockedOnce = true
            blockLock.unlock()
            if shouldBlock {
                writeEntered.signal()
                _ = writeRelease.wait(timeout: .now() + 3.0)
            }
        }

        let delivered = expectation(description: "notification accepted")
        controller.notificationAdder = { _, cb in
            cb(nil)
            DispatchQueue.main.async { delivered.fulfill() }
        }
        controller.notifyNewReplies()
        wait(for: [delivered], timeout: 2.0)
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2.0), .success)

        // H-F06: Pending notifiedLog / owner writes MUST mark quit persistence pending!
        XCTAssertTrue(controller.hasPendingFollowRepliesPrefWrite)
        XCTAssertTrue(controller.hasPendingTerminationPersistence)

        // H-F16: Trigger 3 timed-out quit flushes while write is blocked -> waiter count MUST drop back to 0!
        var callbackCount = 0
        for _ in 0..<3 {
            let timedOut = expectation(description: "quit flush times out")
            controller.flushPendingPersistenceForTermination(timeout: 0.05, thawOnFinish: true) { ok in
                callbackCount += 1
                XCTAssertFalse(ok)
                timedOut.fulfill()
            }
            wait(for: [timedOut], timeout: 1.0)
        }
        XCTAssertEqual(controller.followRepliesPrefFlushWaiterCountForTesting, 0,
                       "H-F16: Timed-out follow-up quit waiters must be removed immediately under lock")

        // Release write queue and verify final quit flush succeeds and callback count stayed exact.
        writeRelease.signal()
        let finalFlush = expectation(description: "final quit flush succeeds")
        controller.flushPendingPersistenceForTermination(timeout: 2.0, thawOnFinish: true) { ok in
            XCTAssertTrue(ok)
            finalFlush.fulfill()
        }
        wait(for: [finalFlush], timeout: 3.0)
        XCTAssertEqual(callbackCount, 3)

        // Also test StarReminderStore H-F16 waiter cleanup on repeated timeouts!
        let starDefaults = try makeIsolatedDefaults("h16-star")
        let starStore = StarReminderStore(defaults: starDefaults, deferInitialLoad: true, initialLoaderForTesting: { nil })
        XCTAssertTrue(waitUntil(timeout: 2.0) { !starStore.isInitialLoadPendingForTesting && !starStore.hasPendingPersistence })
        let starWriteEntered = DispatchSemaphore(value: 0)
        let starWriteRelease = DispatchSemaphore(value: 0)
        defer { starWriteRelease.signal() }
        starStore.writerForTesting = { _ in
            starWriteEntered.signal()
            _ = starWriteRelease.wait(timeout: .now() + 3.0)
        }
        starStore.stop(.optedOut)
        XCTAssertEqual(starWriteEntered.wait(timeout: .now() + 2.0), .success)
        var starTimeoutCount = 0
        for _ in 0..<3 {
            let t = expectation(description: "star wait timeout")
            starStore.waitForPendingPersistenceAsync(timeout: 0.05) { ok in
                starTimeoutCount += 1
                XCTAssertFalse(ok)
                t.fulfill()
            }
            wait(for: [t], timeout: 1.0)
        }
        XCTAssertEqual(starStore.flushWaiterCountForTesting, 0,
                       "H-F16: Timed-out StarReminderStore quit waiters must be removed immediately under lock")
        starWriteRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !starStore.hasPendingPersistence })
        XCTAssertEqual(starTimeoutCount, 3)
    }

    // MARK: - H-F07 (P2): Slow Star reminder read preserves persisted opt-out across reading after timeout

    @MainActor
    func testH59_07_SlowStarReminderReadTimeoutPreservesPersistedOptOutAcrossReading() throws {
        let defaults = try makeIsolatedDefaults("h07")
        var optedOut = StarReminderState(firstSeen: Date(timeIntervalSince1970: 1_700_000_000))
        optedOut.stopReason = .optedOut
        let seededData = try JSONEncoder().encode(optedOut)

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }

        let writesLock = NSLock()
        var writtenStates: [StarReminderState] = []

        let store = StarReminderStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return seededData
            },
            initialLoadTimeoutForTesting: 0.06
        )
        store.writerForTesting = { data in
            if let decoded = try? JSONDecoder().decode(StarReminderState.self, from: data) {
                writesLock.lock()
                writtenStates.append(decoded)
                writesLock.unlock()
            }
        }
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 1.0) { store.isBaselineUnknownAfterTimeoutForTesting })

        // Reading 35s AFTER watchdog timeout while baseline is still unknown MUST NOT overwrite disk!
        store.recordReading(seconds: 35, now: Date())
        XCTAssertFalse(store.claim(UUID(), now: Date()), "Invitations must remain suppressed while baseline is unknown")
        writesLock.lock()
        let writesWhileUnknown = writtenStates.count
        writesLock.unlock()
        XCTAssertEqual(writesWhileUnknown, 0, "Automatic reading while baseline is unknown must NOT persist provisional nil stopReason")

        // Release delayed loader returning `.optedOut`: must preserve `.optedOut`!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { store.isBaselineLoadedForTesting })
        XCTAssertEqual(store.state.stopReason, .optedOut)
        XCTAssertFalse(store.enabled)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.hasPendingPersistence })
        writesLock.lock()
        let finalWritten = writtenStates.last
        writesLock.unlock()
        XCTAssertEqual(finalWritten?.stopReason, .optedOut, "Persisted state after late merge MUST retain .optedOut")
    }

    // MARK: - H-F08 (P2): Late hydrated host window frame never overrides explicit search placement

    @MainActor
    func testH59_08_ExplicitSearchPlacementBlocksLateHydratedHostWindowFrame() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("h08-search.md")
        try "# Search Target\n".write(to: docURL, atomically: true, encoding: .utf8)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let defaults = try makeIsolatedDefaults("h08")
        let plistURL = rootDir.appendingPathComponent("h08-shared.plist")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: plistURL),
            localStore: defaults,
            migrateFromAppGroup: false,
            deferLocalStoreIO: false
        )
        let savedFrame = NSRect(x: 50, y: 60, width: 720, height: 540)
        prefs.hostWindowFrame = savedFrame

        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = docURL
        coord.monitor(
            window: window,
            startupPhase: .applyingDefault,
            awaitingLocalFrameHydration: true,
            preferences: prefs
        )

        // Apply an explicit search placement while awaiting local frame hydration!
        let store = DocumentWindowPlacementStore()
        let searchFrame = NSRect(x: 240, y: 180, width: 920, height: 680)
        let placement = try XCTUnwrap(SearchWindowPlacement(frame: searchFrame, displayID: 1))
        store.set(placement, for: docURL)
        let applied = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: docURL,
            store: store,
            screensProvider: { [SearchWindowPlacement.Screen(id: 1, visibleFrame: NSRect(x: 0, y: 0, width: 1920, height: 1080))] }
        )
        XCTAssertNotNil(applied)

        // Late local-preference hydration arrives with a different savedFrame: MUST NOT override search placement!
        let appliedHydrated = coord.applyHydratedHostWindowFrameIfEligible(
            preferences: prefs,
            visibleFramesProvider: { [NSRect(x: 0, y: 0, width: 1920, height: 1080)] }
        )
        XCTAssertFalse(appliedHydrated, "Late hydrated host frame must NOT override an explicit search placement")
        XCTAssertEqual(window.frame.origin.x, searchFrame.origin.x, accuracy: 2.0)
        XCTAssertEqual(window.frame.size.width, searchFrame.size.width, accuracy: 2.0)
        coord.stopMonitoring()
    }

    // MARK: - H-F09 (P2): Monotonic CLI budget halts unverified repair mutation and cleans up self-test fixture

    @MainActor
    func testH59_09_CLIBudgetSkipsUnverifiedRepairMutationAndCleansSelfTestFixtureBeforeOuterDeadline() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let fakeApp = rootDir.appendingPathComponent("FakeFlux.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)
        let ledgerURL = rootDir.appendingPathComponent("h09-ledger.json")

        var fakeNow: TimeInterval = 100.0
        QuickLookRegistration.monotonicClockForTesting = { fakeNow }
        var invokedArgs: [[String]] = []
        let repairDeadline = fakeNow + 52.0

        let result = QuickLookRegistration.repair(
            appURL: fakeApp,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .absent,
                    userHasOrdered: .absent
                )
            },
            ledgerURL: ledgerURL,
            deadlineUptime: repairDeadline,
            timedRunner: { exe, args, _ in
                invokedArgs.append([exe] + args)
                // Each early step takes 13s (52s total across 4 steps -> <3s left before pluginkit -e use!).
                fakeNow += 13.0
                if exe.hasSuffix("pluginkit") && args.contains("-m") {
                    return RegistrationCommandResult(
                        status: 0,
                        output: "    com.xykong.Markdown.QuickLook(1.0)\tPath = \(fakeExt.path)\n"
                    )
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.errors.contains("extension-enable:-15"),
                      "Repair must refuse to start `pluginkit -e use` when remaining budget cannot verify it; errors=\(result.errors)")
        XCTAssertFalse(invokedArgs.contains(where: { $0.contains("-e") && $0.contains("use") }),
                       "Must NOT invoke mutating `pluginkit -e use` when budget is nearly exhausted")

        // Self-test part: monotonic budget expires during slow log queries -> finishes & deletes fixture dir!
        let selfTestDefaults = try makeIsolatedDefaults("h09-st")
        let st = QuickLookSelfTest()
        st.defaultsStoreForTesting = selfTestDefaults
        var stNow: TimeInterval = 200.0
        st.monotonicClockForTesting = { stNow }
        st.pollDelayForTesting = 0.01
        st.extensionInfoProviderForTesting = { (fakeExt.appendingPathComponent("Contents/MacOS/MarkdownPreview"), "1.0", "1") }
        var createdFixtureDir: URL?
        st.createDirectoryForTesting = { dir in
            createdFixtureDir = dir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var queryCount = 0
        st.logQueryTimedRunnerForTesting = { _, _ in
            queryCount += 1
            stNow += 8.0
            return RegistrationCommandResult(status: 0, output: "[]")
        }

        let stDone = expectation(description: "self-test finishes cleanly under budget")
        var stResult: QuickLookSelfTest.RunResult?
        st.startWithResult(deadlineUptime: stNow + 20.0) { res in
            stResult = res
            stDone.fulfill()
        }
        wait(for: [stDone], timeout: 3.0)
        XCTAssertEqual(stResult?.outcome, .unconfirmed)
        XCTAssertLessThan(queryCount, 8, "Self-test must stop before all 8 queries when monotonic budget expires")
        let dir = try XCTUnwrap(createdFixtureDir)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !FileManager.default.fileExists(atPath: dir.path) },
                      "Self-test must clean up its temporary fixture directory before returning")
    }

    // MARK: - H-F10 (P2): Coalesced Show ZIP bounds hung reads and prevents stale error from undoing reveal

    @MainActor
    func testH59_10_CoalescedShowZIPTimesOutHungReadWithoutAccumulatingWorkers() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let zipURL = rootDir.appendingPathComponent("h10-package.zip")
        let zipBytes = Data("PK\u{03}\u{04}fake-zip".utf8)
        try zipBytes.write(to: zipURL)
        let digest = FeedbackAttachmentClient.digest(zipBytes)

        let incident = ErrorFeedback.capture(.renderer, stage: "h10-showzip", useCachedPreferences: true)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(document: "# Test\n", sample: nil, originalURL: nil, provenance: "test", displayName: "doc.md")
        draft.includeDocument = true
        let win = FeedbackMaterialWindow(draft)
        win.window?.isReleasedWhenClosed = false
        defer { win.close() }
        win.configureSavedPackageForTesting(url: zipURL, digest: digest)
        win.showZIPVerifyTimeoutForTesting = 0.1

        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        defer { readRelease.signal() }
        var readInvocations = 0
        let invLock = NSLock()
        win.showZIPReaderForTesting = { _, _ in
            invLock.lock()
            readInvocations += 1
            invLock.unlock()
            readEntered.signal()
            _ = readRelease.wait(timeout: .now() + 2.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }

        // Fire two rapid Show ZIP triggers while the first read is hung: second MUST coalesce!
        win.triggerShowZIPForTesting()
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)
        win.triggerShowZIPForTesting()
        invLock.lock()
        let countWhileInFlight = readInvocations
        invLock.unlock()
        XCTAssertEqual(countWhileInFlight, 1, "Repeated Show ZIP clicks while verifying must coalesce instead of stacking reads")

        // Wait for the bounded 0.1s timeout to settle failure UI cleanly!
        XCTAssertTrue(waitUntil(timeout: 2.0) { !win.isVerifyingZIPForRevealForTesting })
        readRelease.signal()
    }

    // MARK: - H-F11 (P2): Retry Loading Saved Reports rebinds existing unmodified row to repaired sibling

    @MainActor
    func testH59_11_RetryLoadingSavedReportsRebindsExistingRowToRepairedSiblingAndCopySucceeds() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let spillDir = rootDir.appendingPathComponent("h11-rebind", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let rowID = UUID()
        let originID = UUID()
        let fullText = "Incident: \(originID.uuidString)\n\nRecoverable intact content."
        let g1Name = "failed-save-\(rowID.uuidString)-g1.md"
        let g2Name = "failed-save-\(rowID.uuidString)-g2.md"
        let g1URL = spillDir.appendingPathComponent(g1Name)
        let g2URL = spillDir.appendingPathComponent(g2Name)
        try Data(fullText.utf8).write(to: g1URL)
        try Data(fullText.utf8).write(to: g2URL)

        let otherID = UUID()
        let otherName = "failed-save-\(otherID.uuidString)-g1.md"
        try writeFailedSaveIndex(to: spillDir, entries: [
            makeIndexEntryDict(id: rowID, originIncidentID: originID, text: fullText, filename: g2Name, generation: 2),
            makeIndexEntryDict(id: otherID, originIncidentID: UUID(), text: "other", filename: otherName, generation: 1),
        ])

        // First scan: `otherName` fails transiently (leaving inventory incomplete so g1 is NOT swept),
        // while `rowID` loads pointing to `g2`!
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = { url in
            if url.lastPathComponent == otherName {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return try Data(contentsOf: url)
        }
        let store = GeneralFeedbackDraftStore()
        let scan1 = expectation(description: "first scan")
        store.reconcilePersistedFailedSavesOnLaunch { scan1.fulfill() }
        wait(for: [scan1], timeout: 3.0)
        XCTAssertEqual(store.failedReportSaves.first(where: { $0.id == rowID })?.spilledSnapshotURL?.lastPathComponent, g2Name)

        // Now remove g2, resolve other error, and run Retry Loading Saved Reports!
        GeneralFeedbackDraftStore.failedSaveSpillReaderForTesting = nil
        try FileManager.default.removeItem(at: g2URL)
        try Data("other".utf8).write(to: spillDir.appendingPathComponent(otherName))

        let scan2 = expectation(description: "retry scan rebinds existing row to g1")
        store.reconcilePersistedFailedSavesOnLaunch { scan2.fulfill() }
        wait(for: [scan2], timeout: 3.0)

        let reboundRow = try XCTUnwrap(store.failedReportSaves.first { $0.id == rowID })
        XCTAssertEqual(reboundRow.spilledSnapshotURL?.lastPathComponent, g1Name,
                       "H-F11: Existing unmodified row MUST rebind from missing g2 to repaired g1")
        XCTAssertEqual(reboundRow.storageGeneration, 1)
        XCTAssertFalse(reboundRow.snapshotCorrupted)
    }

    // MARK: - H-F12 (P2): Discard transaction pre-sizing batches 4000 files under 1 MiB and recovers legacy oversized tx

    func testH59_12_DiscardPreSizingBatchesLargeInventoryWithinLimitAndRecoversLegacyOversizedTx() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let incidentID = UUID()
        let urls = (0..<4000).map { i in
            rootDir.appendingPathComponent("\(incidentID.uuidString).draft-\(String(format: "%04d", i))-\(UUID().uuidString).json")
        }
        let batches = try XCTUnwrap(
            FeedbackMaterialWindow.partitionDiscardURLsIntoTransactionBatches(urls, incidentID: incidentID),
            "4,000 versioned filenames must partition cleanly into recoverable batches"
        )
        XCTAssertGreaterThan(batches.count, 1, "4,000 files exceed 1 MiB with rollback names and must split into >1 batch")
        XCTAssertEqual(batches.flatMap { $0 }.count, 4000)

        let sampleStage = ".discard-stage-\(UUID().uuidString).tmp"
        let sampleRB = ".discard-rb-\(UUID().uuidString).bak"
        for batch in batches {
            let entries: [[String: Any]] = batch.map {
                [
                    "originalFilename": $0.lastPathComponent,
                    "stagedFilename": sampleStage,
                    "rollbackFilename": sampleRB,
                ]
            }
            let payload: [String: Any] = [
                "version": 1,
                "transactionID": UUID().uuidString,
                "incidentID": incidentID.uuidString,
                "ownerPID": Int(Int32.max),
                "committed": true,
                "entries": entries,
            ]
            let encoded = try JSONSerialization.data(withJSONObject: payload)
            XCTAssertLessThanOrEqual(encoded.count, FeedbackMaterialWindow.maxDiscardTransactionBytes,
                                     "Every batch's worst-case transaction JSON must stay <= 1 MiB")
        }

        // Legacy oversized (>1 MiB, <=8 MiB) interrupted discard transaction still recovers cleanly!
        let legacyDir = rootDir.appendingPathComponent("h12-legacy-tx", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let stagedName = ".flux-discard-stage-\(UUID().uuidString).tmp"
        let origName = "\(incidentID.uuidString).draft-0000.json"
        let stagedURL = legacyDir.appendingPathComponent(stagedName)
        let origURL = legacyDir.appendingPathComponent(origName)
        try Data("{\"preserved\":true}".utf8).write(to: stagedURL)
        var legacyEntries: [[String: Any]] = [
            ["originalFilename": origName, "stagedFilename": stagedName]
        ]
        for i in 1...6200 {
            legacyEntries.append([
                "originalFilename": "\(incidentID.uuidString).draft-\(String(format: "%04d", i))-\(UUID().uuidString).json",
                "stagedFilename": ".flux-discard-stage-\(UUID().uuidString).tmp",
            ])
        }
        let legacyPayload: [String: Any] = [
            "version": 1,
            "transactionID": UUID().uuidString,
            "incidentID": incidentID.uuidString,
            "ownerPID": 999999,
            "committed": false,
            "entries": legacyEntries,
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyPayload)
        XCTAssertGreaterThan(legacyData.count, FeedbackMaterialWindow.maxDiscardTransactionBytes,
                             "Test fixture must exceed the 1 MiB single-transaction write limit")
        let legacyTxURL = legacyDir.appendingPathComponent(".flux-discard-tx-\(UUID().uuidString).json")
        try legacyData.write(to: legacyTxURL)

        let reconDone = expectation(description: "legacy >1 MiB discard transaction reconciles")
        var hadError = true
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsWithResultAsync(in: legacyDir) { err in
            hadError = err
            reconDone.fulfill()
        }
        wait(for: [reconDone], timeout: 5.0)
        XCTAssertFalse(hadError, "Legacy oversized >1 MiB discard transaction must reconcile cleanly")
        XCTAssertTrue(FileManager.default.fileExists(atPath: origURL.path), "Uncommitted staged file must be restored")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyTxURL.path), "Reconciled legacy journal must be removed")
    }

    // MARK: - H-F13 (P2): Superseded Open Recent never displays, closes unused doc, suppresses scene history, keeps already-open doc

    @MainActor
    func testH59_13_SupersededOpenRecentDoesNotDisplayOrOverrideHistoryAndPreservesAlreadyOpenDoc() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urlA = rootDir.appendingPathComponent("h13-A.md")
        let urlB = rootDir.appendingPathComponent("h13-B.md")
        try "# A\n".write(to: urlA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: urlB, atomically: true, encoding: .utf8)

        let defaults = try makeIsolatedDefaults("h13")
        let history = RecentDocumentHistory(defaults: defaults, deferDefaultsIO: false)
        let sequencer = RecentDocumentOpenSequencer()

        let docA = NSDocument()
        let winA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: true)
        winA.isReleasedWhenClosed = false
        let wcA = NSWindowController(window: winA)
        docA.addWindowController(wcA)
        let docB = NSDocument()
        var presented: [NSDocument] = []
        var closed: [NSDocument] = []
        var finishOpenA: ((NSDocument?, Bool, Error?) -> Void)?

        // Select A (resolves fast, document read stays pending).
        RecentDocumentCommands.openURL(
            urlA,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in finishOpenA = cb },
            presentDocument: { doc, _ in presented.append(doc) },
            closeSupersededDocument: { doc in closed.append(doc) }
        )
        XCTAssertNotNil(finishOpenA)

        // Select B and let B complete first!
        let bDone = expectation(description: "B opens and records")
        RecentDocumentCommands.openURL(
            urlB,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in cb(docB, false, nil) },
            presentDocument: { doc, _ in presented.append(doc) },
            closeSupersededDocument: { doc in closed.append(doc) },
            recordHistory: { u, r in
                history.record(u, replacing: r)
                bDone.fulfill()
            }
        )
        wait(for: [bDone], timeout: 2.0)

        // Now superseded A finishes with `alreadyOpen: false`: must NOT present, MUST close docA,
        // and MUST suppress SwiftUI scene `onAppear` from prepending A over B!
        let aSuperseded = expectation(description: "A finishes superseded")
        finishOpenA?(docA, false, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { closed.contains(where: { $0 === docA }) })
        aSuperseded.fulfill()
        wait(for: [aSuperseded], timeout: 1.0)

        XCTAssertEqual(presented.count, 1)
        XCTAssertTrue(presented.first === docB, "Only winning request B may present")
        XCTAssertEqual(history.urls.first?.lastPathComponent, "h13-B.md")
        XCTAssertFalse(sequencer.shouldRecordSceneAppearance(for: urlA),
                       "Superseded A's scene appearance must be suppressed so it cannot displace B")

        // Second check: if superseded request matched an ALREADY-OPEN document, do NOT close it!
        let docAlreadyOpen = NSDocument()
        var finishOpenAlready: ((NSDocument?, Bool, Error?) -> Void)?
        RecentDocumentCommands.openURL(
            urlA,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in finishOpenAlready = cb },
            presentDocument: { doc, _ in presented.append(doc) },
            closeSupersededDocument: { doc in closed.append(doc) }
        )
        _ = sequencer.nextActivationSequence() // Supersede immediately.
        finishOpenAlready?(docAlreadyOpen, true, nil)
        _ = waitUntil(timeout: 0.15) { false }
        XCTAssertFalse(closed.contains(where: { $0 === docAlreadyOpen }),
                       "Superseded open must NEVER close a document that was already open")
    }

    // MARK: - H-F14 (P2): Spill locks enforce monotonic deadlines independent of wall-clock shifts

    @MainActor
    func testH59_14_SpillLocksUseMonotonicClockDeadlines() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let spillDir = rootDir.appendingPathComponent("h14-lock", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)

        // Hold `.failed-saves-index.lock` exclusively via open(O_EXLOCK).
        let lockPath = spillDir.appendingPathComponent(".failed-saves-index.lock").path
        let heldFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK, 0o600)
        XCTAssertGreaterThanOrEqual(heldFD, 0)
        defer { if heldFD >= 0 { Darwin.close(heldFD) } }

        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir
        GeneralFeedbackDraftStore.failedSaveLockTimeoutForTesting = 0.08
        var monoClock: TimeInterval = 500.0
        let clockLock = NSLock()
        GeneralFeedbackDraftStore.failedSaveLockMonotonicClockForTesting = {
            clockLock.lock()
            defer { clockLock.unlock() }
            monoClock += 0.03
            return monoClock
        }

        let store = GeneralFeedbackDraftStore()
        let done = expectation(description: "monotonic lock timeout fires cleanly")
        store.reconcilePersistedFailedSavesOnLaunch { done.fulfill() }
        wait(for: [done], timeout: 2.0)
        XCTAssertEqual(store.failedSaveInventoryFailure?.kind, .lockTimeout)

        // Also verify FeedbackMaterialWindow's `.spill.lock` honors monotonic clock deadlines!
        let matDir = rootDir.appendingPathComponent("h14-mat-lock", isDirectory: true)
        try FileManager.default.createDirectory(at: matDir, withIntermediateDirectories: true)
        let matLockPath = matDir.appendingPathComponent(".spill.lock").path
        let matFD = Darwin.open(matLockPath, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK, 0o600)
        XCTAssertGreaterThanOrEqual(matFD, 0)
        defer { if matFD >= 0 { Darwin.close(matFD) } }

        FeedbackMaterialWindow.spillLockTimeoutForTesting = 0.08
        var matClock: TimeInterval = 700.0
        FeedbackMaterialWindow.spillLockMonotonicClockForTesting = {
            clockLock.lock()
            defer { clockLock.unlock() }
            matClock += 0.03
            return matClock
        }
        let matDone = expectation(description: "material spill monotonic lock timeout fires cleanly")
        var matHadError = false
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsWithResultAsync(in: matDir) { err in
            matHadError = err
            matDone.fulfill()
        }
        wait(for: [matDone], timeout: 2.0)
        XCTAssertTrue(matHadError, "Contended `.spill.lock` must time out via monotonic clock")
    }

    // MARK: - H-F15 (P3): Pre-bootstrap AppleLanguages diagnostic preserves pre-write value and unknown on timeout

    func testH59_15_PreBootstrapApplicationLanguagesPreservesPreWriteValueAndUnknownOnTimeout() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let plistURL = rootDir.appendingPathComponent("h15-shared.plist")
        try (["uiLanguage": "fr"] as NSDictionary).write(to: plistURL)

        // Case 1: Persisted "de" + authoritative shared "fr" -> pre-bootstrap records "de" BEFORE bootstrap writes "fr"!
        let defaults1 = try makeIsolatedDefaults("h15-1")
        defaults1.set(["de"], forKey: "AppleLanguages")
        LocalizationManager.resetForTesting(defaults: defaults1)
        LocalizationManager.appleLanguagesReaderForTesting = { _ in ["de"] }
        let pref1 = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: plistURL),
            localStore: defaults1,
            migrateFromAppGroup: false,
            deferLocalStoreIO: false
        )
        let resolved1 = LocalizationManager.resolveColdLaunchBootstrapLanguage(preference: pref1, defaults: defaults1, timeout: 0.5)
        let preBootstrap1 = LocalizationManager.preBootstrapApplicationLanguagesDiagnosticValue(defaults: defaults1)
        LocalizationManager.bootstrap(initialPreference: resolved1, preservePersistedOverride: false)
        XCTAssertEqual(resolved1, "fr")
        XCTAssertEqual(preBootstrap1, "de", "H-F15: Pre-bootstrap diagnostic must record original 'de' before bootstrap writes 'fr'")

        // Case 2: Slow reader times out -> pre-bootstrap stays "unknown" instead of copying post-bootstrap "fr"!
        let defaults2 = try makeIsolatedDefaults("h15-2")
        LocalizationManager.resetForTesting(defaults: defaults2)
        let slowRelease = DispatchSemaphore(value: 0)
        defer { slowRelease.signal() }
        LocalizationManager.appleLanguagesReaderForTesting = { _ in
            _ = slowRelease.wait(timeout: .now() + 2.0)
            return ["de"]
        }
        let pref2 = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: plistURL),
            localStore: defaults2,
            migrateFromAppGroup: false,
            deferLocalStoreIO: false
        )
        _ = LocalizationManager.resolveColdLaunchBootstrapLanguage(preference: pref2, defaults: defaults2, timeout: 0.05)
        let preBootstrap2 = LocalizationManager.preBootstrapApplicationLanguagesDiagnosticValue(defaults: defaults2)
        XCTAssertEqual(preBootstrap2, "unknown", "H-F15: Timed-out pre-bootstrap read must record 'unknown'")
        slowRelease.signal()
    }
}
