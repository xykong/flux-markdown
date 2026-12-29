import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R15BlockedTelemetryProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }
    override func stopLoading() {}
}

final class Round15SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r15-shared")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentNotice.detachedSaveFailurePresenterForTesting = nil
        SafePasteboard.writerOverride = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.onMetadataInspectThreadForTesting = nil
        WebRendererHost.beforePDFExportPreflightHook = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.saveReportPublicationQueue = .shared
        IncidentNotice.detachedSaveFailurePresenterForTesting = nil
        SafePasteboard.writerOverride = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.onMetadataInspectThreadForTesting = nil
        WebRendererHost.beforePDFExportPreflightHook = nil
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
        let suite = "com.markdownquicklook.r15.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedController(storeURL: URL? = nil, zoom: CGFloat = 1.0) -> PreviewViewController {
        let url = storeURL ?? isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: url, alwaysReload: false),
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        if zoom != 1.0 {
            prefs.zoomLevel = Double(zoom)
        }
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        _ = vc.view
        return vc
    }

    // MARK: - Q15-01

    func testQ15_01_ReplacingNoticeDoesNotPrematurelyConsumeDisclosureOrCountView() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R15BlockedTelemetryProtocol.self]
        let telemetryDir = isolation.rootDirectory.appendingPathComponent("telemetry-q15-01-\(UUID().uuidString)")
        let telemetry = UsageTelemetry(directory: telemetryDir, configuration: config)
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let docURL = isolation.rootDirectory.appendingPathComponent("large.md")
        try "hello".write(to: docURL, atomically: true, encoding: .utf8)

        let session = UsageTelemetrySession(source: "quicklook", telemetry: telemetry)
        session.attach(hostView, document: docURL)
        session.setHostVisible(true)

        // Mount an initial preview-limit notice, let rendering & snapshot prime.
        let firstNotice = IncidentNotice.attach(
            to: hostView,
            incident: ErrorFeedback.capture(.previewLimit),
            preserveOtherKinds: true
        )
        var snapshotFinished = false
        session.onSnapshotCallbackFinishedForTesting = { snapshotFinished = true }
        session.rendered()
        XCTAssertTrue(waitUntil { snapshotFinished })

        let countersFile = telemetryDir.appendingPathComponent("counters.json")
        func totalQuickLookViews() -> Int {
            var flushed = false
            telemetry.flush { _ in flushed = true }
            _ = self.waitUntil(timeout: 2.0) { flushed }
            guard let data = try? Data(contentsOf: countersFile),
                  let state = try? JSONDecoder().decode(UsageTelemetryState.self, from: data) else { return 0 }
            return state.buckets.filter { $0.source == "quicklook" }.reduce(0) { $0 + $1.documents_viewed }
        }

        XCTAssertFalse(telemetry.peekCachedSnapshot()?.disclosed ?? true)
        XCTAssertEqual(totalQuickLookViews(), 0)

        // Replace same-group preview-limit notice (simulating compact/expanded resize).
        let replacementNotice = IncidentNotice.attach(
            to: hostView,
            incident: ErrorFeedback.capture(.previewLimit),
            preserveOtherKinds: true
        )
        XCTAssertNil(firstNotice.superview)
        XCTAssertTrue(replacementNotice.superview === hostView)
        XCTAssertFalse(replacementNotice.isHidden)

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(
            telemetry.peekCachedSnapshot()?.disclosed ?? true,
            "Same-group notice replacement must not mark first-use disclosure before the banner can display"
        )
        XCTAssertEqual(
            totalQuickLookViews(),
            0,
            "Same-group notice replacement must not count a view while a replacement notice remains visible"
        )

        // Once the notice is actually dismissed, disclosure advances once and counts 1 view.
        replacementNotice.removeFromSuperview()
        XCTAssertTrue(waitUntil { telemetry.peekCachedSnapshot()?.disclosed == true })
        XCTAssertTrue(waitUntil { totalQuickLookViews() == 1 })
        session.stop()
    }

    // MARK: - Q15-02

    func testQ15_02_FailedConfirmedPDFPreflightAndDiagramPNGPreparationReportFailedAtQuitDrain() throws {
        // Part A: Failed PDF preflight retires DestinationPublicationQueue ticket as `.failed`
        let missingParent = isolation.rootDirectory.appendingPathComponent("missing-dir-\(UUID().uuidString)")
        let pdfDest = missingParent.appendingPathComponent("out.pdf")
        let preflightStarted = expectation(description: "preflight entered")
        let allowPreflightFinish = DispatchSemaphore(value: 0)
        WebRendererHost.beforePDFExportPreflightHook = {
            preflightStarted.fulfill()
            _ = allowPreflightFinish.wait(timeout: .now() + 5)
        }

        let win = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 240), styleMask: [.borderless], backing: .buffered, defer: false)
        win.alphaValue = 0
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        win.contentView = webView
        let ticket = DestinationPublicationQueue.shared.reserveTicket()

        var pdfSuccess: Bool?
        _ = WebRendererHost.exportPDF(
            from: webView,
            in: win,
            to: pdfDest,
            destinationTicket: ticket,
            completion: { pdfSuccess = $0 }
        )
        wait(for: [preflightStarted], timeout: 5.0)

        var pdfSummary: DestinationPublicationQueue.FlushSummary?
        DestinationPublicationQueue.shared.flushPendingWritesWithSummaryAsync(timeout: 5.0) { summary in
            pdfSummary = summary
        }
        allowPreflightFinish.signal()

        XCTAssertTrue(waitUntil { pdfSuccess != nil && pdfSummary != nil })
        XCTAssertEqual(pdfSuccess, false)
        XCTAssertEqual(pdfSummary, DestinationPublicationQueue.FlushSummary(drained: true, failedCount: 1))
        WebRendererHost.beforePDFExportPreflightHook = nil

        // Part B: DiagramExportBridge PNG preparation failure vs genuine user cancellation
        let pubQueue = DestinationPublicationQueue()
        let failSem = DispatchSemaphore(value: 0)
        let prepEntered = expectation(description: "diagram prep entered")
        let failingService = DiagramExportService()
        failingService.rasterizeOverride = { _, completion in
            DispatchQueue.global().async {
                prepEntered.fulfill()
                _ = failSem.wait(timeout: .now() + 5)
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "DiagramRasterizer", code: 2, userInfo: nil)))
                }
            }
            return nil
        }
        let bridge = DiagramExportBridge(service: failingService)
        bridge.publicationQueue = pubQueue
        let pngDest = isolation.rootDirectory.appendingPathComponent("diagram.png")
        bridge.saveDestinationProviderForTesting = { _ in pngDest }

        let gen = UUID().uuidString
        let req = DiagramExportRequest(
            id: "1",
            generation: gen,
            action: "png",
            svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"></svg>"
        )
        var observedStatus: String?
        bridge.replyObserver = { _, _, status in observedStatus = status }
        bridge.handleRequest(req, webView: webView, generation: gen, fileURL: nil, quickLook: false, isCurrent: { true }, reload: {})
        wait(for: [prepEntered], timeout: 5.0)

        var pngFailSummary: DestinationPublicationQueue.FlushSummary?
        pubQueue.flushPendingWritesWithSummaryAsync(timeout: 5.0) { pngFailSummary = $0 }
        failSem.signal()

        XCTAssertTrue(waitUntil { observedStatus == "failed" && pngFailSummary != nil })
        XCTAssertEqual(pngFailSummary, DestinationPublicationQueue.FlushSummary(drained: true, failedCount: 1))

        // Control: genuine userCancelled error reports 0 failures at drain
        let cancelQueue = DestinationPublicationQueue()
        let cancelSem = DispatchSemaphore(value: 0)
        let cancelEntered = expectation(description: "cancel prep entered")
        let cancellingService = DiagramExportService()
        cancellingService.rasterizeOverride = { _, completion in
            DispatchQueue.global().async {
                cancelEntered.fulfill()
                _ = cancelSem.wait(timeout: .now() + 5)
                DispatchQueue.main.async {
                    completion(.failure(CocoaError(.userCancelled)))
                }
            }
            return nil
        }
        let cancelBridge = DiagramExportBridge(service: cancellingService)
        cancelBridge.publicationQueue = cancelQueue
        cancelBridge.saveDestinationProviderForTesting = { _ in pngDest }
        var cancelStatus: String?
        cancelBridge.replyObserver = { _, _, status in cancelStatus = status }
        cancelBridge.handleRequest(req, webView: webView, generation: gen, fileURL: nil, quickLook: false, isCurrent: { true }, reload: {})
        wait(for: [cancelEntered], timeout: 5.0)

        var cancelSummary: DestinationPublicationQueue.FlushSummary?
        cancelQueue.flushPendingWritesWithSummaryAsync(timeout: 5.0) { cancelSummary = $0 }
        cancelSem.signal()

        XCTAssertTrue(waitUntil { cancelStatus == "cancelled" && cancelSummary != nil })
        XCTAssertEqual(cancelSummary, DestinationPublicationQueue.FlushSummary(drained: true, failedCount: 0))
    }

    // MARK: - Q15-03

    func testQ15_03_ConcurrentIncidentAfterClearBoundarySurvivesInMemoryAndOnDisk() throws {
        let storeURL = isolation.rootDirectory.appendingPathComponent("incidents-q15-03.json")
        let store = ErrorIncidentStore(fileURL: storeURL, asyncPersistence: true)

        let beforeClear = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
        store.record(beforeClear)
        store.flush()
        XCTAssertEqual(store.incidents.map(\.id), [beforeClear.id])

        // Pause inside clear's disk write so we can concurrently record N+1 while clear is active.
        let enteredClearWrite = expectation(description: "clear write entered")
        let releaseClearWrite = DispatchSemaphore(value: 0)
        var hookedOnce = false
        store.beforeWriteForTesting = {
            if !hookedOnce {
                hookedOnce = true
                enteredClearWrite.fulfill()
                _ = releaseClearWrite.wait(timeout: .now() + 5)
            }
        }

        var clearOK: Bool?
        store.clearAsync(timeout: 5.0) { clearOK = $0 }
        wait(for: [enteredClearWrite], timeout: 5.0)

        let afterClear = ErrorIncident(kind: .mermaid, source: .app, phase: .failed)
        store.record(afterClear)
        releaseClearWrite.signal()

        XCTAssertTrue(waitUntil { clearOK != nil })
        XCTAssertEqual(clearOK, true)
        store.flush()

        XCTAssertEqual(store.incidents.map(\.id), [afterClear.id], "Incident N+1 recorded after clear cutoff must survive in memory")
        let reopened = ErrorIncidentStore(fileURL: storeURL, asyncPersistence: false)
        XCTAssertEqual(reopened.incidents.map(\.id), [afterClear.id], "Incident N+1 recorded after clear cutoff must survive on disk")
    }

    // MARK: - Q15-04

    func testQ15_04_FailedAutomaticRecoveryReadDoesNotReplenishRetryAllowance() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q15-04.md")
        try "# Initial Content\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let stableRev = try PreviewFileReader.revision(at: fileURL)

        let vc = makeIsolatedController()
        let loadExp = expectation(description: "initial prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in loadExp.fulfill() }
        wait(for: [loadExp], timeout: 5.0)
        vc.markCommittedVisibleRenderForTesting()
        vc.setWebViewLoadedForTesting(true)

        var contentReadAttempts = 0
        vc.reloadFileReaderForTesting = { _, _, onlyIfChanged, previousRevision, _, _, _, _ in
            if onlyIfChanged, previousRevision == stableRev {
                return nil
            }
            contentReadAttempts += 1
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }

        // Manual reload fails once -> grants 1 automatic recovery retry.
        let manualExp = expectation(description: "manual reload settled")
        vc.triggerManualReloadForTesting { _ in manualExp.fulfill() }
        wait(for: [manualExp], timeout: 5.0)
        XCTAssertEqual(contentReadAttempts, 1)

        // Five subsequent non-Follow poll ticks with unchanged revision must execute ONLY ONE
        // automatic content retry (never replenishing the retry allowance on its own failure).
        for _ in 0..<5 {
            vc.triggerFollowPollTickForTesting()
            _ = waitUntil(timeout: 1.0) { true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        XCTAssertEqual(contentReadAttempts, 2, "Automatic recovery failure must not replenish its own retry allowance")
    }

    // MARK: - Q15-05

    func testQ15_05_TailTruncationBeforeSeekAndHeadSingleStatStability() throws {
        let logURL = isolation.rootDirectory.appendingPathComponent("q15-05-tail.log")
        let initialBody = String(repeating: "Log line payload 0123456789abcdef\n", count: 4000)
        try initialBody.write(to: logURL, atomically: true, encoding: .utf8)

        // Copy-and-truncate rotation right before the final seek -> must flag changedDuringRead & tailTruncatedOrReplaced!
        let truncatedSnap = try PreviewFileReader.readTail(
            logURL,
            window: 16384,
            beforeFinalTailSeekForTesting: {
                let fh = try? FileHandle(forWritingTo: logURL)
                try? fh?.truncate(atOffset: 10)
                try? fh?.close()
            }
        )
        XCTAssertTrue(truncatedSnap.changedDuringRead)
        XCTAssertTrue(truncatedSnap.tailTruncatedOrReplaced)
        XCTAssertNil(truncatedSnap.tailCheckpoint)

        // Pure append on a busy growing log keeps changedDuringRead = false so the preview makes forward progress.
        let growingURL = isolation.rootDirectory.appendingPathComponent("q15-05-grow.log")
        try initialBody.write(to: growingURL, atomically: true, encoding: .utf8)
        let growingSnap = try PreviewFileReader.readTail(
            growingURL,
            window: 16384,
            beforeFinalTailSeekForTesting: {
                if let fh = try? FileHandle(forWritingTo: growingURL) {
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: Data("Extra appended tail line\n".utf8))
                    try? fh.close()
                }
            }
        )
        XCTAssertFalse(growingSnap.changedDuringRead)
        XCTAssertFalse(growingSnap.tailTruncatedOrReplaced)
        XCTAssertFalse(growingSnap.content.isEmpty)

        // Head read derives both revision snapshots from ONE opening stat.
        let headURL = isolation.rootDirectory.appendingPathComponent("q15-05-head.md")
        try "# Head Stable\n".write(to: headURL, atomically: true, encoding: .utf8)
        let headRes = try PreviewFileReader.readWithRevision(headURL, limit: 1024)
        XCTAssertFalse(headRes.changedDuringRead)
        XCTAssertEqual(headRes.snapshot.revision.size, headRes.fileRevision.size)
        XCTAssertEqual(headRes.snapshot.revision.size, UInt64("# Head Stable\n".utf8.count))
    }

    // MARK: - Q15-06

    func testQ15_06_QuickLookRenderOptionsForwardValidatedInitialZoomWithoutOverridingSavedSnapshot() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("q15-06.md")
        try "# Zoom Test\n".write(to: docURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController(zoom: 1.5)
        var capturedScripts: [String] = []
        vc.asyncScriptRunnerForTesting = { script, completion in
            capturedScripts.append(script)
            completion(.success(["status": ["status": "completed"]]))
        }
        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: docURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.setPendingMarkdownForTesting("# Zoom Test\n")

        let previewExp = expectation(description: "preview render")
        vc.triggerPreviewRenderForTesting { _ in previewExp.fulfill() }
        wait(for: [previewExp], timeout: 5.0)

        let previewCall = try XCTUnwrap(capturedScripts.last { $0.contains("renderMarkdown(") })
        XCTAssertTrue(previewCall.contains("\"initialZoom\":1.5"), "Quick Look preview render options must forward initialZoom=1.5; got: \(previewCall)")

        // Source view must also forward initialZoom when no per-document snapshot exists.
        capturedScripts.removeAll()
        vc.evalScriptRunnerForTesting = { script, completion in
            capturedScripts.append(script)
            completion(["ok": true, "status": "completed"], nil)
        }
        let sourceExp = expectation(description: "source render")
        vc.triggerSourceRenderForTesting { _ in sourceExp.fulfill() }
        wait(for: [sourceExp], timeout: 5.0)

        let sourceCall = try XCTUnwrap(capturedScripts.last { $0.contains("renderSource(") })
        XCTAssertTrue(sourceCall.contains("\"initialZoom\":1.5"), "Quick Look source render options must forward initialZoom=1.5; got: \(sourceCall)")
    }

    // MARK: - Q15-07

    func testQ15_07_SymlinkedDirectoryParentRelativeImageMatchesCanonicalBaseUrl() throws {
        let bookRoot = isolation.rootDirectory.appendingPathComponent("book-\(UUID().uuidString)")
        let originalDir = bookRoot.appendingPathComponent("original")
        let notesDir = originalDir.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)

        // Minimal 1x1 PNG bytes
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let pngData = try XCTUnwrap(Data(base64Encoded: pngBase64))
        let diagramURL = originalDir.appendingPathComponent("diagram.png")
        try pngData.write(to: diagramURL)

        let mdContent = "![Chart](../diagram.png)\n"
        let realNotesURL = notesDir.appendingPathComponent("notes.md")
        try mdContent.write(to: realNotesURL, atomically: true, encoding: .utf8)

        let symlinkDir = bookRoot.appendingPathComponent("view")
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: notesDir)
        let aliasedNotesURL = symlinkDir.appendingPathComponent("notes.md")

        let analysis = MarkdownImageDataCollector.analyze(
            from: aliasedNotesURL,
            content: mdContent,
            limits: .hostApp,
            inlineFileExtensions: ["svg"],
            includeInlinePayload: true,
            absoluteImageFolders: [aliasedNotesURL.deletingLastPathComponent()]
        )
        let canonicalNotesDir = notesDir.resolvingSymlinksInPath().standardizedFileURL
        let canonicalDiagramPath = diagramURL.resolvingSymlinksInPath().standardizedFileURL.path
        XCTAssertEqual(analysis.canonicalBaseDirectory.path, canonicalNotesDir.path)
        XCTAssertTrue(analysis.authorizedResources.contains { $0.canonicalPath == canonicalDiagramPath })

        // Resolving `../diagram.png` against `canonicalBaseDirectory` (which Quick Look & Host App now
        // send as `options["baseUrl"]`) produces the exact authorized canonical key!
        let resolvedFromBase = URL(string: "../diagram.png", relativeTo: analysis.canonicalBaseDirectory.appendingPathComponent("index"))!.standardizedFileURL.path
        XCTAssertEqual(resolvedFromBase, canonicalDiagramPath)

        // Verify Quick Look sends the canonical directory as `options["baseUrl"]`!
        let vc = makeIsolatedController()
        var capturedScripts: [String] = []
        vc.asyncScriptRunnerForTesting = { script, completion in
            capturedScripts.append(script)
            completion(.success(["status": ["status": "completed"]]))
        }
        let prepExp = expectation(description: "prepare symlinked")
        vc.preparePreviewOfFile(at: aliasedNotesURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        vc.setWebViewLoadedForTesting(true)
        vc.setPendingMarkdownForTesting(mdContent)
        let renderExp = expectation(description: "render symlinked")
        vc.triggerPreviewRenderForTesting { _ in renderExp.fulfill() }
        wait(for: [renderExp], timeout: 5.0)
        let call = try XCTUnwrap(capturedScripts.last { $0.contains("renderMarkdown(") })
        let escapedCanonical = canonicalNotesDir.path.replacingOccurrences(of: "/", with: "\\/")
        XCTAssertTrue(
            call.contains(canonicalNotesDir.path) || call.contains(escapedCanonical),
            "Renderer baseUrl must derive from collector's canonicalBaseDirectory; got: \(call)"
        )
    }

    // MARK: - Q15-08

    func testQ15_08_StalledRetiredHostFileMonitorProbeDoesNotBlockNextFile() throws {
        let fileA = isolation.rootDirectory.appendingPathComponent("stalled-a.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("responsive-b.md")
        try "A".write(to: fileA, atomically: true, encoding: .utf8)
        try "B".write(to: fileB, atomically: true, encoding: .utf8)

        let enteredA = expectation(description: "probe A entered")
        let releaseA = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var closedFDs: [Int32] = []
        let fakeFDA: Int32 = 9001

        let monitor = HostFileMonitor(
            revisionProvider: { url in
                if url == fileA {
                    enteredA.fulfill()
                    _ = releaseA.wait(timeout: .now() + 5)
                    return BoundedFileReader.revision(at: fileA)
                }
                return BoundedFileReader.revision(at: url)
            },
            openDescriptor: { url in
                if url == fileA { return fakeFDA }
                return Darwin.open(url.path, O_EVTONLY)
            },
            closeDescriptor: { fd in
                lock.lock(); closedFDs.append(fd); lock.unlock()
                if fd != fakeFDA { _ = Darwin.close(fd) }
            }
        )

        var receivedAInitial = false
        monitor.start(
            url: fileA,
            pollingInterval: 10.0,
            isStillActive: { true },
            onInitialRevision: { _ in receivedAInitial = true },
            onPollRevision: { _ in },
            onWriteEvent: {},
            onRenameOrDelete: {}
        )
        wait(for: [enteredA], timeout: 5.0)

        // Switch to file B while file A's probe is STILL blocked!
        let bInitialExp = expectation(description: "file B reconciled while A stalled")
        let bWriteExp = expectation(description: "file B observed write while A stalled")
        var writeFired = false
        monitor.start(
            url: fileB,
            pollingInterval: 10.0,
            isStillActive: { true },
            onInitialRevision: { rev in
                XCTAssertNotNil(rev)
                bInitialExp.fulfill()
            },
            onPollRevision: { _ in },
            onWriteEvent: {
                if !writeFired {
                    writeFired = true
                    bWriteExp.fulfill()
                }
            },
            onRenameOrDelete: {}
        )
        wait(for: [bInitialExp], timeout: 3.0)

        // Append to file B and verify write notification arrives BEFORE A is ever released!
        let fh = try FileHandle(forWritingTo: fileB)
        _ = try fh.seekToEnd()
        try fh.write(contentsOf: Data("\nupdated".utf8))
        try fh.close()
        wait(for: [bWriteExp], timeout: 3.0)

        // Now release A and verify its stale result is discarded cleanly.
        releaseA.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(receivedAInitial, "Late stalled probe for A must be discarded after switching to B")
        monitor.stop()
    }

    // MARK: - Q15-09 & Q15-10

    func testQ15_09_UnconfirmedRendererFeedbackHandoffShowsUnconfirmedGuidanceAndPreservesOperationID() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let registry = RendererErrorRegistry()
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 320))
        let docToken = UUID()
        IncidentNotice.setDocumentToken(docToken, for: hostView)
        registry.onDeliveryFailure = { draft, unconfirmed in
            guard IncidentNotice.documentToken(for: hostView) == docToken else { return false }
            IncidentNotice.fallback(in: hostView, draft: draft, unconfirmed: unconfirmed)
            return true
        }

        let gen = registry.beginDocument()
        _ = registry.receive(["action": "record", "kind": "mermaid", "generation": gen, "id": "1", "reason": "operationFailed"])

        // 1) Unconfirmed timeout -> shows unconfirmed guidance & preserves operationID across retry
        var seenOpIDs: [UUID] = []
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, _, completion in
            if let req = IncidentFeedbackRequest.decode(data), let opID = req.operationID {
                seenOpIDs.append(opID)
            }
            completion(.unconfirmedTimeout)
        }
        registry.handle(["action": "report", "kind": "mermaid", "generation": gen, "id": "1", "reason": "operationFailed"])
        let d1 = Date().addingTimeInterval(2.0)
        while seenOpIDs.count < 1 && Date() < d1 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let unconfirmedNotice = hostView.subviews.compactMap { $0 as? IncidentNotice }.last
        XCTAssertNotNil(unconfirmedNotice)
        let unconfirmedText = unconfirmedNotice?.allTextFieldStringsForTesting.joined(separator: "\n") ?? ""
        XCTAssertTrue(
            unconfirmedText.contains(ErrorFeedback.text("Could not confirm opening the feedback page in time. If the GitHub page did not open in your browser, copy the report or try again.")),
            "Expected unconfirmed timeout guidance, got: \(unconfirmedText)"
        )

        // Retrying the same draft reuses the preserved operationID
        registry.handle(["action": "report", "kind": "mermaid", "generation": gen, "id": "1", "reason": "operationFailed"])
        let d2 = Date().addingTimeInterval(2.0)
        while seenOpIDs.count < 2 && Date() < d2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(seenOpIDs.count, 2)
        XCTAssertEqual(seenOpIDs[0], seenOpIDs[1], "Timeout retry must reuse preserved operationID")

        // 2) Definite failure -> shows definite failure text (NOT unconfirmed text)
        unconfirmedNotice?.removeFromSuperview()
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, completion in
            completion(.failed)
        }
        registry.handle(["action": "inspect", "kind": "mermaid", "generation": gen, "id": "1", "reason": "operationFailed"])
        let failedNotice = hostView.subviews.compactMap { $0 as? IncidentNotice }.last
        let failedText = failedNotice?.allTextFieldStringsForTesting.joined(separator: "\n") ?? ""
        XCTAssertTrue(
            failedText.contains(ErrorFeedback.text("Could not open FluxMarkdown to review this report. Copy the report, then use Help → Report an Issue in FluxMarkdown.")),
            "Expected definite failure guidance, got: \(failedText)"
        )
    }

    func testQ15_10_SameFileRefreshPreservesInFlightRendererFeedbackFailureUIWhileFileSwitchSuppressesIt() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let registry = RendererErrorRegistry()
        var presentedDrafts: [(UUID, Bool)] = []
        registry.onDeliveryFailure = { draft, unconfirmed in
            presentedDrafts.append((draft.incident.id, unconfirmed))
            return true
        }

        // Case 1: Same-file refresh commits while report handoff is in flight
        let gen1 = registry.beginDocument()
        let recorded1 = registry.receive(["action": "record", "kind": "typst", "generation": gen1, "id": "1", "reason": "operationFailed"])
        XCTAssertNotNil(recorded1)

        var pendingCompletion: ((SearchLaunchOutcome) -> Void)?
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, _, completion in
            pendingCompletion = completion
        }
        registry.handle(["action": "report", "kind": "typst", "generation": gen1, "id": "1", "reason": "operationFailed"])
        let d3 = Date().addingTimeInterval(2.0)
        while pendingCompletion == nil && Date() < d3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNotNil(pendingCompletion)

        let staged = registry.stageDocument()
        XCTAssertTrue(registry.commitStagedDocument(generation: staged))
        pendingCompletion?(.failed)

        XCTAssertEqual(presentedDrafts.count, 1, "Same-file refresh must preserve in-flight renderer feedback recovery UI")
        XCTAssertEqual(presentedDrafts.first?.0, recorded1?.incident.id)

        // Case 2: Switching to a different file (beginDocument) suppresses stale failure UI
        presentedDrafts.removeAll()
        let gen2 = registry.beginDocument()
        _ = registry.receive(["action": "record", "kind": "typst", "generation": gen2, "id": "2", "reason": "operationFailed"])
        pendingCompletion = nil
        registry.handle(["action": "report", "kind": "typst", "generation": gen2, "id": "2", "reason": "operationFailed"])
        let d4 = Date().addingTimeInterval(2.0)
        while pendingCompletion == nil && Date() < d4 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNotNil(pendingCompletion)

        _ = registry.beginDocument()
        pendingCompletion?(.failed)
        XCTAssertTrue(presentedDrafts.isEmpty, "Switching files must suppress stale overlay from prior file")
    }

    // MARK: - Q15-11

    func testQ15_11_FinalAttachmentVerificationHonorsBusyStateTimeoutAndCancellation() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("q15-11.md")
        let imgURL = isolation.rootDirectory.appendingPathComponent("pic.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: imgURL)
        try "![Pic](pic.png)\n".write(to: docURL, atomically: true, encoding: .utf8)

        let incident = ErrorFeedback.capture(.images)
        let draft = IncidentDraft(incident)
        draft.includeDocument = true
        draft.materialContext = FeedbackMaterialContext(
            document: "![Pic](pic.png)\n",
            sample: nil,
            originalURL: docURL,
            provenance: "selected-at-report-time",
            mode: "document"
        )
        draft.attachmentResources = [imgURL]

        let controller = IncidentReportWindow(draft: draft)
        controller.attachmentVerifyTimeoutForTesting = 0.15
        XCTAssertTrue(waitUntil(timeout: 5.0) { !controller.isPreparingForTesting && controller.isRevealEnabledForTesting })

        var uploadStarted = false
        controller.openFeedback = { _ in uploadStarted = true }
        controller.attachmentClient = {
            uploadStarted = true
            return FeedbackAttachmentClient()
        }

        let verifyEntered = expectation(description: "verify entered")
        let releaseVerify = DispatchSemaphore(value: 0)
        var verifyCompletedOnMain = false
        controller.beforeVerifyCompleteForTesting = {
            verifyEntered.fulfill()
            _ = releaseVerify.wait(timeout: .now() + 5)
        }
        controller.onVerifyMainPathCompletedForTesting = {
            verifyCompletedOnMain = true
        }

        controller.triggerContinueForTesting()
        XCTAssertFalse(controller.isSubmitEnabledForTesting, "Continue button must disable while final verification is running")
        wait(for: [verifyEntered], timeout: 5.0)

        // Wait for the short verification deadline to expire.
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            controller.isSubmitEnabledForTesting &&
            controller.statusTextForTesting.contains(ErrorFeedback.text("Preparing the attachment timed out. You can try again, choose another document, or continue without an attachment."))
        })

        // Release late blocked verification; expired token must NOT start upload!
        releaseVerify.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { verifyCompletedOnMain })
        XCTAssertFalse(uploadStarted, "Expired verification completion must never start upload")
        controller.window?.close()
    }

    // MARK: - Q15-12

    func testQ15_12_SaveReportDetectsUncheckedDocumentChangeDuringAsyncWrite() throws {
        let incident = ErrorFeedback.capture(.renderer)
        let draft = IncidentDraft(incident)
        let privateRef = "FM-" + String(repeating: "a", count: 64)
        draft.includeDocument = true
        draft.shareAttachment = false
        draft.uploadedAttachmentReference = privateRef
        draft.notes = "Initial notes"

        let controller = IncidentReportWindow(draft: draft)
        let saveURL = isolation.rootDirectory.appendingPathComponent("saved-report.md")
        let pubQueue = DestinationPublicationQueue()
        controller.reportPublicationQueue = pubQueue
        controller.saveReportDestinationProviderForTesting = { saveURL }

        let writerEntered = expectation(description: "writer entered")
        let releaseWriter = DispatchSemaphore(value: 0)
        var writtenText: String?
        controller.saveReportFileWriterForTesting = { text, dest in
            writerEntered.fulfill()
            _ = releaseWriter.wait(timeout: .now() + 5)
            try text.write(to: dest, atomically: true, encoding: .utf8)
            writtenText = text
        }

        controller.saveReportForTesting()
        wait(for: [writerEntered], timeout: 5.0)

        // Uncheck Include current document while the write is paused (without editing notes/diagnostics).
        controller.setIncludeDocumentForTesting(false)
        releaseWriter.signal()

        XCTAssertTrue(waitUntil(timeout: 5.0) {
            writtenText != nil &&
            controller.statusTextForTesting == ErrorFeedback.text("Previous report snapshot saved. Current edits are not in that file.")
        })
        let onDisk = try String(contentsOf: saveURL, encoding: .utf8)
        XCTAssertTrue(onDisk.contains(privateRef), "Saved file must retain the originally confirmed attachment reference")
        controller.window?.close()
    }

    // MARK: - Q15-13 & B16-21

    func testQ15_13_QuickLookPreferenceErrorAlertShowsDirectGitHubDisclosureAcrossAllSixLocales() throws {
        // Bootstrap LocalizationManager in-process against the real MarkdownPreview bundle with
        // isolated defaults so this test proves all six localized disclosures even when run
        // standalone in a fresh XCTest process (B16-21).
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        defer { LocalizationManager.resetForTesting(defaults: isolation.defaults) }

        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let expectedDirectByLocale: [String: String] = [
            "en": "Opens GitHub with this error and system information. You confirm publication there.",
            "zh-Hans": "将打开 GitHub，附带本次错误和系统信息，由你确认发布。",
            "de": "Öffnet GitHub mit diesem Fehler und Systeminformationen. Du bestätigst die Veröffentlichung dort.",
            "fr": "Ouvre GitHub avec cette erreur et les informations système. Vous y confirmez la publication.",
            "es": "Abre GitHub con este error y la información del sistema. Allí confirmas la publicación.",
            "ar": "يفتح GitHub مع هذا الخطأ ومعلومات النظام. أنت تؤكد النشر هناك.",
        ]
        let expectedDirectWithoutDiagnosticsByLocale: [String: String] = [
            "en": "Opens GitHub with this error without system information. You confirm publication there.",
            "zh-Hans": "将打开 GitHub，仅附带本次错误，不包含系统信息，由你确认发布。",
            "de": "Öffnet GitHub mit diesem Fehler ohne Systeminformationen. Du bestätigst die Veröffentlichung dort.",
            "fr": "Ouvre GitHub avec cette erreur sans les informations système. Vous y confirmez la publication.",
            "es": "Abre GitHub con este error sin la información del sistema. Allí confirmas la publicación.",
            "ar": "يفتح GitHub مع هذا الخطأ دون معلومات النظام. أنت تؤكد النشر هناك.",
        ]
        let expectedReviewByLocale: [String: String] = [
            "en": "Opens FluxMarkdown to review this error and system information before you confirm on GitHub.",
            "zh-Hans": "将打开 FluxMarkdown 以检查此错误和系统信息，随后在 GitHub 上由您确认提交。",
            "de": "Öffnet FluxMarkdown, damit Sie diesen Fehler und Systeminformationen prüfen können, bevor Sie auf GitHub bestätigen.",
            "fr": "Ouvre FluxMarkdown pour vérifier cette erreur et les informations système avant confirmation sur GitHub.",
            "es": "Abre FluxMarkdown para revisar este error y la información del sistema antes de confirmar en GitHub.",
            "ar": "يفتح FluxMarkdown لمراجعة هذا الخطأ ومعلومات النظام قبل التأكيد على GitHub.",
        ]
        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        var observedDistinctDirectLabels = Set<String>()
        for locale in locales {
            LocalizationManager.apply(languageCode: locale)
            XCTAssertEqual(LocalizationManager.activeLanguage, locale, "LocalizationManager must resolve \(locale) bundle")
            let expectedReportHelp = try XCTUnwrap(expectedDirectByLocale[locale])
            let expectedReportHelpWithoutDiag = try XCTUnwrap(expectedDirectWithoutDiagnosticsByLocale[locale])
            let expectedReviewHelp = try XCTUnwrap(expectedReviewByLocale[locale])
            XCTAssertEqual(ErrorFeedback.reportActionHelp, expectedReportHelp, "Locale \(locale) reportActionHelp must match catalog")
            XCTAssertEqual(
                ErrorFeedback.githubSubmissionDisclosure(includeDiagnostics: false),
                expectedReportHelpWithoutDiag,
                "Locale \(locale) opt-out direct GitHub disclosure must match catalog"
            )
            XCTAssertEqual(ErrorFeedback.reviewActionHelp, expectedReviewHelp, "Locale \(locale) reviewActionHelp must match catalog")
            XCTAssertNotEqual(expectedReportHelp, expectedReviewHelp, "Locale \(locale) must distinguish direct GitHub help from FluxMarkdown review help")
            XCTAssertNotEqual(expectedReportHelp, expectedReportHelpWithoutDiag, "Locale \(locale) must distinguish opt-in and opt-out GitHub disclosures")
            if locale != "en" {
                XCTAssertNotEqual(expectedReportHelp, expectedDirectByLocale["en"], "Non-English locale \(locale) must not fall back to English")
                XCTAssertNotEqual(expectedReportHelpWithoutDiag, expectedDirectWithoutDiagnosticsByLocale["en"], "Non-English opt-out disclosure for \(locale) must not fall back to English")
            }
            observedDistinctDirectLabels.insert(expectedReportHelp)

            for includeDiag in [true, false] {
                let draft = IncidentDraft(ErrorFeedback.capture(.usageSettings, stage: "usage-disable"))
                draft.includeDiagnostics = includeDiag
                let controls = IncidentFeedbackControls(draft: draft)
                let labels = controls.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
                let expectedDisclosure = includeDiag ? expectedReportHelp : expectedReportHelpWithoutDiag
                XCTAssertTrue(
                    labels.contains(expectedDisclosure),
                    "Locale \(locale) (includeDiagnostics=\(includeDiag)) must show direct-GitHub disclosure, got: \(labels)"
                )
                XCTAssertFalse(
                    labels.contains(expectedReviewHelp),
                    "Locale \(locale) must not show FluxMarkdown-review disclosure for direct Report alert"
                )

                var observedReportTransport: ErrorFeedback.QuickLookFeedbackTransport?
                ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, completion in
                    observedReportTransport = transport
                    completion(.confirmed)
                }
                ErrorFeedback.report(draft, review: false)
                let dReport = Date().addingTimeInterval(2.0)
                while observedReportTransport == nil && Date() < dReport {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                XCTAssertEqual(observedReportTransport, .directGitHub, "Locale \(locale) Report must use directGitHub transport")

                var observedReviewTransport: ErrorFeedback.QuickLookFeedbackTransport?
                ErrorFeedback.quickLookReportOutcomeSenderForTesting = { _, transport, completion in
                    observedReviewTransport = transport
                    completion(.confirmed)
                }
                ErrorFeedback.report(draft, review: true)
                XCTAssertEqual(observedReviewTransport, .hostReview, "Locale \(locale) Review must use hostReview transport")
            }
        }
        XCTAssertEqual(observedDistinctDirectLabels.count, 6, "All 6 locales must render 6 distinct localized direct-GitHub disclosures")
    }
}
