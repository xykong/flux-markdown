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
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        SafePasteboard.writerOverride = nil
        WebRendererHost.beforePDFExportPreflightHook = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        ErrorFeedback.showFollowUp = nil
        IncidentNotice.copyReportWriter = nil
        SafePasteboard.writerOverride = nil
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



    // MARK: - Q15-11


    // MARK: - Q15-12


    // MARK: - Q15-13 & B16-21

}
