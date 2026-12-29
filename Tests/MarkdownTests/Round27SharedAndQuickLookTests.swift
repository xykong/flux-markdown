import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R27MockDocumentOpener: DocumentOpening {
    private(set) var openedURLs: [URL] = []
    private(set) var openPanelCount = 0

    func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
        openedURLs.append(url)
        completionHandler(nil, false, nil)
    }

    func openDocument(_ sender: Any?) {
        openPanelCount += 1
    }
}

private final class R27LifetimeSentinel {}

private final class R27GitHubProtocol: URLProtocol {
    private static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let cb: ((URLRequest) -> (Int, Data))?
        Self.lock.lock()
        cb = Self.handler
        Self.lock.unlock()
        let (status, data) = cb?(request) ?? (200, Data("[]".utf8))
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.github.com")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class R27AttachmentProtocol: URLProtocol {
    private static let lock = NSLock()
    static var uploadPostCount = 0
    static var handler: ((URLRequest) -> (Int, Data))?

    static func reset() {
        lock.lock()
        uploadPostCount = 0
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let cb: ((URLRequest) -> (Int, Data))?
        Self.lock.lock()
        if request.httpMethod?.uppercased() == "POST" {
            Self.uploadPostCount += 1
        }
        cb = Self.handler
        Self.lock.unlock()
        let (status, data) = cb?(request) ?? (404, Data("{}".utf8))
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://t.xykong.cc")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round27SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r27-shared")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        SafePasteboard.writerOverride = nil
        R27GitHubProtocol.handler = nil
        R27AttachmentProtocol.reset()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.defaultMetadataInspectionTimeoutForTesting = nil
        SafePasteboard.writerOverride = nil
        R27GitHubProtocol.handler = nil
        R27AttachmentProtocol.reset()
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

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.tests.r27.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeIsolatedPreviewController(
        store: SharedPreferenceStore? = nil,
        defaults: UserDefaults? = nil
    ) -> PreviewViewController {
        let d = defaults ?? makeIsolatedDefaults()
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let s = store ?? SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        let prefs = AppearancePreference(sharedStore: s, localStore: d, migrateFromAppGroup: false, reportSaveFailures: false)
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.physicalReloadTracker = PreviewViewController.PhysicalReloadSlotTracker()
        vc.physicalPrepareTracker = PreviewViewController.PhysicalReloadSlotTracker()
        return vc
    }

    private func waitUntil(timeout: TimeInterval = 3.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 3.0, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: - Q27-01 (P1): Diagram export refuses unconfirmed competing file created after Save; allows revision-confirmed replacement

    @MainActor
    func testQ27_01_DiagramExportProtectsFileCreatedAfterSaveAndAllowsConfirmedReplacement() throws {
        let queue = DestinationPublicationQueue()
        let dest = isolation.rootDirectory.appendingPathComponent("q27-01-diagram.svg")

        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        queue.destinationExpectationProviderForTesting = { url in
            probeEntered.signal()
            _ = releaseProbe.wait(timeout: .now() + 3.0)
            return DestinationExpectation.capture(at: url)
        }

        // 1. Reserve a ticket for a missing path; pause expectation capture, create a competing
        // sentinel file, then resume. Without revision-bound consent its bytes MUST survive.
        let bridge = DiagramExportBridge(
            pasteboard: NSPasteboard(name: NSPasteboard.Name("com.flux.r27.q27-01.\(UUID().uuidString)"))
        )
        bridge.publicationQueue = queue
        bridge.saveDestinationProviderForTesting = { _ in dest }
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let webView = WKWebView(frame: hostView.bounds)
        let gen = UUID().uuidString
        var statuses: [String] = []
        bridge.replyObserver = { _, _, st in statuses.append(st) }

        let req = try XCTUnwrap(DiagramExportRequest.decode([
            "id": "1",
            "action": "svg",
            "svg": "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"24\"><rect width=\"24\" height=\"24\"/></svg>",
            "generation": gen
        ], generation: gen))

        bridge.handleRequest(req, webView: webView, generation: gen, fileURL: nil, quickLook: false, noticeHostView: hostView, isCurrent: { true }, reload: {})
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 2.0), .success)

        // Competing writer creates the file AFTER Save panel returned OK and BEFORE first lstat.
        let sentinel = Data("COMPETING_WRITER_SENTINEL_BYTES".utf8)
        try sentinel.write(to: dest)
        releaseProbe.signal()

        XCTAssertTrue(waitUntil { statuses.last == "failed" })
        XCTAssertEqual(try Data(contentsOf: dest), sentinel, "Q27-01: Competing file created after Save must survive without consent")

        // 2. Direct queue check: reserveTicket without confirmedExistingRevision downgrades to .unconfirmedExisting
        // and refuses PrivateFileWriter replacement.
        queue.destinationExpectationProviderForTesting = nil
        let directTicket = queue.reserveTicket(for: dest)
        let directExp = expectation(description: "direct unconfirmed refusal")
        var directObserved: DestinationExpectation?
        var directErr: Error?
        queue.enqueueConfirmedWriteWithExpectation(ticket: directTicket, to: dest) { _, exp, selfPub, done in
            directObserved = exp
            do {
                _ = try PrivateFileWriter.writeAtomicWithExpectation(Data("OVERWRITE".utf8), to: dest, expectation: exp, selfPublishedRevision: selfPub)
                done(.succeeded, nil)
            } catch {
                directErr = error
                done(.failed, nil)
            }
            directExp.fulfill()
        }
        wait(for: [directExp], timeout: 3.0)
        if case .unconfirmedExisting = directObserved {
            // expected
        } else {
            XCTFail("Expected .unconfirmedExisting, got \(String(describing: directObserved))")
        }
        XCTAssertEqual(directErr as? DestinationPublicationError, .destinationChanged)
        XCTAssertEqual(try Data(contentsOf: dest), sentinel)

        // 3. Revision-bound consent for the exact observed existing file DOES allow saving.
        let expectedRev = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: dest))
        var confirmedObservedRev: BoundedFileReader.FileRevisionSnapshot?
        bridge.replacementConfirmationProviderForTesting = { url, rev in
            XCTAssertEqual(url, dest)
            confirmedObservedRev = rev
            return rev == expectedRev
        }
        statuses.removeAll()
        let req2 = try XCTUnwrap(DiagramExportRequest.decode([
            "id": "2",
            "action": "svg",
            "svg": "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"30\" height=\"30\"><circle cx=\"15\" cy=\"15\" r=\"10\"/></svg>",
            "generation": gen
        ], generation: gen))
        bridge.handleRequest(req2, webView: webView, generation: gen, fileURL: nil, quickLook: false, noticeHostView: hostView, isCurrent: { true }, reload: {})
        XCTAssertTrue(waitUntil { statuses.last == "saved" })
        XCTAssertEqual(confirmedObservedRev, expectedRev)
        let savedText = try String(contentsOf: dest, encoding: .utf8)
        XCTAssertTrue(savedText.contains("<circle"), "Confirmed unchanged target must save the diagram")
    }

    // MARK: - Q27-02 (P2): Selection-deferred revision must survive mode toggle and commit on next poll

    @MainActor
    func testQ27_02_SelectionDeferredRevisionRestoresBaselineAndCommitsAfterModeToggle() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("q27-02.md")
        try "# Revision A\n".write(to: docURL, atomically: true, encoding: .utf8)
        let revA = try PreviewFileReader.revision(at: docURL)

        let vc = makeIsolatedPreviewController()
        vc.loadView()
        vc.setPreviewModeForTesting(.expanded)
        vc.renderTimeoutIntervalForTesting = 0.06
        vc.selectionProbeTimeoutForTesting = 0.05
        vc.maxSelectionDeferralCyclesForTesting = 1

        var currentDiskContent = "# Revision A\n"
        var currentDiskRev = revA
        var pollReadCount = 0
        vc.reloadFileReaderForTesting = { _, _, onlyIfChanged, previousRevision, _, _, _, _ in
            pollReadCount += 1
            if onlyIfChanged, previousRevision == currentDiskRev {
                return nil
            }
            return PreviewFileReader.Snapshot(
                content: currentDiskContent,
                isTruncated: false,
                revision: currentDiskRev
            )
        }

        var holdDeferredSource = false
        var selectionActive = true
        var lastSubmittedPreviewJS = ""
        vc.evalScriptRunnerForTesting = { script, completion in
            if script.contains("quickLookFollowStatus") {
                completion(["selected": selectionActive, "copying": false], nil)
            } else if script.contains("cancelPendingRender") {
                completion(["cancelled": true, "committed": false], nil)
            } else if script.contains("window.renderSource") {
                if holdDeferredSource {
                    return // hold until selection deferral deadline cancels it
                }
                completion(["ok": true, "status": "completed"], nil)
            } else {
                completion(nil, nil)
            }
        }
        vc.asyncScriptRunnerForTesting = { script, completion in
            if script.contains("window.renderSource") {
                if holdDeferredSource {
                    return // hold until deadline cancels it
                }
                completion(.success(["ok": true, "status": "completed"]))
            } else if script.contains("window.renderMarkdown") {
                lastSubmittedPreviewJS = script
                completion(.success(["status": ["status": "completed"]]))
            } else {
                completion(.success(["status": ["status": "completed"]]))
            }
        }

        let prepExp = expectation(description: "prepare rev A")
        vc.preparePreviewOfFile(at: docURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)
        vc.setWebViewLoadedForTesting(true)

        // Commit Revision A in Source View (Follow is OFF).
        vc.toggleViewModeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })
        XCTAssertEqual(vc.previewRevisionForTesting, revA)
        XCTAssertFalse(vc.isFollowEnabledForTesting)

        // Write Revision B on disk with a distinct revision.
        try "# Revision B (newer)\n".write(to: docURL, atomically: true, encoding: .utf8)
        let revB = try PreviewFileReader.revision(at: docURL)
        XCTAssertNotEqual(revA, revB)
        currentDiskContent = "# Revision B (newer)\n"
        currentDiskRev = revB
        holdDeferredSource = true
        selectionActive = true

        // Poll picks up B, holds render while text is selected until deadline settles selection-deferred.
        var deferredOutcome: QuickLookReloadOutcome?
        vc.triggerPollUnchangedCheckForTesting { deferredOutcome = $0 }
        XCTAssertTrue(waitUntil(timeout: 3.0) { deferredOutcome == .cancelled })
        XCTAssertEqual(vc.previewRevisionForTesting, revA, "Q27-02: Cancelled update must restore previewRevision to A even with Follow off")
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "selection-deferred" },
                      "selection-deferred notice must be mounted")

        // Clear selection and switch Source -> Preview: A renders, notice MUST NOT disappear while A remains!
        selectionActive = false
        holdDeferredSource = false
        vc.toggleViewModeForTesting()
        XCTAssertTrue(waitUntil { lastSubmittedPreviewJS.contains("Revision A") })
        XCTAssertTrue(vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "selection-deferred" },
                      "Q27-02: Mode toggle re-rendering retained Revision A must NOT silently dismiss selection-deferred notice")

        // Next ordinary poll WITHOUT changing B on disk MUST detect revA != revB, render B, and clear the notice!
        var pollOutcome: QuickLookReloadOutcome?
        vc.triggerPollUnchangedCheckForTesting { pollOutcome = $0 }
        XCTAssertTrue(waitUntil { pollOutcome == .succeeded })
        XCTAssertTrue(lastSubmittedPreviewJS.contains("Revision B (newer)"), "Q27-02: Next poll must commit Revision B")
        XCTAssertEqual(vc.previewRevisionForTesting, revB)
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "selection-deferred" },
                       "Q27-02: Committing Revision B must clear the selection-deferred notice")
        XCTAssertGreaterThanOrEqual(pollReadCount, 2)
    }

    // MARK: - Q27-03 (P2): Stop Following cancels an uncommitted automatic tail render and blocks late commits

    @MainActor
    func testQ27_03_StopFollowingRetiresSubmittedAutomaticTailRender() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("q27-03-large.md")
        func makeSparseRevision(name: String, size: UInt64) throws -> PreviewFileRevision {
            let u = isolation.rootDirectory.appendingPathComponent(name)
            FileManager.default.createFile(atPath: u.path, contents: Data())
            let fh = try FileHandle(forWritingTo: u)
            try fh.truncate(atOffset: size)
            try fh.close()
            return try PreviewFileReader.revision(at: u)
        }
        try "# Head preview\n".write(to: docURL, atomically: true, encoding: .utf8)
        let headRev = try makeSparseRevision(name: "q27-03-rev-head.md", size: 3_000_000)
        let tailRev1 = try makeSparseRevision(name: "q27-03-rev-tail1.md", size: 3_000_100)
        let tailRev2 = try makeSparseRevision(name: "q27-03-rev-tail2.md", size: 3_000_200)

        let vc = makeIsolatedPreviewController()
        vc.loadView()
        vc.setPreviewModeForTesting(.expanded)
        vc.prepareFileReaderWithPolicyForTesting = { _, _, _, _ in
            PreviewFileReader.Snapshot(content: "# Head preview\n", isTruncated: true, revision: headRev)
        }

        let headReadGate = DispatchSemaphore(value: 0)
        var shouldFailReplacementHeadRead = true
        var activeTailSnapshot = PreviewFileReader.Snapshot(
            content: "tail-one\n",
            isTruncated: false,
            revision: tailRev1,
            startByte: 1_000_000,
            startLine: 500
        )
        vc.reloadFileReaderForTesting = { _, _, onlyIfChanged, prevRev, _, following, _, _ in
            if following {
                if onlyIfChanged && prevRev == activeTailSnapshot.revision { return nil }
                return activeTailSnapshot
            }
            _ = headReadGate.wait(timeout: .now() + 3.0)
            if shouldFailReplacementHeadRead {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return PreviewFileReader.Snapshot(content: "# Head restored\n", isTruncated: true, revision: headRev)
        }

        var cancelledRenderGens: [String] = []
        vc.evalScriptRunnerForTesting = { script, completion in
            if script.contains("cancelPendingRender(") {
                cancelledRenderGens.append(script)
            }
            completion(nil, nil)
        }

        var heldAutoTailCompletion: ((Result<Any, Error>) -> Void)?
        var heldAutoTailGeneration: String?
        var holdNextTailRender = false
        var committedHeadRenderCount = 0
        vc.asyncScriptRunnerForTesting = { script, completion in
            if holdNextTailRender {
                holdNextTailRender = false
                heldAutoTailGeneration = vc.stagedFeedbackGenerationForTesting
                heldAutoTailCompletion = completion
                return
            }
            if script.contains("# Head restored") {
                committedHeadRenderCount += 1
            }
            completion(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare large doc")
        vc.preparePreviewOfFile(at: docURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)
        vc.setWebViewLoadedForTesting(true)
        vc.renderCurrentModeForTesting()
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Start Follow and commit tail-one.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { vc.displayedWindowStartByteForTesting == 1_000_000 && vc.pendingMarkdownForTesting == "tail-one\n" })
        let committedCopyGenBeforeStop = vc.currentCopyGenerationForTesting

        // Trigger automatic Follow poll for tail-two (moved startByte so full tail render submits),
        // and hold JS before DOM commit.
        activeTailSnapshot = PreviewFileReader.Snapshot(
            content: "tail-two-unwanted\n",
            isTruncated: false,
            revision: tailRev2,
            startByte: 1_000_050,
            startLine: 505
        )
        holdNextTailRender = true
        var autoTailOutcome: QuickLookReloadOutcome?
        vc.triggerPollUnchangedCheckForTesting { autoTailOutcome = $0 }
        XCTAssertTrue(waitUntil { heldAutoTailCompletion != nil })
        let staleAutoGen = try XCTUnwrap(heldAutoTailGeneration)

        // User chooses Stop Following while tail-two is uncommitted and head read is held.
        vc.userStopsFollowingForTesting()
        XCTAssertFalse(vc.isFollowEnabledForTesting)
        XCTAssertEqual(autoTailOutcome, .cancelled, "Q27-03: Stopping Follow must immediately cancel uncommitted automatic tail render")
        XCTAssertTrue(cancelledRenderGens.contains { $0.contains(staleAutoGen) }, "Q27-03: Stop Following must cancel deferred JS render")

        // Release stale domCommitted AND stale JS completion BEFORE failing head read.
        vc.simulateDOMCommittedForTesting(generation: staleAutoGen)
        heldAutoTailCompletion?(.success(["status": ["status": "completed"]]))
        headReadGate.signal()
        XCTAssertTrue(waitUntil { vc.currentAllNoticesForTesting().contains { $0.failureKind == .reload } })

        // Visible text, copy generation, and displayed offsets must remain at tail-one!
        XCTAssertEqual(vc.pendingMarkdownForTesting, "tail-one\n")
        XCTAssertEqual(vc.displayedWindowStartByteForTesting, 1_000_000)
        XCTAssertEqual(vc.currentCopyGenerationForTesting, committedCopyGenBeforeStop)

        // Repeat with a succeeding head read: single head commit replaces displayed window.
        shouldFailReplacementHeadRead = false
        var manualHeadOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { manualHeadOutcome = $0 }
        headReadGate.signal()
        XCTAssertTrue(waitUntil { manualHeadOutcome == .succeeded })
        XCTAssertEqual(committedHeadRenderCount, 1)
        XCTAssertEqual(vc.displayedWindowStartByteForTesting, 0)
        XCTAssertEqual(vc.pendingMarkdownForTesting, "# Head restored\n")
    }

    // MARK: - Q27-04 (P2): Incomplete trailing UTF-8 scalar after blank line never blanks Follow preview

    func testQ27_04_IncompleteTrailingUTF8AfterBlankLineKeepsPrecedingLineVisible() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q27-04-utf8-bom.md")
        var bytes = Data([0xEF, 0xBB, 0xBF])
        bytes.append(Data(repeating: 0x61, count: 120)) // long line spanning cut
        bytes.append(Data("\nkept line\n\n".utf8))
        bytes.append(Data([0xE2])) // first byte of UTF-8 Euro sign (E2 82 AC)
        try bytes.write(to: fileURL)

        let snap1 = try PreviewFileReader.readTail(fileURL, window: 64)
        XCTAssertEqual(snap1.content, "kept line\n\n", "Q27-04: Must retain preceding complete line instead of blanking Follow preview")
        XCTAssertTrue(snap1.hasIncompleteTrailingSequence)
        XCTAssertEqual(snap1.trimmedTrailingBytes, 1)
        XCTAssertEqual(snap1.displayedEndByte, UInt64(bytes.count - 1))
        XCTAssertEqual(snap1.startByte, UInt64(3 + 120 + 1))

        // Append remaining 2 bytes of € (0x82, 0xAC) -> single Euro sign appears cleanly.
        bytes.append(Data([0x82, 0xAC]))
        try bytes.write(to: fileURL)
        let snap2 = try PreviewFileReader.readTail(fileURL, window: 64, previous: snap1)
        XCTAssertEqual(snap2.content, "€")
        XCTAssertFalse(snap2.hasIncompleteTrailingSequence)
        XCTAssertEqual(snap2.trimmedTrailingBytes, 0)
        XCTAssertEqual(snap2.displayedEndByte, UInt64(bytes.count))
    }

    // MARK: - Q27-05 (P2): Overlapping preference refreshes never lose newer settings update

    func testQ27_05_OverlappingPreferenceRefreshDeliversNewFontSizeToSecondCaller() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q27-05-prefs.plist")
        let initialData = try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": 16.0],
            format: .xml,
            options: 0
        )
        try initialData.write(to: plistURL, options: .atomic)

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        XCTAssertEqual(store.cachedSnapshot()["baseFontSize"] as? Double, 16.0)

        let passABarrierEntered = DispatchSemaphore(value: 0)
        let releasePassA = DispatchSemaphore(value: 0)
        let hookLock = NSLock()
        var pauseFirstPass = true
        store.afterFinalFingerprintBeforeCommitForTesting = {
            hookLock.lock()
            let shouldPause = pauseFirstPass
            pauseFirstPass = false
            hookLock.unlock()
            if shouldPause {
                passABarrierEntered.signal()
                _ = releasePassA.wait(timeout: .now() + 3.0)
            }
        }

        // Start refresh A; pause right after final fingerprint validation and BEFORE commit lock.
        var aCalls = 0
        var aFontSize: Double?
        store.refreshAsyncWithRevision(timeout: 2.0) { _, snap, _, timedOut in
            XCTAssertFalse(timedOut)
            aCalls += 1
            aFontSize = snap["baseFontSize"] as? Double
        }
        XCTAssertEqual(passABarrierEntered.wait(timeout: .now() + 2.0), .success)

        // Update stored font size to 22.0 and request refresh B while A is still completing!
        let updatedData = try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": 22.0],
            format: .xml,
            options: 0
        )
        try updatedData.write(to: plistURL, options: .atomic)

        var bCalls = 0
        var bChanged = false
        var bFontSize: Double?
        var bRev: UInt64 = 0
        let initialRev = store.cachedSnapshotWithRevision().revision
        store.refreshAsyncWithRevision(timeout: 2.0) { changed, snap, rev, timedOut in
            XCTAssertFalse(timedOut)
            bCalls += 1
            bChanged = changed
            bFontSize = snap["baseFontSize"] as? Double
            bRev = rev
        }

        // Release pass A -> A settles with old 16.0; B MUST wait for pass B and receive 22.0 ONCE!
        releasePassA.signal()
        XCTAssertTrue(waitUntil { aCalls == 1 && bCalls == 1 })
        XCTAssertEqual(aFontSize, 16.0)
        XCTAssertEqual(bFontSize, 22.0, "Q27-05: Overlapping refresh B must receive updated font size 22.0")
        XCTAssertTrue(bChanged, "Q27-05: Refresh B must report changed=true so AppearancePreference notifies preview")
        XCTAssertGreaterThan(bRev, initialRev)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(bCalls, 1, "Refresh B must settle exactly once")
    }

    // MARK: - Q27-06 (P2): Literal backticks inside an HTML block do not hide a valid local image

    func testQ27_06_HTMLBlockWithLiteralBackticksPreservesLocalImageWhileFenceExcludesIt() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q27-06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("doc.md")
        let pngURL = dir.appendingPathComponent("plot.png")
        // Minimal valid 1x1 PNG bytes
        let tinyPNG = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82
        ])
        try tinyPNG.write(to: pngURL)

        let htmlBlock = "<div><code>`</code><img src=\"plot.png\"><code>`</code></div>\n"
        try htmlBlock.write(to: mdURL, atomically: true, encoding: .utf8)

        let scan = MarkdownImageDataCollector.scanImagePathMatchesForTesting(in: htmlBlock)
        XCTAssertEqual(scan.matches.map(\.path), ["plot.png"], "Q27-06: Literal backticks inside HTML block must not mask <img>")

        let analysis = MarkdownImageDataCollector.analyze(from: mdURL, content: htmlBlock)
        XCTAssertEqual(analysis.authorizedResources.count, 1)
        XCTAssertEqual(analysis.inlinePayload.assets.count, 1)

        // Control: inside a fenced Markdown code block, 0 images are extracted.
        let fenced = "```html\n\(htmlBlock)```\n"
        let fencedScan = MarkdownImageDataCollector.scanImagePathMatchesForTesting(in: fenced)
        XCTAssertTrue(fencedScan.matches.isEmpty, "Fenced code block must yield 0 image resources")

        // Control: HTML comment inside the HTML block is still excluded while real sibling image survives.
        let commented = "<div><!-- <img src=\"hidden.png\"> --><code>`</code><img src=\"plot.png\"><code>`</code></div>\n"
        let commentedScan = MarkdownImageDataCollector.scanImagePathMatchesForTesting(in: commented)
        XCTAssertEqual(commentedScan.matches.map(\.path), ["plot.png"])
    }

    // MARK: - Q27-07 (P2): Stale automatic discovery cannot undo an explicit unlink; explicit relink works

    @MainActor
    func testQ27_07_StaleAutomaticDiscoveryDoesNotUndoExplicitUnlink() async throws {
        let stateFile = isolation.rootDirectory.appendingPathComponent("q27-07-followup.json")
        let incident = ErrorIncident(kind: .renderer, source: .app)

        // Persist initial unlinked report on disk.
        var initial = FeedbackFollowUpState()
        initial.register(incident: incident.id, date: incident.date)
        try initial.save(to: stateFile)

        let defaultsA = makeIsolatedDefaults()
        defaultsA.set(true, forKey: "feedback.followReplies")
        let defaultsB = makeIsolatedDefaults()
        defaultsB.set(true, forKey: "feedback.followReplies")

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R27GitHubProtocol.self]

        let issueJSON: [[String: Any]] = [[
            "number": 42,
            "title": "Bug report",
            "html_url": "https://github.com/xykong/flux-markdown/issues/42",
            "body": "Incident: \(incident.id.uuidString)",
            "created_at": "2026-12-20T00:00:00Z",
            "updated_at": "2026-12-20T00:00:00Z"
        ]]
        let issueSingleJSON = issueJSON[0]
        R27GitHubProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/issues/42") {
                return (200, try! JSONSerialization.data(withJSONObject: issueSingleJSON))
            }
            if path.contains("/comments") {
                return (200, Data("[]".utf8))
            }
            return (200, try! JSONSerialization.data(withJSONObject: issueJSON))
        }

        // Load BOTH sessions from the same unlinked baseline.
        let sessionA = FeedbackFollowUpController(
            file: stateFile,
            session: URLSession(configuration: config),
            defaults: defaultsA,
            attachmentJobsProvider: { [] }
        )
        let sessionB = FeedbackFollowUpController(
            file: stateFile,
            session: URLSession(configuration: config),
            defaults: defaultsB,
            attachmentJobsProvider: { [] }
        )

        // Session A manually links issue #42, then explicitly unlinks it (persisting exclusion 42).
        sessionA.link("https://github.com/xykong/flux-markdown/issues/42", incident: incident.id)
        let linkedA = await waitUntilAsync { sessionA.state.reports.first(where: { $0.incident == incident.id })?.issue?.number == 42 }
        XCTAssertTrue(linkedA)
        await sessionA.waitForPersistenceForTesting()

        sessionA.confirmUnlinkIssueForTesting = { _, _ in true }
        sessionA.unlinkIssue(for: incident.id, expectedIssueNumber: 42)
        await sessionA.waitForPersistenceForTesting()

        let afterUnlink = try FeedbackFollowUpState.load(from: stateFile)
        XCTAssertNil(afterUnlink.reports.first(where: { $0.incident == incident.id })?.issue)
        XCTAssertEqual(afterUnlink.reports.first(where: { $0.incident == incident.id })?.effectiveExcludedIssueNumbers, [42])

        // Session B (still holding the earlier unlinked baseline) runs automatic discovery and saves.
        sessionB.refresh(force: true)
        let refreshedB = await waitUntilAsync { !sessionB.isRefreshingForTesting }
        XCTAssertTrue(refreshedB)
        await sessionB.waitForPersistenceForTesting()

        let afterStaleDiscovery = try FeedbackFollowUpState.load(from: stateFile)
        let reportAfterB = try XCTUnwrap(afterStaleDiscovery.reports.first(where: { $0.incident == incident.id }))
        XCTAssertNil(reportAfterB.issue, "Q27-07: Stale automatic discovery must NOT re-link explicitly unlinked issue #42")
        XCTAssertTrue(reportAfterB.effectiveExcludedIssueNumbers.contains(42), "Exclusion #42 must survive automatic discovery merge")

        // Explicit authorized relink from Session B MUST still succeed and clear exclusion 42!
        sessionB.link("https://github.com/xykong/flux-markdown/issues/42", incident: incident.id)
        let relinkedB = await waitUntilAsync { sessionB.state.reports.first(where: { $0.incident == incident.id })?.issue?.number == 42 }
        XCTAssertTrue(relinkedB)
        await sessionB.waitForPersistenceForTesting()
        let afterManualRelink = try FeedbackFollowUpState.load(from: stateFile)
        let relinkedReport = try XCTUnwrap(afterManualRelink.reports.first(where: { $0.incident == incident.id }))
        XCTAssertEqual(relinkedReport.issue?.number, 42)
        XCTAssertFalse(relinkedReport.effectiveExcludedIssueNumbers.contains(42))
    }

    // MARK: - Q27-08 (P2): Oversized notes fail cleanly pre-upload instead of overflowing receipt storage

    func testQ27_08_MetadataBudgetReservesReceiptHeadroomAndRefusesBeforeUpload() async throws {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let zipURL = isolation.rootDirectory.appendingPathComponent("q27-08.zip")
        let zipBytes = Data("PK\u{03}\u{04}dummy-zip-payload".utf8)
        try zipBytes.write(to: zipURL)
        let zipSHA = FeedbackAttachmentClient.digest(zipBytes)

        // Size ASCII notes so an unbudgeted job.json would leave ~100 bytes free inside 256 KiB.
        let probeDraft = IncidentDraft(incident)
        probeDraft.includeDiagnostics = false
        probeDraft.includeDocument = true
        probeDraft.materialContext = FeedbackMaterialContext.captured(document: "# Sample\n", url: nil, first: nil, last: nil)
        probeDraft.notes = ""
        let baselineJob = try FeedbackAttachmentJob.prepare(probeDraft, zip: zipURL, expectedZipSHA256: zipSHA)
        let baselineSize = try JSONEncoder().encode(baselineJob).count
        try FileManager.default.removeItem(at: baselineJob.folder)

        let tightNotesCount = max(1000, FeedbackAttachmentJob.maxMetadataBytes - baselineSize - 100)
        let tightDraft = IncidentDraft(incident)
        tightDraft.includeDiagnostics = false
        tightDraft.includeDocument = true
        tightDraft.materialContext = FeedbackMaterialContext.captured(document: "# Sample\n", url: nil, first: nil, last: nil)
        tightDraft.notes = String(repeating: "a", count: tightNotesCount)

        // 1. Preflight prepare MUST reject with .tooLarge BEFORE creating any uploadable job!
        XCTAssertThrowsError(try FeedbackAttachmentJob.prepare(tightDraft, zip: zipURL, expectedZipSHA256: zipSHA)) { err in
            XCTAssertEqual(err as? FeedbackAttachmentError, .tooLarge)
        }
        XCTAssertNil(try FeedbackAttachmentJob.loadIfPresent(incident.id))

        // 2. Even if a pre-existing legacy .staged job on disk is right near the 256 KiB cap,
        // upload() MUST refuse with .tooLarge BEFORE issuing any HTTP POST!
        let legacyJob = try FeedbackAttachmentJob.prepare(probeDraft, zip: zipURL, expectedZipSHA256: zipSHA)
        var bloated = legacyJob
        bloated.notes = String(repeating: "b", count: tightNotesCount)
        let bloatedData = try JSONEncoder().encode(bloated)
        XCTAssertLessThanOrEqual(bloatedData.count, FeedbackAttachmentJob.maxMetadataBytes)
        try PrivateFileWriter.writeAtomic(bloatedData, to: legacyJob.metadataFile)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R27AttachmentProtocol.self]
        let client = FeedbackAttachmentClient(configuration: config)
        do {
            _ = try await FeedbackAttachmentCoordinator.shared.upload(
                incident: incident.id,
                expectedKey: legacyJob.key,
                expectedSHA256: zipSHA,
                sharePublic: false,
                client: client
            )
            XCTFail("Upload must fail with .tooLarge before POSTing when receipt headroom is missing")
        } catch let err as FeedbackAttachmentError {
            XCTAssertEqual(err, .tooLarge)
        }
        XCTAssertEqual(R27AttachmentProtocol.uploadPostCount, 0, "Q27-08: Zero POST uploads must be sent when receipt cannot fit")
        try? FileManager.default.removeItem(at: legacyJob.folder)

        // 3. Control: notes within the post-upload receipt budget stage, upload, and persist their receipt cleanly.
        let safeDraft = IncidentDraft(incident)
        safeDraft.includeDiagnostics = false
        safeDraft.includeDocument = true
        safeDraft.materialContext = FeedbackMaterialContext.captured(document: "# Sample\n", url: nil, first: nil, last: nil)
        safeDraft.notes = String(repeating: "c", count: max(1000, FeedbackAttachmentJob.maxMetadataBytes - baselineSize - 4096))
        let safeJob = try FeedbackAttachmentJob.prepare(safeDraft, zip: zipURL, expectedZipSHA256: zipSHA)
        let receiptID = String(repeating: "a", count: 64)
        let deleteToken = String(repeating: "b", count: 64)
        R27AttachmentProtocol.reset()
        R27AttachmentProtocol.handler = { req in
            if req.httpMethod?.uppercased() == "GET" {
                return (404, Data("{}".utf8))
            }
            let payload: [String: Any] = [
                "id": receiptID,
                "size": zipBytes.count,
                "sha256": zipSHA,
                "delete_token": deleteToken,
                "expires_at": Int(Date().timeIntervalSince1970) + 86400,
                "visibility": "private",
                "schema_version": 2
            ]
            return (200, try! JSONSerialization.data(withJSONObject: payload))
        }
        let receipt = try await FeedbackAttachmentCoordinator.shared.upload(
            incident: incident.id,
            expectedKey: safeJob.key,
            expectedSHA256: zipSHA,
            sharePublic: false,
            client: client
        )
        XCTAssertEqual(receipt.id, receiptID)
        let reloaded = try FeedbackAttachmentJob.load(incident.id)
        XCTAssertEqual(reloaded.receipt?.id, receiptID)
        XCTAssertEqual(reloaded.effectiveUploadState, .uploaded)
        try? FileManager.default.removeItem(at: safeJob.folder)
    }

    // MARK: - Q27-09 (P2): Retrying stalled file checks coalesces physical probes and releases capacity on return

    @MainActor
    func testQ27_09_StalledSizeAndAvailabilityChecksCoalescePhysicalProbes() throws {
        // Part A: PreviewViewController.launchReadingDocumentAfterLimitCheck
        let docURL = isolation.rootDirectory.appendingPathComponent("q27-09-stalled.md")
        try "# Stalled\n".write(to: docURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        vc.loadView()
        vc.fileReadTimeoutIntervalForTesting = 0.08
        vc.maxPhysicalReadingLimitProbesForTesting = 1

        let probeCountLock = NSLock()
        var readingProbeCalls = 0
        let readingProbeEntered = DispatchSemaphore(value: 0)
        let releaseReadingProbe = DispatchSemaphore(value: 0)
        vc.readingLimitRecheckForTesting = { _ in
            probeCountLock.lock()
            readingProbeCalls += 1
            probeCountLock.unlock()
            readingProbeEntered.signal()
            _ = releaseReadingProbe.wait(timeout: .now() + 3.0)
            return 1024
        }
        var openInAppCalls = 0
        vc.readingDocumentOutcomeOpener = { _, completion in
            openInAppCalls += 1
            completion(.confirmed)
        }
        vc.prepareFileReaderWithPolicyForTesting = { _, _, _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }

        let prepExp = expectation(description: "prepare failed size state")
        vc.preparePreviewOfFile(at: docURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)

        // Trigger "Open in FluxMarkdown" from the file-read failure notice -> starts 1 physical probe, times out.
        let fileReadNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.failureKind == .fileRead })
        fileReadNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(readingProbeEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil { vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "preflight-size" } })
        XCTAssertEqual(vc.activePhysicalReadingLimitProbeCountForTesting, 1)

        // Retry twice via "Try Again" while the first physical probe is still blocked -> MUST stay at 1 physical call!
        for _ in 0..<2 {
            let preflightNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.incidentForTesting.stage == "preflight-size" })
            preflightNotice.performPrimaryRecoveryForTesting()
            XCTAssertTrue(waitUntil {
                vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "preflight-size" && $0 !== preflightNotice }
            })
        }
        probeCountLock.lock()
        let observedReadingCalls = readingProbeCalls
        probeCountLock.unlock()
        XCTAssertEqual(observedReadingCalls, 1, "Q27-09: Retrying stalled Quick Look size check must coalesce onto existing physical probe")

        // Dismiss (switch away) before blocked probe finishes -> zero late host app launch, and slot releases on return!
        vc.viewWillDisappear()
        releaseReadingProbe.signal()
        XCTAssertTrue(waitUntil { vc.activePhysicalReadingLimitProbeCountForTesting == 0 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(openInAppCalls, 0, "Q27-09: Dismissed probe must never launch host app late")

        // Part B: UpdateRestorationManager.attemptRestoreUnavailableTarget
        let defaults = makeIsolatedDefaults()
        let mgr = UpdateRestorationManager(store: defaults)
        mgr.availabilityProbeTimeoutForTesting = 0.08
        mgr.maxPhysicalAvailabilityProbesForTesting = 1
        mgr.saveLastOpenedFile(url: docURL)
        mgr.markUpdatePending()

        var availCalls = 0
        let availEntered = DispatchSemaphore(value: 0)
        let releaseAvail = DispatchSemaphore(value: 0)
        mgr.availabilityProbeForTesting = { _ in
            probeCountLock.lock()
            availCalls += 1
            probeCountLock.unlock()
            availEntered.signal()
            _ = releaseAvail.wait(timeout: .now() + 3.0)
            return .available
        }

        var retryClosures: [() -> Void] = []
        var dismissClosure: (() -> Void)?
        mgr.unavailablePresenterForTesting = { _, _, retry, _, dismiss in
            retryClosures.append(retry)
            dismissClosure = dismiss
        }
        let opener = R27MockDocumentOpener()
        mgr.restoreLastOpenedFile(controller: opener, delay: 0.01)
        XCTAssertTrue(waitUntil {
            probeCountLock.lock()
            defer { probeCountLock.unlock() }
            return availCalls == 1
        })
        XCTAssertTrue(waitUntil { retryClosures.count == 1 })
        XCTAssertEqual(mgr.activePhysicalAvailabilityProbeCountForTesting, 1)

        // Trigger 2 consecutive retries while physical probe stays blocked -> STILL 1 physical probe!
        retryClosures.last?()
        XCTAssertTrue(waitUntil { retryClosures.count == 2 })
        retryClosures.last?()
        XCTAssertTrue(waitUntil { retryClosures.count == 3 })
        probeCountLock.lock()
        let observedAvailCalls = availCalls
        probeCountLock.unlock()
        XCTAssertEqual(observedAvailCalls, 1, "Q27-09: Retrying stalled restoration probe must coalesce onto existing physical probe")

        // Dismiss before physical probe completes -> zero late document open and capacity released on return!
        dismissClosure?()
        releaseAvail.signal()
        XCTAssertTrue(waitUntil { mgr.activePhysicalAvailabilityProbeCountForTesting == 0 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(opener.openedURLs.isEmpty, "Q27-09: Dismissed restoration probe must never open document late")
    }

    // MARK: - Q27-10 (P3): Timed-out tracking retries immediately release their XPC reply closures

    func testQ27_10_TimedOutTrackingRetriesReleaseReplyClosuresWhileWriteBlocked() throws {
        let launcher = DirectFeedbackIssueLauncher()
        launcher.markerWaitTimeoutForTesting = 0.05

        let incident = ErrorIncident(kind: .renderer, source: .quicklook)
        let reg = PendingDirectFeedbackRegistration(incidentID: incident.id, date: incident.date, createdAt: Date())
        let regData = try JSONEncoder().encode(reg)

        let writeEntered = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        let countLock = NSLock()
        var writeCount = 0
        let persistHook: (PendingDirectFeedbackRegistration) -> Bool = { _ in
            countLock.lock()
            writeCount += 1
            countLock.unlock()
            writeEntered.signal()
            _ = releaseWrite.wait(timeout: .now() + 3.0)
            return true
        }

        // First call starts the blocked write and times out.
        var firstReplies: [BrokerLaunchStatus] = []
        let firstDone = expectation(description: "first timed out")
        launcher.registerTrackingOnlyWithStatus(registrationData: regData, persistMarker: persistHook) { status in
            firstReplies.append(status)
            firstDone.fulfill()
        }
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2.0), .success)
        wait(for: [firstDone], timeout: 2.0)
        XCTAssertEqual(firstReplies, [.confirmedTrackingPending])

        // Send 3 sequential retries capturing weak lifetime sentinels while the write stays blocked!
        var weakSentinels: [() -> R27LifetimeSentinel?] = []
        var retryReplyCounts = [0, 0, 0]
        for idx in 0..<3 {
            let done = expectation(description: "retry \(idx) timed out")
            autoreleasepool {
                let sentinel = R27LifetimeSentinel()
                weakSentinels.append { [weak sentinel] in sentinel }
                launcher.registerTrackingOnlyWithStatus(registrationData: regData, persistMarker: persistHook) { status in
                    _ = sentinel // capture strongly inside reply closure
                    XCTAssertEqual(status, .confirmedTrackingPending)
                    countLock.lock()
                    retryReplyCounts[idx] += 1
                    countLock.unlock()
                    done.fulfill()
                }
            }
            wait(for: [done], timeout: 2.0)
        }

        // While the physical write is STILL blocked, waiter array must be empty AND sentinels released!
        XCTAssertEqual(launcher.inFlightWaiterCountForTesting, 0, "Q27-10: Timed-out waiters must be unregistered immediately")
        XCTAssertTrue(waitUntil(timeout: 1.0) { weakSentinels.allSatisfy { $0() == nil } },
                      "Q27-10: Reply closure sentinels must be deallocated after timeout while write stays blocked")

        // Release blocked write: verify exactly 1 physical write and ZERO duplicate replies!
        releaseWrite.signal()
        XCTAssertTrue(waitUntil { launcher.trackingState(for: incident.id) == .persisted })
        countLock.lock()
        let finalWrites = writeCount
        let finalReplyCounts = retryReplyCounts
        countLock.unlock()
        XCTAssertEqual(finalWrites, 1)
        XCTAssertEqual(finalReplyCounts, [1, 1, 1])
        XCTAssertEqual(firstReplies.count, 1)
    }

    // MARK: - Q27-11 (P3): Clean Source View reload retires previous image warning and blocks late failures

    @MainActor
    func testQ27_11_CleanSourceReloadRetiresImageWarningAndIgnoresLateGenerationFailure() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q27-11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docURL = dir.appendingPathComponent("q27-11.md")
        try "![missing](missing.png)\n".write(to: docURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        vc.loadView()
        vc.setPreviewModeForTesting(.expanded)
        vc.evalScriptRunnerForTesting = { _, completion in
            completion(["ok": true, "status": "completed"], nil)
        }
        vc.asyncScriptRunnerForTesting = { _, completion in
            completion(.success(["status": ["status": "completed"]]))
        }

        let prepExp = expectation(description: "prepare with missing image")
        vc.preparePreviewOfFile(at: docURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 3.0)
        vc.setWebViewLoadedForTesting(true)
        vc.renderCurrentModeForTesting()
        XCTAssertTrue(waitUntil { vc.activeImageResourceGenerationForTesting > 0 && vc.hasCommittedUsableRenderForTesting })
        let genA = vc.activeImageResourceGenerationForTesting

        // Mount an image read failure incident for generation A.
        vc.simulateImageReadFailureForTesting(generation: genA)
        XCTAssertTrue(waitUntil { vc.currentAllNoticesForTesting().contains { $0.failureKind == .images } })
        XCTAssertFalse(vc.isTruncationNoticeHiddenForTesting)

        // Switch to Source View, remove the image reference on disk, and reload cleanly in Source.
        vc.toggleViewModeForTesting()
        XCTAssertTrue(waitUntil { vc.activeImageResourceGenerationForTesting == 0 })
        try "# Clean text without images\n".write(to: docURL, atomically: true, encoding: .utf8)
        var reloadOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { reloadOutcome = $0 }
        XCTAssertTrue(waitUntil { reloadOutcome == .succeeded })

        // Image notice & warning label must be gone, AND a late failure for old genA must be ignored!
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains { $0.failureKind == .images },
                       "Q27-11: Clean Source commit must retire stale image notice")
        XCTAssertTrue(vc.isTruncationNoticeHiddenForTesting)
        vc.simulateImageReadFailureForTesting(generation: genA)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains { $0.failureKind == .images },
                       "Q27-11: Late image failure for retired generation A must not restore image warning in Source")
        XCTAssertTrue(vc.isTruncationNoticeHiddenForTesting)

        // Returning to Preview with a new missing image still reports a fresh image warning!
        try "![still-missing](other-missing.png)\n".write(to: docURL, atomically: true, encoding: .utf8)
        vc.toggleViewModeForTesting()
        var previewReloadOutcome: QuickLookReloadOutcome?
        vc.triggerManualReloadForTesting { previewReloadOutcome = $0 }
        XCTAssertTrue(waitUntil { previewReloadOutcome == .succeeded && vc.activeImageResourceGenerationForTesting > genA })
        let genB = vc.activeImageResourceGenerationForTesting
        vc.simulateImageReadFailureForTesting(generation: genB)
        XCTAssertTrue(waitUntil { vc.currentAllNoticesForTesting().contains { $0.failureKind == .images } })
    }

    // MARK: - Q27-12 (P3): ShortcutProbe marks focus-interrupted traversal with pending children incomplete

    func testQ27_12_InterruptedTraversalWithPendingChildReportsIncompleteScan() {
        var focusChecks = 0
        let interrupted = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 1,
            maxNodes: 256,
            maxDepth: 10,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            isFocusUnchanged: {
                focusChecks += 1
                return focusChecks == 1 // true before root, false before dequeuing child
            },
            inspectNode: { nodeID, _ in
                if nodeID == 1 {
                    return QuickLookShortcutProbeScanner.NodeResult(
                        role: "AXWindow",
                        identifier: "",
                        hasPressAction: false,
                        pid: 100,
                        children: [2]
                    )
                }
                return QuickLookShortcutProbeScanner.NodeResult(
                    role: "AXGroup",
                    identifier: "",
                    hasPressAction: false,
                    pid: 100,
                    children: []
                )
            },
            authenticatePID: { _ in (false, "", false) }
        )

        XCTAssertEqual(interrupted.visitedNodes, 1)
        XCTAssertTrue(interrupted.focusChanged)
        XCTAssertTrue(interrupted.incompleteScan, "Q27-12: Interrupted traversal with pending child must report incompleteScan=true")
        XCTAssertEqual(interrupted.status, "inconclusive-scan")
        XCTAssertEqual(interrupted.exitCode, 5)

        // Control: stable two-node traversal reports complete.
        let complete = QuickLookShortcutProbeScanner.scanWithBudget(
            rootID: 1,
            maxNodes: 256,
            maxDepth: 10,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            isFocusUnchanged: { true },
            inspectNode: { nodeID, _ in
                if nodeID == 1 {
                    return QuickLookShortcutProbeScanner.NodeResult(
                        role: "AXWindow",
                        identifier: "",
                        hasPressAction: false,
                        pid: 100,
                        children: [2]
                    )
                }
                return QuickLookShortcutProbeScanner.NodeResult(
                    role: "AXGroup",
                    identifier: "",
                    hasPressAction: false,
                    pid: 100,
                    children: []
                )
            },
            authenticatePID: { _ in (false, "", false) }
        )
        XCTAssertEqual(complete.visitedNodes, 2)
        XCTAssertFalse(complete.focusChanged)
        XCTAssertFalse(complete.incompleteScan)
        XCTAssertEqual(complete.status, "target-not-verified")
        XCTAssertEqual(complete.exitCode, 4)
    }
}
