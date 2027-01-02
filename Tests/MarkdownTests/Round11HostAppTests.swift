import AppKit
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

private final class R11GitHubURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    static var requestedURLs: [URL] = []

    static func reset() {
        lock.lock()
        handler = nil
        requestedURLs = []
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        Self.requestedURLs.append(url)
        let activeHandler = Self.handler
        Self.lock.unlock()

        let (status, headers, data) = activeHandler?(request) ?? (200, [:], Data("[]".utf8))
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round11HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var tempDirs: [URL] = []
    private var userDefaultsSuites: [(String, UserDefaults)] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r11-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        R11GitHubURLProtocol.reset()
        DestinationPublicationQueue.shared.canonicalPathResolverForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        PromotionAttributionController.shared.failurePresenterForTesting = nil
        PromotionAttributionController.shared.availabilityLookupForTesting = nil
        PromotionAttributionController.shared.nowProviderForTesting = nil
        PromotionAttributionController.shared.unavailableAvailabilityPresenterForTesting = nil
        PromotionAttributionController.shared.confirmationHookForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        for (suite, defaults) in userDefaultsSuites {
            defaults.removePersistentDomain(forName: suite)
        }
        userDefaultsSuites.removeAll()
        for dir in tempDirs {
            if let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
                for case let item as URL in enumerator {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
                }
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeTempDir(label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r11-host-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults(label: String) -> UserDefaults {
        let suite = "com.xykong.flux.r11.host.\(label).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        userDefaultsSuites.append((suite, defaults))
        return defaults
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R11GitHubURLProtocol.self]
        return URLSession(configuration: config)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3.0, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func makeCoordinator(for url: URL, content: String = "# Hello") -> (MarkdownWebView.Coordinator, NativeMagnifyingWebView, NSWindow) {
        let view = MarkdownWebView(content: content, fileURL: url)
        let coord = view.makeCoordinator()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 320), configuration: WKWebViewConfiguration())
        window.contentView = webView
        coord.bindForTesting(webView: webView, fileURL: url, rendererReady: true)
        return (coord, webView, window)
    }

    // MARK: - H11-01: Reset Diagnostics propagates to Material Window even with explicit inclusion


    // MARK: - H11-02: Obsolete ZIP cannot overwrite newer selection + Show ZIP verifies digest


    // MARK: - H11-03: Earlier PDF export ticket cannot overwrite later confirmed export

    func testH11_03_DestinationQueueAndPDFRunnerRejectSupersededTicketWithSingleTerminalCallback() throws {
        let dir = try makeTempDir(label: "h11-03")
        let destPDF = dir.appendingPathComponent("same-target.pdf")

        // Confirm A BEFORE B for the same destination, then B reaches publication BEFORE A.
        let ticketA = DestinationPublicationQueue.shared.reserveTicket()
        let ticketB = DestinationPublicationQueue.shared.reserveTicket()

        let bDone = expectation(description: "B publishes")
        DestinationPublicationQueue.shared.enqueueConfirmedWrite(ticket: ticketB, to: destPDF) { isSuperseded, done in
            XCTAssertFalse(isSuperseded())
            try? Data("PDF_B_NEWEST".utf8).write(to: destPDF, options: .atomic)
            done()
            bDone.fulfill()
        }
        wait(for: [bDone], timeout: 2.0)

        let aDone = expectation(description: "A rejected as superseded")
        var aWasSuperseded = false
        DestinationPublicationQueue.shared.enqueueConfirmedWrite(ticket: ticketA, to: destPDF) { isSuperseded, done in
            aWasSuperseded = isSuperseded()
            if !aWasSuperseded {
                try? Data("PDF_A_STALE".utf8).write(to: destPDF, options: .atomic)
            }
            done()
            aDone.fulfill()
        }
        wait(for: [aDone], timeout: 2.0)

        XCTAssertTrue(aWasSuperseded, "Earlier ticket A must be rejected when newer ticket B already published")
        XCTAssertEqual(try String(contentsOf: destPDF, encoding: .utf8), "PDF_B_NEWEST")

        // Verify PDFPrintOperationRunner delivers terminal callback(false) when beginCommit returns false.
        let runnerExp = expectation(description: "runner single terminal callback")
        var callbackResults: [Bool] = []
        let staging = dir.appendingPathComponent("staging.pdf")
        try Data("%PDF-1.4".utf8).write(to: staging)
        let arbiter = PDFPublicationArbiter()
        let runner = PDFPrintOperationRunner(
            stagingURL: staging,
            destinationURL: destPDF,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "test.h11.03"),
            arbiter: arbiter,
            destinationTicket: nil,
            beginCommit: { false },
            completion: { ok in
                callbackResults.append(ok)
                runnerExp.fulfill()
            }
        )
        runner.printOperationDidRun(NSPrintOperation(), success: true, contextInfo: nil)
        wait(for: [runnerExp], timeout: 2.0)
        XCTAssertEqual(callbackResults, [false], "Rejected beginCommit must still invoke completion(false) once")
    }

    // MARK: - H11-04: Cancelling quit invalidates pending Restart Now preference flush

    @MainActor
    func testH11_04_CancelPendingRelaunchInvalidatesInFlightPreferenceFlush() async {
        var flushCallbacks: [(Bool) -> Void] = []
        var terminateCount = 0
        let coord = AppRelaunchCoordinator(
            flushPreferences: { cb in flushCallbacks.append(cb) },
            terminateApp: { terminateCount += 1 },
            presentFailure: { _, _, _ in },
            deferLaunchUntilTerminationConfirmed: true
        )

        coord.requestRelaunch()
        XCTAssertEqual(flushCallbacks.count, 1)

        // Cancel quit before the first preference flush returns!
        coord.cancelPendingRelaunch()
        XCTAssertNil(coord.pendingConfirmedBundleURL)
        XCTAssertFalse(coord.isRelaunching)

        // Deliver late success from the cancelled first flush -> MUST NOT recreate URL or terminate!
        flushCallbacks[0](true)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertNil(coord.pendingConfirmedBundleURL)
        XCTAssertEqual(terminateCount, 0)

        // Start a fresh second relaunch request and deliver late failure from a stale request.
        coord.requestRelaunch()
        XCTAssertEqual(flushCallbacks.count, 2)
        XCTAssertTrue(coord.isRelaunching)
        flushCallbacks[0](false)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(coord.isRelaunching, "Stale first flush failure must not reset newer request")

        flushCallbacks[1](true)
        let terminated = await waitUntil(timeout: 2.0) { terminateCount == 1 }
        XCTAssertTrue(terminated)
        XCTAssertNotNil(coord.pendingConfirmedBundleURL)
    }

    // MARK: - H11-07: Quit flushes replies already accepted during refresh without waiting on suspended second request


    // MARK: - H11-08: WebContent termination invalidates in-flight render and preserves pending position

    @MainActor
    func testH11_08_WebContentTerminationInvalidatesInFlightRender() async throws {
        let dir = try makeTempDir(label: "h11-08")
        let mdURL = dir.appendingPathComponent("note.md")
        try "# Hello\n\n## Section".write(to: mdURL, atomically: true, encoding: .utf8)

        let (coord, webView, _window) = makeCoordinator(for: mdURL, content: "# Hello\n\n## Section")
        _ = _window
        var heldRenderCallback: ((Result<Any, Error>) -> Void)?
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            heldRenderCallback = cb
        }

        // Queue a pending position and start a render that remains in flight.
        let posID = DocumentPositionStore.shared.set(.anchor("section"), for: mdURL)
        coord.triggerRenderForTesting(content: "# Hello\n\n## Section", in: webView, fileURL: mdURL)
        let reachedEval = await waitUntil(timeout: 2.0) { heldRenderCallback != nil }
        XCTAssertTrue(reachedEval)

        // Simulate WebContent termination BEFORE the held render resolves.
        coord.webViewWebContentProcessDidTerminate(webView)
        XCTAssertFalse(coord.isRendererReadyForTesting)

        // Deliver late completion from the dead WebContent process -> MUST NOT consume pending position or mark ready!
        heldRenderCallback?(.success(true))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(coord.isRendererReadyForTesting)
        XCTAssertNotNil(DocumentPositionStore.shared.peek(for: mdURL), "Stale render callback after process termination must not consume pending position")
        DocumentPositionStore.shared.discard(for: mdURL, id: posID)
    }

    // MARK: - H11-09: TSV reload uses PreviewFileReader.readWithRevision and detects vanished path

    func testH11_09_TSVReadWithRevisionDetectsVanishedPathDuringRead() throws {
        let dir = try makeTempDir(label: "h11-09")
        let tsvURL = dir.appendingPathComponent("data.tsv")
        try "a\tb\n1\t2\n".write(to: tsvURL, atomically: true, encoding: .utf8)

        let result = try PreviewFileReader.readWithRevision(tsvURL) { _ in
            try? FileManager.default.removeItem(at: tsvURL)
        }
        XCTAssertTrue(result.changedDuringRead, "Disappearing file during read must set changedDuringRead=true")
        let decision = HostReloadPolicy.afterSuccessfulRead(
            readRevision: result.fileRevision,
            changedDuringRead: result.changedDuringRead,
            pendingReloadWhileReading: false,
            lastObservedDiskRevision: nil,
            internalRetryCount: 0
        )
        XCTAssertEqual(decision, .retry(nextAttempt: 1), "Changed-during-read TSV must retry instead of committing stale bytes")
    }

    // MARK: - H11-10: Late search error cannot cover newer successful Find request

    @MainActor
    func testH11_10_LateSearchErrorCannotCoverNewerSuccessfulFindRequest() async throws {
        let dir = try makeTempDir(label: "h11-10")
        let mdURL = dir.appendingPathComponent("search.md")
        try "# Find me".write(to: mdURL, atomically: true, encoding: .utf8)

        let (coord, webView, _window) = makeCoordinator(for: mdURL, content: "# Find me")
        _ = _window
        var callbacks: [(String, (Any?, Error?) -> Void)] = []
        let eval: (String, @escaping (Any?, Error?) -> Void) -> Void = { script, cb in
            callbacks.append((script, cb))
        }

        // Request A arrives and is held.
        let idA = DocumentPositionStore.searchRequests.set(.anchor("search"), for: mdURL)
        coord.attemptPendingSearch(in: webView, for: mdURL, requestID: idA, evaluator: eval)
        XCTAssertEqual(callbacks.count, 1)

        // Request B replaces A and succeeds immediately!
        let idB = DocumentPositionStore.searchRequests.set(.anchor("search"), for: mdURL)
        coord.attemptPendingSearch(in: webView, for: mdURL, requestID: idB, evaluator: eval)
        XCTAssertEqual(callbacks.count, 2)
        callbacks[1].1(true, nil)
        try? await Task.sleep(nanoseconds: 30_000_000)

        // Now late Request A fails with an error -> MUST NOT mount a search error notice!
        callbacks[0].1(nil, NSError(domain: "WKErrorDomain", code: 4))
        try? await Task.sleep(nanoseconds: 30_000_000)
        let notices = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertTrue(notices.isEmpty, "Stale search failure from request A must not cover newer successful request B")
        XCTAssertTrue(callbacks[0].0.contains("showSearch"), "Handoff search must use idempotent showSearch")
    }

    // MARK: - H11-12: Native deadlines settle stalled PDF prepare and full render callbacks

    @MainActor
    func testH11_12_NativeDeadlineSettlesStalledPDFPrepareAndFullRender() async throws {
        let dir = try makeTempDir(label: "h11-12")
        let mdURL = dir.appendingPathComponent("doc.md")
        try "# Doc".write(to: mdURL, atomically: true, encoding: .utf8)

        let (coord, webView, _window) = makeCoordinator(for: mdURL, content: "# Doc")
        _ = _window

        // 1. Stalled PDF prepare callback settles via native timeout and rejects late result.
        var heldPDFCallback: ((Result<Any, Error>) -> Void)?
        coord.pdfPrepareTimeoutForTesting = 0.08
        coord.pdfPrepareEvaluatorForTesting = { cb in heldPDFCallback = cb }
        coord.exportPDF(webView: webView, to: dir.appendingPathComponent("out.pdf"))
        XCTAssertTrue(coord.isExportingPDFForTesting)
        XCTAssertNotNil(heldPDFCallback)

        let pdfSettled = await waitUntil(timeout: 1.5) {
            !coord.isExportingPDFForTesting
                && webView.subviews.contains(where: { $0 is IncidentNotice })
        }
        XCTAssertTrue(pdfSettled, "Stalled PDF prepare must settle via native deadline")
        heldPDFCallback?(.success(true))
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertFalse(coord.isExportingPDFForTesting)

        // 2. Stalled full render callback settles via native timeout.
        var heldRenderCallback: ((Result<Any, Error>) -> Void)?
        coord.renderTimeoutForTesting = 0.08
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in heldRenderCallback = cb }
        coord.triggerRenderForTesting(content: "# Updated", in: webView, fileURL: mdURL)
        let reachedRenderEval = await waitUntil(timeout: 2.0) { heldRenderCallback != nil }
        XCTAssertTrue(reachedRenderEval)

        let renderSettled = await waitUntil(timeout: 1.5) { !coord.isRenderingPositionContentForTesting }
        XCTAssertTrue(renderSettled, "Stalled full render callback must settle via native deadline")
        heldRenderCallback?(.success(true))
    }

    // MARK: - H11-13: Hidden HTML exports reject obsolete preparation and avoid observer leak

    @MainActor
    func testH11_13_HiddenHTMLExportsRejectObsoletePreparationAndAvoidObserverLeak() async throws {
        let dir = try makeTempDir(label: "h11-13")
        let mdURL = dir.appendingPathComponent("export.md")
        try "# Export".write(to: mdURL, atomically: true, encoding: .utf8)

        let (coord, webView, window) = makeCoordinator(for: mdURL, content: "# Export")
        window.orderOut(nil) // Hidden window defers save panel presentation!

        let outURL = dir.appendingPathComponent("exported-b.html")
        var exportCallbacks: [(Result<String, RendererExportFailure>) -> Void] = []
        coord.htmlExportProviderForTesting = { cb in
            exportCallbacks.append(cb)
        }
        var presentedHTML: [String] = []
        coord.htmlSavePanelProviderForTesting = { _, cb in
            cb(outURL)
        }
        coord.htmlFileWriterForTesting = { html, dest, cb in
            XCTAssertEqual(dest, outURL)
            presentedHTML.append(html)
            cb(.success(()))
        }

        // Start exports A and B while window is hidden; complete B BEFORE A!
        coord.handleExportHTML()
        coord.handleExportHTML()
        XCTAssertEqual(exportCallbacks.count, 2)

        exportCallbacks[1](.success("<html>B_LATEST</html>"))
        let bDeferred = await waitUntil(timeout: 2.0) { coord.hasPendingHTMLSavePresentationForTesting }
        XCTAssertTrue(bDeferred)
        let observersAfterB = coord.htmlVisibilityObserverCountForTesting
        XCTAssertGreaterThan(observersAfterB, 0)

        // Now deliver stale A -> MUST be rejected by currentHTMLPrepareID without replacing B or leaking observers!
        exportCallbacks[0](.success("<html>A_STALE</html>"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(coord.htmlVisibilityObserverCountForTesting, observersAfterB, "Stale export A must not leak or duplicate observers")

        // B12-49: Make the window eligible for presentation off-screen without stealing focus and assert EXACTLY ONE write of B's HTML (never stale A)!
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.alphaValue = 0
        window.orderBack(nil)
        NotificationCenter.default.post(name: NSWindow.didExposeNotification, object: window)
        let bWritten = await waitUntil(timeout: 2.0) { presentedHTML.count == 1 }
        XCTAssertTrue(bWritten, "Deferred export B must present save panel and write once window becomes visible")
        XCTAssertEqual(presentedHTML, ["<html>B_LATEST</html>"], "Must write B's exact HTML and never stale A")

        coord.teardown(webView: webView)
        XCTAssertEqual(coord.htmlVisibilityObserverCountForTesting, 0, "Teardown must clean up all visibility observers")
    }

    // MARK: - H11-14: DestinationPublicationQueue resolves off main and prunes completed entries

    @MainActor
    func testH11_14_DestinationPublicationQueueResolvesOffMainAndPrunesIdleState() async throws {
        let dir = try makeTempDir(label: "h11-14")
        let resolverDelay = DispatchSemaphore(value: 0)
        var resolvedOnMainThread = false
        let stateLock = NSLock()
        var resolveCount = 0

        DestinationPublicationQueue.shared.canonicalPathResolverForTesting = { url in
            if Thread.isMainThread {
                stateLock.lock(); resolvedOnMainThread = true; stateLock.unlock()
            }
            _ = resolverDelay.wait(timeout: .now() + 2.0)
            stateLock.lock(); resolveCount += 1; stateLock.unlock()
            return url.path
        }

        let start = Date()
        var completed = 0
        for i in 0..<5 {
            let target = dir.appendingPathComponent("file-\(i).html")
            DestinationPublicationQueue.shared.enqueueConfirmedWrite(to: target) { isSuperseded, done in
                XCTAssertFalse(isSuperseded())
                try? Data("html-\(i)".utf8).write(to: target, options: .atomic)
                stateLock.lock(); completed += 1; stateLock.unlock()
                done()
            }
        }
        // Main actor call must return immediately without blocking on the slow resolver!
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25)

        for _ in 0..<5 { resolverDelay.signal() }
        let drained = await waitUntil(timeout: 2.0) {
            stateLock.lock(); let c = completed; stateLock.unlock()
            return c == 5
                && DestinationPublicationQueue.shared.activeDestinationQueueCountForTesting == 0
                && DestinationPublicationQueue.shared.activeHighWaterCountForTesting == 0
                && DestinationPublicationQueue.shared.inFlightTicketCountForTesting == 0
        }
        XCTAssertTrue(drained, "Completed destinations must release all queue/high-water/ticket entries")
        XCTAssertFalse(resolvedOnMainThread, "Canonical path resolution must never run on the main thread")
        XCTAssertEqual(resolveCount, 5)
    }

    // MARK: - H11-15: Non-timeout CLI failure bounds blocked pre-commit cleanup

    func testH11_15_NonTimeoutCLIFailureBoundsBlockedCleanup() throws {
        let dir = try makeTempDir(label: "h11-15")
        let mdURL = dir.appendingPathComponent("in.md")
        try "# CLI".write(to: mdURL, atomically: true, encoding: .utf8)
        let outPDF = dir.appendingPathComponent("out.pdf")

        let cleanupEntered = DispatchSemaphore(value: 0)
        let releaseCleanup = DispatchSemaphore(value: 0)
        defer { releaseCleanup.signal() }

        let exited = expectation(description: "CLI exits once despite blocked cleanup")
        var exitCodes: [Int32] = []
        let exporter = CLIExporter(
            rawInputURL: mdURL,
            outputURL: outPDF,
            timeoutSeconds: 10.0,
            exitHandler: { code in
                exitCodes.append(code)
                exited.fulfill()
            }
        )
        exporter.timeoutCleanupGraceSecondsForTesting = 0.08
        exporter.installActivePrintForTesting(arbiter: PDFPublicationArbiter()) {
            cleanupEntered.signal()
            _ = releaseCleanup.wait(timeout: .now() + 5.0)
        }

        // Trigger a NON-timeout failure (WebContent crash) while cleanup is blocked!
        let webView = WKWebView(frame: .zero)
        exporter.webViewWebContentProcessDidTerminate(webView)

        XCTAssertEqual(cleanupEntered.wait(timeout: .now() + 1.0), .success)
        wait(for: [exited], timeout: 1.5)
        XCTAssertEqual(exitCodes, [1], "Non-timeout failure must still bound blocked cleanup and exit once")
    }

    // MARK: - H11-16: Overlapping text report saves preserve latest confirmed notes


    // MARK: - H11-18: Unreadable attachment folders and failed corrupt discards surface contextual failures


    // MARK: - H11-19: Material failure report uses one-action route (review: false) with opt-out


    // MARK: - H11-20: Burst of closed material windows releases controllers and bounds archive bytes


    // MARK: - H11-22: Restarted Issue discovery scan replaces obsolete higher disk cursor


    // MARK: - H11-23: Deleting earlier comment triggers boundary rescan without skipping reply


    // MARK: - H11-24: Single Issue with two distinct Incident markers never auto-associates

    @MainActor
    func testH11_24_SingleIssueWithTwoIncidentMarkersNeverAutoAssociates() async throws {
        for reversed in [false, true] {
            let dir = try makeTempDir(label: "h11-24-\(reversed)")
            let file = dir.appendingPathComponent("follow-up.json")
            let idA = UUID()
            let idB = UUID()
            let now = Date(timeIntervalSince1970: 1_700_000_000)

            var seeded = FeedbackFollowUpState()
            seeded.register(incident: idA, date: now)
            seeded.register(incident: idB, date: now.addingTimeInterval(10))
            try seeded.save(to: file)

            let bodyLines = reversed
                ? "Combined report\nIncident: \(idB.uuidString)\nIncident: \(idA.uuidString)"
                : "Combined report\nIncident: \(idA.uuidString)\nIncident: \(idB.uuidString)"
            let escapedBody = bodyLines.replacingOccurrences(of: "\n", with: "\\n")
            R11GitHubURLProtocol.handler = { _ in
                let json = """
                [{"number": 55, "title": "Combined", "body": "\(escapedBody)", "user": {"login": "u"}, "created_at": "2023-11-15T10:00:00Z", "updated_at": "2023-11-15T10:00:00Z"}]
                """
                return (200, [:], Data(json.utf8))
            }

            let session = makeMockSession()
            defer { session.invalidateAndCancel() }
            let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h11-24"), attachmentJobsProvider: { [] })
            ctrl.refresh(force: true)
            let finished = await waitUntil(timeout: 3.0) { !ctrl.isRefreshingForTesting && !ctrl.status.isEmpty }
            XCTAssertTrue(finished)
            await ctrl.waitForPersistenceForTesting()

            XCTAssertTrue(
                ctrl.state.reports.allSatisfy { $0.issue == nil },
                "Neither incident may auto-associate to a multi-incident Issue (reversed=\(reversed))"
            )
        }
    }

    // MARK: - H11-25: Unknown author identity is language-independent and never suppresses replies


    // MARK: - H11-26: Notification submission error records scoped failure and clears on retry


    // MARK: - H11-27, H11-28, H11-29: Quick Look repair split viewer preservation, election pre-read/ledger guard & rollback stage

    func testH11_27_GUIRepairPreservesUnchangedSelfViewerInSplitAssociation() throws {
        let dir = try makeTempDir(label: "h11-27")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app")
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)

        var setterCalls = 0
        let result = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            captureEditors: {
                Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, "com.example.editor") })
            },
            currentEditorProvider: { _ in "com.example.editor" },
            setEditorProvider: { _, _ in setterCalls += 1; return 0 },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .valid([QuickLookRegistration.identifier]),
                    userHasOrdered: .valid(true)
                )
            },
            runner: { _, args in
                if args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)\t1.0\t\(extURL.path)")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(
                    all: "com.example.editor",
                    viewer: "com.xykong.Markdown",
                    editor: "com.example.editor"
                )
            },
            setRoleHandlerProvider: { _, _, _ in setterCalls += 1; return 0 }
        )

        XCTAssertEqual(setterCalls, 0, "Ordinary GUI repair must preserve unchanged split viewer=self with zero setter calls")
        XCTAssertEqual(result.editorVerificationStatus, QuickLookRepairResult.EditorVerificationStatus.preserved)
    }

    func testH11_28_And_H11_29_ElectionReadAndLedgerFailureGuardAndRollbackStage() throws {
        let dir = try makeTempDir(label: "h11-28")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app")
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)

        // 1. Pre-election `pluginkit -m` fails/times out -> MUST NOT run `-e use`!
        var ranUse = false
        let readFailResult = QuickLookRegistration.repair(
            appURL: appURL,
            captureEditors: {
                Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, "com.example.editor") })
            },
            currentEditorProvider: { _ in "com.example.editor" },
            setEditorProvider: { _, _ in 0 },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .valid([QuickLookRegistration.identifier]),
                    userHasOrdered: .valid(true)
                )
            },
            runner: { _, args in
                if args.contains("-m") {
                    return RegistrationCommandResult(status: 124, output: "timed out")
                }
                if args.contains("-e") && args.contains("use") {
                    ranUse = true
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(ranUse, "Repair must not enable extension when pre-election read failed")
        XCTAssertTrue(readFailResult.errors.contains("extension-election-read:124"))
        XCTAssertEqual(readFailResult.failureStage, "extension-election-read")
        XCTAssertEqual(readFailResult.pluginElectionRollbackState, "unknown")

        // 2. Known disabled extension + order failure + rollback failure -> pending state & dedicated allowlisted stage!
        var pluginEnabled = false
        var ignoreAttempted = false
        let rollbackFailResult = QuickLookRegistration.repair(
            appURL: appURL,
            captureEditors: {
                Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, "com.example.editor") })
            },
            currentEditorProvider: { _ in "com.example.editor" },
            setEditorProvider: { _, _ in 0 },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .valid([]),
                    userHasOrdered: .valid(false)
                )
            },
            runner: { exe, args in
                if args.contains("-m") {
                    let prefix = pluginEnabled ? "+" : "-"
                    return RegistrationCommandResult(status: 0, output: "\(prefix) \(QuickLookRegistration.identifier)\t1.0\t\(extURL.path)")
                }
                if args.contains("-e") && args.contains("use") {
                    pluginEnabled = true
                    return RegistrationCommandResult(status: 0, output: "")
                }
                if args.contains("-e") && args.contains("ignore") {
                    ignoreAttempted = true
                    return RegistrationCommandResult(status: 1, output: "ignore failed")
                }
                if exe.hasSuffix("defaults") && args.contains("write") {
                    return RegistrationCommandResult(status: 1, output: "write failed")
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertTrue(ignoreAttempted)
        XCTAssertTrue(rollbackFailResult.errors.contains("extension-election-rollback-failed"))
        XCTAssertEqual(rollbackFailResult.pluginElectionRollbackState, "pending")
        XCTAssertEqual(rollbackFailResult.failureStage, "extension-election-rollback")
        XCTAssertTrue(ErrorIncident.allowedStages.contains("extension-election-rollback"))
    }

    // MARK: - H11-30: Last allowed comments page (10,000) stays readable and preserves other reports


    // MARK: - H11-31: Promotion availability retry preserves original claimID and 600s deadline

    @MainActor
    func testH11_31_PromotionAvailabilityRetryPreservesClaimIDAndExpiresAt600s() async {
        let promoURL = URL(string: "markdownpreview://attribution?code=\(String(repeating: "a", count: 64))")!
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let ctrl = PromotionAttributionController.shared
        ctrl.nowProviderForTesting = { clock }

        var capturedRetries: [(PromotionClaimRequest, () -> Void)] = []
        var confirmedRequests: [PromotionClaimRequest] = []
        var failures: [PromotionClaimError] = []
        var availabilityMode: UsageTelemetry.AvailabilityState = .unavailable

        ctrl.availabilityLookupForTesting = { cb in cb(availabilityMode) }
        ctrl.unavailableAvailabilityPresenterForTesting = { req, retry in
            capturedRetries.append((req, retry))
        }
        ctrl.confirmationHookForTesting = { req, _ in
            confirmedRequests.append(req)
        }
        ctrl.failurePresenterForTesting = { err, _ in
            failures.append(err)
        }

        XCTAssertTrue(ctrl.receive(promoURL))
        let sawFirst = await waitUntil(timeout: 2.0) { capturedRetries.count == 1 }
        XCTAssertTrue(sawFirst)
        let originalReq = capturedRetries[0].0

        // Retry after 300s (still within 600s) -> preserves exact claimID & receivedAt!
        clock = clock.addingTimeInterval(300)
        availabilityMode = .unavailable
        capturedRetries[0].1()
        let sawSecond = await waitUntil(timeout: 2.0) { capturedRetries.count == 2 }
        XCTAssertTrue(sawSecond)
        XCTAssertEqual(capturedRetries[1].0.claimID, originalReq.claimID)
        XCTAssertEqual(capturedRetries[1].0.receivedAt, originalReq.receivedAt)

        // Advance past 600s from ORIGINAL receivedAt and retry -> MUST expire even if availability recovered!
        clock = originalReq.receivedAt.addingTimeInterval(601)
        availabilityMode = .enabled(installationID: UUID().uuidString, disclosed: true)
        capturedRetries[1].1()
        let sawExpired = await waitUntil(timeout: 2.0) { failures.contains(.expired) }
        XCTAssertTrue(sawExpired, "Retry past 600s from original receipt must expire")
        XCTAssertTrue(confirmedRequests.isEmpty)
    }

    // MARK: - H11-33: Quit/history/telemetry failures use allowlisted stages and respect diagnostic opt-out


    // MARK: - H11-34 & B12-50: WindowAccessor.stopMonitoring invalidates only its owned frame version across all delays

    @MainActor
    func testH11_34_StopMonitoringInvalidatesOnlyOwnedFrameVersion() async {
        defer { WindowAccessor.delayedFrameSchedulerForTesting = nil }
        var scheduled: [(owner: String, delay: TimeInterval, work: () -> Void)] = []
        var activeOwner = "A"
        WindowAccessor.delayedFrameSchedulerForTesting = { delay, work in
            scheduled.append((activeOwner, delay, work))
        }

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 600, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let visible = [NSRect(x: 0, y: 0, width: 1440, height: 900)]
        let targetFrameA = NSRect(x: 120, y: 120, width: 640, height: 520)
        WindowAccessor.applyFrameApplications(
            to: window,
            targetFrame: targetFrameA,
            visibleFrames: visible,
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in false }
        )
        let coordA = WindowAccessor.Coordinator()
        coordA.monitor(window: window, startupPhase: .applyingDefault)
        let delaysA = scheduled.filter { $0.owner == "A" }.map(\.delay)
        XCTAssertGreaterThanOrEqual(delaysA.count, 2, "Expected both 0.20s and 0.80s delayed callbacks for owner A")

        // Introduce newer owner B BEFORE stopping old coordinator A!
        activeOwner = "B"
        let targetFrameB = NSRect(x: 340, y: 260, width: 720, height: 560)
        WindowAccessor.applyFrameApplications(
            to: window,
            targetFrame: targetFrameB,
            visibleFrames: visible,
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in false }
        )
        let coordB = WindowAccessor.Coordinator()
        coordB.monitor(window: window, startupPhase: .applyingDefault)
        defer { coordB.stopMonitoring() }
        let delaysB = scheduled.filter { $0.owner == "B" }.map(\.delay)
        XCTAssertGreaterThanOrEqual(delaysB.count, 2, "Expected both 0.20s and 0.80s delayed callbacks for owner B")

        // Stop OLD coordinator A -> must invalidate ONLY A's callbacks, NEVER B's newer frame version!
        coordA.stopMonitoring()

        // Perturb window temporarily so B's delayed reapplications must actively restore targetFrameB,
        // while A's delayed reapplications must be ignored!
        window.setFrame(NSRect(x: 50, y: 50, width: 500, height: 420), display: false)
        for item in scheduled where item.owner == "A" {
            item.work()
        }
        XCTAssertNotEqual(window.frame.origin.x, targetFrameA.origin.x, "Cancelled owner A callbacks must not restore targetFrameA")
        XCTAssertNotEqual(window.frame.width, targetFrameA.width, "Cancelled owner A callbacks must not restore targetFrameA width")

        // Drive BOTH delayed callbacks (0.20s and 0.80s) of newer owner B -> full frame must restore to targetFrameB!
        for item in scheduled where item.owner == "B" {
            item.work()
        }
        XCTAssertEqual(window.frame.origin.x, targetFrameB.origin.x, accuracy: 2.0)
        XCTAssertEqual(window.frame.origin.y, targetFrameB.origin.y, accuracy: 2.0)
        XCTAssertEqual(window.frame.size.width, targetFrameB.size.width, accuracy: 2.0)
        XCTAssertEqual(window.frame.size.height, targetFrameB.size.height, accuracy: 2.0)
    }

    // MARK: - H11-35: Failed explicit position handoff surfaces Find or Retry

    @MainActor
    func testH11_35_FailedExplicitPositionHandoffSurfacesFindAndRetry() async throws {
        let dir = try makeTempDir(label: "h11-35")
        let mdURL = dir.appendingPathComponent("pos.md")
        try "# Top".write(to: mdURL, atomically: true, encoding: .utf8)

        let (coord, webView, _window) = makeCoordinator(for: mdURL, content: "# Top")
        _ = _window

        // 1. Missing heading/line (`false` result) -> contextual notice offering Find!
        coord.positionNavigatorForTesting = { _, cb in cb(.success(false)) }
        DocumentPositionStore.shared.set(.anchor("missing-heading"), for: mdURL)
        coord.applyPendingPosition(in: webView, for: mdURL)
        let sawNotFound = await waitUntil(timeout: 1.5) {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains(where: { $0.failureKind == .search })
        }
        XCTAssertTrue(sawNotFound, "Missing heading/line must attach contextual Find notice")

        // Clear notice before transport error case.
        webView.subviews.compactMap { $0 as? IncidentNotice }.forEach { $0.removeFromSuperview() }

        // 2. Transport error -> contextual notice attached with Retry action!
        coord.positionNavigatorForTesting = { _, cb in
            cb(.failure(NSError(domain: "WKErrorDomain", code: 5)))
        }
        DocumentPositionStore.shared.set(.anchor("valid-heading"), for: mdURL)
        coord.applyPendingPosition(in: webView, for: mdURL)
        let sawTransportErr = await waitUntil(timeout: 1.5) {
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains(where: { $0.failureKind == .search })
        }
        XCTAssertTrue(sawTransportErr, "Position transport failure must attach contextual retry notice")
    }

    // MARK: - H11-36: Invalid Quick Look CLI args preserve mode and emit localized report path

    func testH11_36_InvalidQuickLookCLIArgumentsPreserveModeAndEmitLocalizedReport() {
        let p1 = CLIArgumentRouter.parse(["FluxMarkdown", "--quicklook-self-test", "--probe-token", "not-a-uuid"])
        if case .invalid(let msg, let mode) = p1 {
            XCTAssertEqual(mode, "--quicklook-self-test")
            XCTAssertFalse(msg.isEmpty)
            let output = CLIErrorGuidance.formatInvalidInvocation(message: msg, mode: mode, languagePreference: "zh-Hans")
            XCTAssertTrue(output.contains("https://github.com/xykong/flux-markdown/issues/new"))
            XCTAssertTrue(output.contains("Stage: self-test-validate-arguments"))
        } else {
            XCTFail("Expected .invalid with mode --quicklook-self-test, got \(p1)")
        }

        let p2 = CLIArgumentRouter.parse(["FluxMarkdown", "--repair-quicklook", "--editor-state"])
        if case .invalid(let msg, let mode) = p2 {
            XCTAssertEqual(mode, "--repair-quicklook")
            let output = CLIErrorGuidance.formatInvalidInvocation(message: msg, mode: mode, languagePreference: "de")
            XCTAssertTrue(output.contains("https://github.com/xykong/flux-markdown/issues/new"))
        } else {
            XCTFail("Expected .invalid with mode --repair-quicklook, got \(p2)")
        }
    }

    // MARK: - H11-37: Material window updates localization & layout direction in place while keeping edits


    // MARK: - H11-38: Notification permission retry clears prior error and cross-locale denial status


    // MARK: - H11-39 & H17-40: Telemetry loading view shows loading indicator with zero toggles, then enabled Off toggle

    @MainActor
    func testH11_39_TelemetryLoadingViewShowsLoadingIndicatorInsteadOfOffToggle() throws {
        func collectSubviews(in root: NSView) -> [NSView] {
            var all = [root]
            for sub in root.subviews { all.append(contentsOf: collectSubviews(in: sub)) }
            return all
        }
        func renderOffscreen(_ view: NSView) {
            view.layoutSubtreeIfNeeded()
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
            }
        }
        func focusableOrToggleViews(in views: [NSView]) -> [NSView] {
            views.filter { view in
                if view is NSSwitch { return true }
                if let btn = view as? NSButton {
                    let localizedTitle = NSLocalizedString("Share Usage Statistics", comment: "Telemetry setting")
                    return btn.accessibilityIdentifier() == "usage-telemetry-toggle"
                        || btn.title == localizedTitle
                        || btn.accessibilityRole() == .checkBox
                }
                return String(describing: type(of: view)).contains("FocusRingView")
            }
        }

        // Drive the REAL live `.loading -> .resolved(.disabled)` transition on the SAME NSHostingView
        // using an isolated gated UsageTelemetry store!
        let telemetryDir = isolation.rootDirectory.appendingPathComponent("h17-40-telemetry", isDirectory: true)
        let telemetry = UsageTelemetry(directory: telemetryDir)
        let seeded = expectation(description: "seeded disabled telemetry")
        telemetry.setEnabledAsync(false) { ok in
            XCTAssertTrue(ok)
            seeded.fulfill()
        }
        wait(for: [seeded], timeout: 3.0)

        let releaseRead = DispatchSemaphore(value: 0)
        let readLock = NSLock()
        var readStarted = false
        defer { releaseRead.signal() }
        telemetry.beforeSnapshotReadForTesting = {
            readLock.lock()
            let first = !readStarted
            readStarted = true
            readLock.unlock()
            if first {
                _ = releaseRead.wait(timeout: .now() + 5)
            }
        }

        let localizedTitle = NSLocalizedString("Share Usage Statistics", comment: "Telemetry setting")
        let initialContract = UsageTelemetrySetting.renderedControlState(for: .loading, isUpdating: false)
        XCTAssertEqual(
            initialContract,
            .loading(
                indicatorIdentifier: "usage-telemetry-loading-indicator",
                rowIdentifier: "usage-telemetry-loading-row",
                label: localizedTitle,
                status: NSLocalizedString("Checking usage statistics preference…", comment: "Telemetry loading status")
            )
        )

        var observedStates: [UsageTelemetrySetting.RenderedControlState] = []
        let offscreenWin = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 420, height: 260),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        offscreenWin.alphaValue = 0
        offscreenWin.ignoresMouseEvents = true
        defer { offscreenWin.orderOut(nil) }
        let host = NSHostingView(rootView: UsageTelemetrySetting(
            telemetry: telemetry,
            initialLoadState: .loading,
            onRenderedStateChangedForTesting: { observedStates.append($0) }
        ))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 260)
        offscreenWin.contentView = host
        offscreenWin.orderBack(nil)
        renderOffscreen(host)

        func collectAccessibilityNodes(from root: AnyObject) -> [NSAccessibilityProtocol] {
            var visited = Set<ObjectIdentifier>()
            var result: [NSAccessibilityProtocol] = []
            func walk(_ obj: AnyObject) {
                let id = ObjectIdentifier(obj)
                guard visited.insert(id).inserted else { return }
                if let ax = obj as? NSAccessibilityProtocol {
                    result.append(ax)
                    for child in (ax.accessibilityChildren() ?? []) {
                        walk(child as AnyObject)
                    }
                    for child in (ax.accessibilityChildrenInNavigationOrder() ?? []) {
                        walk(child as AnyObject)
                    }
                }
            }
            walk(root)
            return result
        }
        func accessibilityToggleNodes(in root: NSView, title: String) -> [NSAccessibilityProtocol] {
            collectAccessibilityNodes(from: root).filter { node in
                let id = node.accessibilityIdentifier()
                let role = node.accessibilityRole()
                let label = node.accessibilityLabel() ?? ""
                let axTitle = node.accessibilityTitle() ?? ""
                return id == "usage-telemetry-toggle"
                    || (role == .checkBox && (axTitle == title || label == title))
            }
        }

        // While loading: exactly 1 NSProgressIndicator and zero toggle/checkbox controls
        // in both the AppKit view tree and Accessibility hierarchy.
        let loadingViews = collectSubviews(in: host)
        let loadingToggles = loadingViews.filter { view in
            if view is NSSwitch { return true }
            if let btn = view as? NSButton {
                return btn.accessibilityIdentifier() == "usage-telemetry-toggle"
                    || btn.title == localizedTitle
                    || btn.accessibilityRole() == .checkBox
            }
            return false
        }
        let loadingFocusable = focusableOrToggleViews(in: loadingViews)
        let loadingAXToggles = accessibilityToggleNodes(in: host, title: localizedTitle)
        XCTAssertEqual(loadingViews.filter { $0 is NSProgressIndicator }.count, 1,
                       "Loading state must render exactly one ProgressView indicator")
        XCTAssertEqual(loadingToggles.count, 0,
                       "Loading state must render ZERO toggle/checkbox controls before preference load finishes")
        XCTAssertEqual(loadingAXToggles.count, 0,
                       "Loading state must expose ZERO accessibility toggle controls before preference load finishes")
        XCTAssertLessThanOrEqual(loadingFocusable.count, 1,
                                 "Loading state may only host the static DisclosureGroup control before load finishes")

        // Release the telemetry preference read -> live transition on the SAME host!
        releaseRead.signal()
        let deadline = Date().addingTimeInterval(3.0)
        var resolvedViews: [NSView] = []
        var resolvedAXToggles: [NSAccessibilityProtocol] = []
        var resolvedFocusable: [NSView] = []
        while Date() < deadline {
            renderOffscreen(host)
            resolvedViews = collectSubviews(in: host)
            resolvedAXToggles = accessibilityToggleNodes(in: host, title: localizedTitle)
            resolvedFocusable = focusableOrToggleViews(in: resolvedViews)
            let indicatorGone = resolvedViews.filter({ $0 is NSProgressIndicator }).isEmpty
            let toggleMounted = !resolvedAXToggles.isEmpty || resolvedFocusable.count >= loadingFocusable.count + 1
            if !observedStates.isEmpty && indicatorGone && toggleMounted {
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        // After transition on the SAME host: 0 indicators + live enabled Off toggle mounted!
        XCTAssertEqual(resolvedViews.filter { $0 is NSProgressIndicator }.count, 0,
                       "Resolved disabled state must remove the loading ProgressView")
        XCTAssertEqual(
            observedStates.last,
            .toggle(identifier: "usage-telemetry-toggle", label: localizedTitle, isOn: false, isEnabled: true),
            "Resolved disabled state must render an enabled, Off, correctly labeled usage-telemetry-toggle"
        )
        let mountedViaAX = !resolvedAXToggles.isEmpty
        let mountedViaSubviews = resolvedFocusable.count == loadingFocusable.count + 1
        XCTAssertTrue(
            mountedViaAX || mountedViaSubviews,
            "Resolved disabled state must mount an enabled toggle control in the host view or accessibility hierarchy"
        )
        if let axToggle = resolvedAXToggles.first {
            XCTAssertTrue(axToggle.isAccessibilityEnabled(),
                          "Resolved disabled toggle must be enabled in the accessibility hierarchy")
            if let num = axToggle.accessibilityValue() as? NSNumber {
                XCTAssertEqual(num.intValue, 0, "Resolved disabled toggle value must be Off (0)")
            }
        }
        // Also confirm the resolved-enabled and unavailable contracts stay distinct from loading.
        XCTAssertEqual(
            UsageTelemetrySetting.renderedControlState(
                for: .resolved(.enabled(installationID: "test-install-id", disclosed: true)),
                isUpdating: false
            ),
            .toggle(identifier: "usage-telemetry-toggle", label: localizedTitle, isOn: true, isEnabled: true)
        )
        XCTAssertEqual(
            UsageTelemetrySetting.renderedControlState(for: .resolved(.disabled), isUpdating: true),
            .toggle(identifier: "usage-telemetry-toggle", label: localizedTitle, isOn: false, isEnabled: false)
        )
        XCTAssertEqual(
            UsageTelemetrySetting.renderedControlState(for: .resolved(.unavailable), isUpdating: false),
            .unavailable(label: localizedTitle, isUpdating: false)
        )
    }
}
