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
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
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

    @MainActor
    func testH11_01_ResetDiagnosticsPropagatesToMaterialWindowWithExplicitInclusion() {
        let store = GeneralFeedbackDraftStore()
        _ = store.applyGeneratedDiagnostics("## Generated v1")
        // Toggle diagnostics off and back on to establish explicit inclusion choice.
        store.includeDiagnostics = false
        store.includeDiagnostics = true
        // Edit diagnostic text to include a distinctive removed line.
        store.diagnostics = "## Generated v1\nSECRET_REMOVED_LINE"

        let parentDraft = store.makeMaterialDraft()
        XCTAssertTrue(parentDraft.explicitDiagnosticsChoice)
        XCTAssertEqual(parentDraft.customDiagnostics, "## Generated v1\nSECRET_REMOVED_LINE")

        let material = FeedbackMaterialWindow(parentDraft)
        material.loadWindow()
        XCTAssertTrue(material.draft.includeDiagnostics)
        XCTAssertEqual(material.draft.customDiagnostics, "## Generated v1\nSECRET_REMOVED_LINE")

        // Reset Diagnostics in parent -> apply fresh generated text without the secret line.
        _ = store.applyGeneratedDiagnostics("## Generated v2 clean")
        let refreshedParentDraft = store.makeMaterialDraft()
        XCTAssertGreaterThan(refreshedParentDraft.diagnosticsContentRevision, parentDraft.diagnosticsContentRevision)
        material.sync(from: refreshedParentDraft)

        XCTAssertEqual(material.draft.customDiagnostics, "## Generated v2 clean")
        XCTAssertFalse(material.draft.customDiagnostics?.contains("SECRET_REMOVED_LINE") ?? false)
        XCTAssertTrue(material.draft.includeDiagnostics)

        // Newer local opt-out in child must still be preserved when parent later updates diagnostic text.
        material.setIncludeDiagnosticsForTesting(false)
        _ = store.applyGeneratedDiagnostics("## Generated v3")
        material.sync(from: store.makeMaterialDraft())
        XCTAssertFalse(material.draft.includeDiagnostics, "Newer local opt-out in child must survive parent text regeneration")
        XCTAssertEqual(material.draft.customDiagnostics, "## Generated v3")
    }

    // MARK: - H11-02: Obsolete ZIP cannot overwrite newer selection + Show ZIP verifies digest

    @MainActor
    func testH11_02_ObsoleteZIPCannotOverwriteNewerSelectionAndShowZIPVerifiesDigest() async throws {
        let dir = try makeTempDir(label: "h11-02")
        let destURL = dir.appendingPathComponent("repro.zip")
        let draft = IncidentDraft(ErrorFeedback.capture(.general, stage: "h11-02"))
        draft.customDiagnostics = "DIAGNOSTIC_A"
        let material = FeedbackMaterialWindow(draft)
        material.loadWindow()
        material.setSourceTextForTesting("# Sample")

        let aEntered = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }
        let writeCountLock = NSLock()
        var writeOrder: [String] = []

        material.zipWriterForTesting = { package, url, isCancelled, beginCommit in
            let hasDiag = package.entries.contains(where: { $0.name == "diagnostics.txt" && !$0.data.isEmpty })
            let label = hasDiag ? "A_WITH_DIAG" : "B_NO_DIAG"
            guard !isCancelled() else { throw CancellationError() }
            if hasDiag {
                guard beginCommit() else { throw CancellationError() }
                aEntered.signal()
                _ = releaseA.wait(timeout: .now() + 5.0)
            } else {
                guard beginCommit() else { throw CancellationError() }
            }
            writeCountLock.lock()
            writeOrder.append(label)
            writeCountLock.unlock()
            try Data(label.utf8).write(to: url, options: .atomic)
        }

        let pkgA = try FeedbackReproduction.prepare(
            source: "# Sample",
            mode: "sample",
            diagnostics: "DIAGNOSTIC_A",
            incident: draft.incident.id,
            originalURL: nil,
            resources: []
        )
        material.writePackageAsync(to: destURL, package: pkgA, expectedSelectionRevision: material.resourceSelectionRevisionForTesting)
        XCTAssertEqual(aEntered.wait(timeout: .now() + 2.0), .success)

        // Toggle diagnostics OFF while A is already committing -> A stays owned; B queues behind A on the destination!
        material.setIncludeDiagnosticsForTesting(false)
        let pkgB = try FeedbackReproduction.prepare(
            source: "# Sample",
            mode: "sample",
            diagnostics: "",
            incident: draft.incident.id,
            originalURL: nil,
            resources: []
        )
        material.writePackageAsync(to: destURL, package: pkgB, expectedSelectionRevision: material.resourceSelectionRevisionForTesting)
        releaseA.signal()

        let finished = await waitUntil(timeout: 3.0) {
            (try? String(contentsOf: destURL, encoding: .utf8)) == "B_NO_DIAG"
                && material.packageURLForTesting == destURL
        }
        XCTAssertTrue(finished, "Newer selection B must win on disk after A finishes")
        XCTAssertEqual(try String(contentsOf: destURL, encoding: .utf8), "B_NO_DIAG")
        XCTAssertEqual(writeOrder, ["A_WITH_DIAG", "B_NO_DIAG"])

        // Verify Show ZIP reveals matching bytes, then rejects externally altered bytes.
        var revealed: [URL] = []
        material.fileRevealerForTesting = { revealed.append($0) }
        material.clickShowZIPForTesting()
        let didReveal = await waitUntil(timeout: 2.0) { revealed.count == 1 }
        XCTAssertTrue(didReveal)

        // Mutate the file externally -> Show ZIP MUST refuse to reveal stale/altered bytes.
        try Data("TAMPERED_OLD_ZIP".utf8).write(to: destURL, options: .atomic)
        material.clickShowZIPForTesting()
        let rejected = await waitUntil(timeout: 2.0) {
            material.packageURLForTesting == nil
                && material.statusTextForTesting == ErrorFeedback.text("The saved ZIP file changed or is no longer available. Save a new ZIP before revealing it.")
        }
        XCTAssertTrue(rejected)
        XCTAssertEqual(revealed.count, 1)
    }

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

    @MainActor
    func testH11_07_QuitFlushesAcceptedRefreshRepliesWhileSecondRequestSuspended() async throws {
        let dir = try makeTempDir(label: "h11-07")
        let file = dir.appendingPathComponent("follow-up.json")
        let id1 = UUID()
        let id2 = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var initial = FeedbackFollowUpState()
        initial.register(incident: id1, date: baseDate)
        initial.register(incident: id2, date: baseDate)
        try initial.associate(incident: id1, candidates: [FeedbackIssue(number: 10, title: "Issue 10", body: "", author: "user1", createdAt: baseDate)], manual: true)
        try initial.associate(incident: id2, candidates: [FeedbackIssue(number: 20, title: "Issue 20", body: "", author: "user1", createdAt: baseDate)], manual: true)
        try initial.save(to: file)

        let flagLock = NSLock()
        var secondEntered = false
        let releaseSecond = DispatchSemaphore(value: 0)
        defer { releaseSecond.signal() }

        R11GitHubURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/issues/10/comments") {
                let json = """
                [{"id": 1001, "user": {"login": "maintainer"}, "body": "First reply", "created_at": "2023-11-15T10:00:00Z"}]
                """
                return (200, [:], Data(json.utf8))
            }
            if path.contains("/issues/20/comments") {
                flagLock.lock(); secondEntered = true; flagLock.unlock()
                _ = releaseSecond.wait(timeout: .now() + 10.0)
                return (200, [:], Data("[]".utf8))
            }
            return (200, [:], Data("[]".utf8))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h11-07"), attachmentJobsProvider: { [] })
        ctrl.refresh(force: true)

        // Wait asynchronously (without blocking @MainActor!) until request #20 is suspended.
        let enteredSecond = await waitUntil(timeout: 3.0) {
            flagLock.lock(); let entered = secondEntered; flagLock.unlock()
            return entered && ctrl.hasUnsavedSessionChanges && ctrl.hasPendingTerminationPersistence && ctrl.state.unread.count == 1
        }
        XCTAssertTrue(enteredSecond, "Accepted reply from issue #10 must immediately mark session dirty before issue #20 finishes")

        // Flush for termination WITHOUT releasing suspended request #20!
        var flushedOK: Bool?
        ctrl.flushPendingPersistenceForTermination(timeout: 2.0) { ok in
            flushedOK = ok
        }
        let settled = await waitUntil(timeout: 2.5) { flushedOK != nil }
        XCTAssertTrue(settled)
        XCTAssertEqual(flushedOK, true)

        // Reload persisted file from disk -> reply #1001 MUST be durably persisted!
        let reloaded = try FeedbackFollowUpState.load(from: file)
        XCTAssertEqual(reloaded.unread.map(\.reply.id), [1001])
    }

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

    @MainActor
    func testH11_16_OverlappingTextReportSavesPreserveLatestNotesAndFlagEarlierSnapshot() async throws {
        let dir = try makeTempDir(label: "h11-16")
        let reportURL = dir.appendingPathComponent("report.txt")
        let store = GeneralFeedbackDraftStore()
        store.notes = "NOTES_A"

        let aStarted = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }

        var aOutcome: (saved: Bool, savedCurrentRevision: Bool)?
        store.saveReportAsyncDetailed(
            to: reportURL,
            writer: { text, url in
                aStarted.signal()
                _ = releaseA.wait(timeout: .now() + 5.0)
                try text.write(to: url, atomically: true, encoding: .utf8)
            },
            completion: { saved, current in aOutcome = (saved, current) }
        )
        XCTAssertEqual(aStarted.wait(timeout: .now() + 2.0), .success)

        // Edit to B and save again to the same destination!
        store.notes = "NOTES_B_LATEST"
        var bOutcome: (saved: Bool, savedCurrentRevision: Bool)?
        store.saveReportAsyncDetailed(
            to: reportURL,
            writer: { text, url in try text.write(to: url, atomically: true, encoding: .utf8) },
            completion: { saved, current in bOutcome = (saved, current) }
        )
        releaseA.signal()

        let bothDone = await waitUntil(timeout: 3.0) { aOutcome != nil && bOutcome != nil }
        XCTAssertTrue(bothDone)
        XCTAssertEqual(bOutcome?.saved, true)
        XCTAssertEqual(bOutcome?.savedCurrentRevision, true)
        let finalText = try String(contentsOf: reportURL, encoding: .utf8)
        XCTAssertTrue(finalText.contains("NOTES_B_LATEST"), "Latest confirmed notes B must be on disk")
        XCTAssertFalse(finalText.contains("NOTES_A"))
        XCTAssertEqual(store.status, ErrorFeedback.text("Report saved."))

        // Verify saving A then editing to C (without re-saving) flags earlier-snapshot status.
        let reportURL2 = dir.appendingPathComponent("report2.txt")
        let cStarted = DispatchSemaphore(value: 0)
        let releaseC = DispatchSemaphore(value: 0)
        defer { releaseC.signal() }
        var cOutcome: (saved: Bool, savedCurrentRevision: Bool)?
        store.saveReportAsyncDetailed(
            to: reportURL2,
            writer: { text, url in
                cStarted.signal()
                _ = releaseC.wait(timeout: .now() + 5.0)
                try text.write(to: url, atomically: true, encoding: .utf8)
            },
            completion: { saved, current in cOutcome = (saved, current) }
        )
        XCTAssertEqual(cStarted.wait(timeout: .now() + 2.0), .success)
        store.notes = "NOTES_C_UNSAVED_EDIT"
        releaseC.signal()
        let cDone = await waitUntil(timeout: 2.0) { cOutcome != nil }
        XCTAssertTrue(cDone)
        XCTAssertEqual(cOutcome?.saved, true)
        XCTAssertEqual(cOutcome?.savedCurrentRevision, false)
        XCTAssertEqual(
            store.status,
            ErrorFeedback.text("Saved an earlier snapshot of your report. Save again to include your latest edits.")
        )
    }

    // MARK: - H11-18: Unreadable attachment folders and failed corrupt discards surface contextual failures

    @MainActor
    func testH11_18_PerFolderUnreadableAndDiscardFailuresExposeContextualReporting() async throws {
        let dir = try makeTempDir(label: "h11-18")
        let file = dir.appendingPathComponent("follow-up.json")
        let unreadableID = UUID()
        let corruptID = UUID()
        var currentScan = FeedbackAttachmentMetadataScanResult(
            jobs: [],
            unreadableIncidentIDs: [unreadableID],
            corruptIncidentIDs: [corruptID]
        )

        let ctrl = FeedbackFollowUpController(
            file: file,
            defaults: makeIsolatedDefaults(label: "h11-18"),
            attachmentScanProvider: { currentScan }
        )
        XCTAssertNotNil(ctrl.scopedFailures[.attachmentUnreadable(unreadableID)], "Unreadable folder must have contextual failure banner")

        // Force corrupt folder discard to fail via unreadable job.json.
        let attachDir = dir.appendingPathComponent("attachments", isDirectory: true)
        let corruptDir = attachDir.appendingPathComponent(corruptID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let metaFile = corruptDir.appendingPathComponent("job.json")
        try Data("{corrupt".utf8).write(to: metaFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: metaFile.path)
        FeedbackAttachmentJob.directoryOverride = attachDir
        ctrl.confirmCorruptDiscardForTesting = { true }

        ctrl.discardCorruptAttachmentFolder(corruptID)
        let recordedDiscardFailure = await waitUntil(timeout: 2.0) {
            ctrl.scopedFailures[.attachmentDiscard(corruptID)] != nil
        }
        XCTAssertTrue(recordedDiscardFailure, "Failed corrupt discard must record scoped contextual failure")

        // Recovery scan clears both failures.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metaFile.path)
        currentScan = FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: [])
        ctrl.reloadAttachmentJobs()
        let cleared = await waitUntil(timeout: 2.0) {
            ctrl.scopedFailures[.attachmentUnreadable(unreadableID)] == nil
                && ctrl.scopedFailures[.attachmentDiscard(corruptID)] == nil
        }
        XCTAssertTrue(cleared)
    }

    // MARK: - H11-19: Material failure report uses one-action route (review: false) with opt-out

    @MainActor
    func testH11_19_MaterialFailureReportUsesOneActionRouteWithOptOut() {
        let draft = IncidentDraft(ErrorFeedback.capture(.general, stage: "h11-19"))
        let material = FeedbackMaterialWindow(draft)
        material.loadWindow()

        var explicitReviewCalls = 0
        var failureCalls: [(draft: IncidentDraft, review: Bool)] = []
        material.reportHandler = { _ in explicitReviewCalls += 1 }
        material.failureReportHandler = { d, review in failureCalls.append((d, review)) }

        material.recordOperationFailureForTesting(ErrorFeedback.capture(.general, stage: "material-package"))
        material.setFailureDiagnosticsIncludedForTesting(false)
        material.clickReportFailureForTesting()

        XCTAssertEqual(explicitReviewCalls, 0, "Failure report must not route through compulsory material reviewHandler")
        XCTAssertEqual(failureCalls.count, 1)
        XCTAssertEqual(failureCalls[0].review, false, "Failure report must use one-action route (review: false)")
        XCTAssertFalse(failureCalls[0].draft.includeDiagnostics, "Failure diagnostic opt-out must apply to the frozen failure draft")
        XCTAssertNil(failureCalls[0].draft.materialContext)

        // Optional Review Feedback… button opens review mode (review: true).
        material.clickReviewFailureForTesting()
        XCTAssertEqual(failureCalls.count, 2)
        XCTAssertEqual(failureCalls[1].review, true)
    }

    // MARK: - H11-20: Burst of closed material windows releases controllers and bounds archive bytes

    @MainActor
    func testH11_20_ClosedMaterialControllersReleasedAndPreservedArchiveBounded() {
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        var windows: [FeedbackMaterialWindow] = []
        for _ in 0..<25 {
            let draft = IncidentDraft(ErrorFeedback.capture(.general, stage: "h11-20"))
            let win = FeedbackMaterialWindow(draft)
            win.loadWindow()
            win.setSourceTextForTesting(String(repeating: "x", count: 1_500_000))
            FeedbackMaterialWindow.registerRetainedForTesting(win)
            windows.append(win)
        }
        XCTAssertEqual(FeedbackMaterialWindow.retainedCountForTesting, 25)

        for win in windows {
            win.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win.window))
        }
        XCTAssertEqual(FeedbackMaterialWindow.retainedCountForTesting, 0, "Closing windows must immediately release retained controllers")
        XCTAssertLessThanOrEqual(FeedbackMaterialWindow.preservedStateCountForTesting, 64)
        XCTAssertLessThanOrEqual(
            FeedbackMaterialWindow.preservedTotalBytesForTesting,
            24 * 1024 * 1024,
            "Preserved archive must respect 24 MiB byte budget"
        )
    }

    // MARK: - H11-22: Restarted Issue discovery scan replaces obsolete higher disk cursor

    @MainActor
    func testH11_22_RestartedDiscoveryScanReplacesObsoleteDiskCursor() async throws {
        let dir = try makeTempDir(label: "h11-22")
        let file = dir.appendingPathComponent("follow-up.json")
        let id = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let sinceISO = ISO8601DateFormatter().string(from: baseDate.addingTimeInterval(-300))

        var seeded = FeedbackFollowUpState()
        seeded.register(incident: id, date: baseDate)
        seeded.updateDiscoveryProgress(
            incident: id,
            progress: FeedbackDiscoveryProgress(
                sinceISO: sinceISO,
                nextPage: 3,
                matchedIssues: [],
                ambiguous: false,
                overLimit: false,
                firstIssueNumber: 900,
                firstIssueUpdatedAt: "2023-11-15T10:00:00Z",
                scanGeneration: 1
            )
        )
        try seeded.save(to: file)

        R11GitHubURLProtocol.handler = { req in
            let page = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "page" })?.value
            if page == "1" {
                let json = """
                [{"number": 950, "title": "New head", "body": "unrelated", "user": {"login": "u"}, "created_at": "2023-11-15T11:00:00Z", "updated_at": "2023-11-15T11:05:00Z"}]
                """
                return (200, ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues?page=2>; rel=\"next\""], Data(json.utf8))
            }
            return (200, [:], Data("[]".utf8))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h11-22"), attachmentJobsProvider: { [] })
        ctrl.discoveryMaxPagesPerBatchForTesting = 1
        ctrl.refresh(force: true)

        let updated = await waitUntil(timeout: 3.0) {
            ctrl.state.reports.first?.discoveryProgress?.firstIssueNumber == 950
        }
        XCTAssertTrue(updated)
        await ctrl.waitForPersistenceForTesting()

        let reloaded = try FeedbackFollowUpState.load(from: file)
        let dp = try XCTUnwrap(reloaded.reports.first?.discoveryProgress)
        XCTAssertEqual(dp.nextPage, 2, "Restarted scan at page 2 must replace obsolete disk page 3")
        XCTAssertEqual(dp.firstIssueNumber, 950)
        XCTAssertEqual(dp.effectiveScanGeneration, 2)
    }

    // MARK: - H11-23: Deleting earlier comment triggers boundary rescan without skipping reply

    @MainActor
    func testH11_23_DeletingEarlierCommentRescansAndNeverSkipsShiftedReply() async throws {
        let dir = try makeTempDir(label: "h11-23")
        let file = dir.appendingPathComponent("follow-up.json")
        let id = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        var seeded = FeedbackFollowUpState()
        seeded.register(incident: id, date: baseDate)
        try seeded.associate(
            incident: id,
            candidates: [FeedbackIssue(number: 77, title: "Paged", body: "", author: "reporter", createdAt: baseDate)],
            manual: true
        )
        try seeded.save(to: file)

        let iso = ISO8601DateFormatter()
        var deletedComment1 = false
        let makeCommentJSON: (Int64) -> String = { cid in
            let ts = iso.string(from: baseDate.addingTimeInterval(Double(cid) * 60))
            return """
            {"id": \(cid), "user": {"login": "dev"}, "body": "reply-\(cid)", "created_at": "\(ts)"}
            """
        }

        R11GitHubURLProtocol.handler = { req in
            let page = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "page" })?.value ?? "1"
            let allIDs: [Int64] = deletedComment1 ? Array(2...102) : Array(1...102)
            let slice = page == "1" ? Array(allIDs.prefix(100)) : Array(allIDs.dropFirst(100))
            let body = "[" + slice.map(makeCommentJSON).joined(separator: ",") + "]"
            let headers = (page == "1" && allIDs.count > 100)
                ? ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues/77/comments?page=2>; rel=\"next\""]
                : [:]
            return (200, headers, Data(body.utf8))
        }

        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h11-23"), attachmentJobsProvider: { [] })
        ctrl.commentMaxPagesPerBatchForTesting = 1

        // Pass 1: reads comments 1..100, stores nextPage = 2 and boundary lastPageLastCommentID = 100.
        ctrl.refresh(force: true)
        let pass1Done = await waitUntil(timeout: 3.0) {
            ctrl.state.reports.first?.commentCursor?.nextPage == 2 && !ctrl.isRefreshingForTesting
        }
        XCTAssertTrue(pass1Done)
        await ctrl.waitForPersistenceForTesting()
        XCTAssertEqual(ctrl.state.reports.first?.commentCursor?.lastPageLastCommentID, 100)

        // Delete comment 1 so comment 101 shifts from page 2 onto page 1!
        deletedComment1 = true

        // Pass 2: probes page 1, sees last ID 101 != 100 -> rescans page 1, captures 101, updates boundary to 101!
        ctrl.refresh(force: true)
        let pass2Done = await waitUntil(timeout: 3.0) {
            ctrl.state.reports.first?.commentCursor?.lastPageLastCommentID == 101 && !ctrl.isRefreshingForTesting
        }
        XCTAssertTrue(pass2Done)
        await ctrl.waitForPersistenceForTesting()
        XCTAssertTrue(ctrl.state.unread.contains(where: { $0.reply.id == 101 }), "Shifted reply 101 must be captured on boundary-mismatch rescan")

        // Pass 3: probes page 1 (101 == 101), reads page 2 (102) -> clears cursor and keeps BOTH 101 & 102 unread!
        ctrl.refresh(force: true)
        let pass3Done = await waitUntil(timeout: 3.0) {
            ctrl.state.reports.first?.commentCursor == nil && !ctrl.isRefreshingForTesting
        }
        XCTAssertTrue(pass3Done)
        await ctrl.waitForPersistenceForTesting()
        let unreadIDs = Set(ctrl.state.unread.map(\.reply.id))
        XCTAssertTrue(unreadIDs.contains(101), "Reply 101 must never be skipped")
        XCTAssertTrue(unreadIDs.contains(102), "Reply 102 must also be captured")
    }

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

    @MainActor
    func testH11_25_UnknownAuthorIdentityIsLanguageIndependent() throws {
        let id = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        var state = FeedbackFollowUpState()
        state.register(incident: id, date: baseDate)
        try state.associate(
            incident: id,
            candidates: [FeedbackIssue(number: 88, title: "Ghost", body: "", author: "", createdAt: baseDate)],
            manual: true
        )
        let ghostReply = FeedbackReply(id: 500, author: "", body: "Reply from ghost", createdAt: baseDate.addingTimeInterval(60))
        state.merge(number: 88, replies: [ghostReply])
        XCTAssertEqual(state.unread.count, 1, "Unknown-author reply on unknown-author Issue must not be suppressed as self-authored")

        // Switch UI language EN -> AR: displayAuthor localizes while comparison identity remains unchanged!
        isolation.preference.uiLanguage = "en"
        LocalizationManager.apply(languageCode: "en")
        let enLabel = ghostReply.displayAuthor
        isolation.preference.uiLanguage = "ar"
        LocalizationManager.apply(languageCode: "ar")
        let arLabel = ghostReply.displayAuthor
        XCTAssertNotEqual(enLabel, arLabel)
        XCTAssertEqual(arLabel, ErrorFeedback.text("Unknown author"))

        // Even a legacy persisted English "Unknown author" on disk must behave identically after switching to Arabic.
        var legacyState = FeedbackFollowUpState()
        legacyState.register(incident: id, date: baseDate)
        try legacyState.associate(
            incident: id,
            candidates: [FeedbackIssue(number: 89, title: "Legacy Ghost", body: "", author: "Unknown author", createdAt: baseDate)],
            manual: true
        )
        legacyState.merge(number: 89, replies: [FeedbackReply(id: 501, author: "", body: "New reply", createdAt: baseDate.addingTimeInterval(60))])
        XCTAssertEqual(legacyState.unread.count, 1)
    }

    // MARK: - H11-26: Notification submission error records scoped failure and clears on retry

    @MainActor
    func testH11_26_NotificationDeliveryFailureRecordsScopedFailureAndClearsOnRetry() async throws {
        let dir = try makeTempDir(label: "h11-26")
        let file = dir.appendingPathComponent("follow-up.json")
        let id = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        var seeded = FeedbackFollowUpState()
        seeded.register(incident: id, date: baseDate)
        try seeded.associate(incident: id, candidates: [FeedbackIssue(number: 91, title: "Notify", body: "", author: "me", createdAt: baseDate)], manual: true)
        seeded.merge(number: 91, replies: [FeedbackReply(id: 9001, author: "dev", body: "Fixed!", createdAt: baseDate.addingTimeInterval(60))])
        try seeded.save(to: file)

        let defaults = makeIsolatedDefaults(label: "h11-26")
        let ctrl = FeedbackFollowUpController(file: file, defaults: defaults, attachmentJobsProvider: { [] })

        var shouldFail = true
        ctrl.notificationAdder = { _, completion in
            if shouldFail {
                completion(NSError(domain: "UNErrorDomain", code: 1))
            } else {
                completion(nil)
            }
        }

        ctrl.notifyNewReplies()
        let sawFailure = await waitUntil(timeout: 2.0) {
            ctrl.scopedFailures[.notificationDelivery] != nil
        }
        XCTAssertTrue(sawFailure, "Rejected notification submission must record scoped delivery failure")
        XCTAssertEqual(ctrl.state.unread.count, 1)
        XCTAssertTrue((defaults.stringArray(forKey: "feedback.notifiedReplies") ?? []).isEmpty)

        // Retry succeeds -> clears failure and records dedup ID!
        shouldFail = false
        ctrl.notifyNewReplies()
        let cleared = await waitUntil(timeout: 2.0) {
            ctrl.scopedFailures[.notificationDelivery] == nil
                && (defaults.stringArray(forKey: "feedback.notifiedReplies") ?? []).contains("91:9001")
        }
        XCTAssertTrue(cleared)
    }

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

    @MainActor
    func testH11_30_LastAllowedCommentsPageStaysReadableForBothLinkAndNoLinkResponses() async throws {
        for useLinkHeader in [true, false] {
            let dir = try makeTempDir(label: "h11-30-\(useLinkHeader)")
            let file = dir.appendingPathComponent("follow-up.json")
            let idA = UUID()
            let idB = UUID()
            let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
            let iso = ISO8601DateFormatter()
            let sinceISO = iso.string(from: baseDate.addingTimeInterval(-1))

            var seeded = FeedbackFollowUpState()
            seeded.register(incident: idA, date: baseDate)
            seeded.register(incident: idB, date: baseDate)
            try seeded.associate(incident: idA, candidates: [FeedbackIssue(number: 300, title: "Huge", body: "", author: "me", createdAt: baseDate)], manual: true)
            try seeded.associate(incident: idB, candidates: [FeedbackIssue(number: 301, title: "Normal", body: "", author: "me", createdAt: baseDate)], manual: true)
            seeded.updateCommentCursor(
                incident: idA,
                issueNumber: 300,
                cursor: FeedbackCommentCursor(sinceISO: sinceISO, nextPage: 10_000, maxScannedDate: baseDate, maxScannedID: 1, lastPageLastCommentID: 1)
            )
            try seeded.save(to: file)

            R11GitHubURLProtocol.handler = { req in
                let path = req.url?.path ?? ""
                let query = req.url?.query ?? ""
                if path.contains("/issues/300/comments") {
                    if query.contains("page=9999") {
                        let ts = iso.string(from: baseDate)
                        let boundary = #"[{"id":1,"user":{"login":"dev"},"body":"boundary","created_at":"\#(ts)"}]"#
                        let headers = ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues/300/comments?page=10000>; rel=\"next\""]
                        return (200, headers, Data(boundary.utf8))
                    }
                    let rows = (1...100).map { i -> String in
                        let cid = 900_000 + i
                        let ts = iso.string(from: baseDate.addingTimeInterval(Double(i)))
                        return #"{"id":\#(cid),"user":{"login":"dev"},"body":"c\#(i)","created_at":"\#(ts)"}"#
                    }.joined(separator: ",")
                    let headers = useLinkHeader
                        ? ["Link": "<https://api.github.com/repos/xykong/flux-markdown/issues/300/comments?page=10001>; rel=\"next\""]
                        : [:]
                    return (200, headers, Data("[\(rows)]".utf8))
                }
                return (200, [:], Data("[]".utf8))
            }

            let session = makeMockSession()
            defer { session.invalidateAndCancel() }
            let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(label: "h11-30"), attachmentJobsProvider: { [] })
            ctrl.refresh(force: true)

            let finished = await waitUntil(timeout: 3.0) {
                ctrl.state.reports.first(where: { $0.incident == idA })?.commentCursor?.isOverLimit == true
                    && !ctrl.isRefreshingForTesting
            }
            XCTAssertTrue(finished)
            await ctrl.waitForPersistenceForTesting()

            // Reload ENTIRE file from disk -> MUST succeed without throwing invalidData!
            let reloaded = try FeedbackFollowUpState.load(from: file)
            XCTAssertEqual(reloaded.reports.count, 2, "Both reports must remain intact and readable")
            let cursorA = try XCTUnwrap(reloaded.reports.first(where: { $0.incident == idA })?.commentCursor)
            XCTAssertEqual(cursorA.nextPage, FeedbackFollowUpState.maxPersistedPaginationPage)
            XCTAssertTrue(cursorA.isOverLimit)
            XCTAssertNotNil(ctrl.scopedFailures[.commentSyncLimit(idA)], "Over-limit recovery must be surfaced")

            // Direct updateAtomically guard refuses writing page 10,001 before replacing disk file.
            XCTAssertThrowsError(try FeedbackFollowUpState.updateAtomically(at: file) { st in
                st.updateCommentCursor(
                    incident: idA,
                    issueNumber: 300,
                    cursor: FeedbackCommentCursor(sinceISO: sinceISO, nextPage: 10_001)
                )
            })
            XCTAssertNoThrow(try FeedbackFollowUpState.load(from: file), "Failed atomic write must leave prior valid file readable")
        }
    }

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

    func testH11_33_FrozenErrorDraftOptOutRemovesDiagnosticsFromIssueURL() {
        for stage in ["quit-save-preferences", "quit-save-history", "quit-save-followup", "quit-save-telemetry", "quit-save-multiple"] {
            XCTAssertTrue(ErrorIncident.allowedStages.contains(stage))
        }
        let incident = ErrorFeedback.capture(.usageSettings, reason: .operationFailed, stage: "usage-read")
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = false
        let url = draft.incident.feedbackURL(
            includeDiagnostics: draft.includeDiagnostics,
            notes: draft.notes,
            customDiagnostics: draft.customDiagnostics
        )
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let body = components?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertFalse(body.contains("Diagnostics:"), "Opting out of diagnostics on frozen draft must omit Diagnostics from Issue URL")
    }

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

    @MainActor
    func testH11_37_MaterialWindowUpdatesLocalizationAndDirectionInPlace() {
        isolation.preference.uiLanguage = "en"
        LocalizationManager.apply(languageCode: "en")
        let draft = IncidentDraft(ErrorFeedback.capture(.general, stage: "h11-37"))
        let material = FeedbackMaterialWindow(draft)
        material.loadWindow()
        material.setSourceTextForTesting("MY_EDITED_SAMPLE")
        XCTAssertEqual(material.window?.contentView?.userInterfaceLayoutDirection, .leftToRight)
        let enTitle = material.window?.title

        isolation.preference.uiLanguage = "ar"
        LocalizationManager.apply(languageCode: "ar")
        material.applyLocalization()
        XCTAssertEqual(material.window?.contentView?.userInterfaceLayoutDirection, .rightToLeft)
        XCTAssertNotEqual(material.window?.title, enTitle)
        XCTAssertEqual(material.sampleTextForTesting, "MY_EDITED_SAMPLE")

        isolation.preference.uiLanguage = "en"
        LocalizationManager.apply(languageCode: "en")
        material.applyLocalization()
        XCTAssertEqual(material.window?.contentView?.userInterfaceLayoutDirection, .leftToRight)
        XCTAssertEqual(material.sampleTextForTesting, "MY_EDITED_SAMPLE")
    }

    // MARK: - H11-38: Notification permission retry clears prior error and cross-locale denial status

    @MainActor
    func testH11_38_NotificationPermissionRetryClearsErrorAndCrossLocaleDenial() async throws {
        let dir = try makeTempDir(label: "h11-38")
        let file = dir.appendingPathComponent("follow-up.json")
        let ctrl = FeedbackFollowUpController(file: file, defaults: makeIsolatedDefaults(label: "h11-38"), attachmentJobsProvider: { [] })

        // 1. Authorization error -> retry grants -> BOTH scoped failure and status clear!
        ctrl.notificationAuthorizer = { cb in cb(false, NSError(domain: "AuthErr", code: 2)) }
        ctrl.askNotifications()
        let sawErr = await waitUntil(timeout: 2.0) {
            ctrl.scopedFailures[.notificationAuthorization] != nil && !ctrl.status.isEmpty
        }
        XCTAssertTrue(sawErr)

        ctrl.notificationAuthorizer = { cb in cb(true, nil) }
        ctrl.askNotifications()
        let clearedAfterErr = await waitUntil(timeout: 2.0) {
            ctrl.scopedFailures[.notificationAuthorization] == nil && ctrl.status.isEmpty
        }
        XCTAssertTrue(clearedAfterErr, "Granting permission after auth error must clear status")

        // 2. Denial in English -> switch UI language to Arabic -> grant -> status clears!
        isolation.preference.uiLanguage = "en"
        LocalizationManager.apply(languageCode: "en")
        ctrl.notificationAuthorizer = { cb in cb(false, nil) }
        ctrl.askNotifications()
        let sawDenial = await waitUntil(timeout: 2.0) { ctrl.notificationsDenied && !ctrl.status.isEmpty }
        XCTAssertTrue(sawDenial)

        isolation.preference.uiLanguage = "ar"
        LocalizationManager.apply(languageCode: "ar")
        ctrl.applyLocalizationToWindow()
        XCTAssertEqual(
            ctrl.status,
            ErrorFeedback.text("System notifications are disabled. Enable them in System Settings to receive reply alerts.")
        )

        ctrl.notificationAuthorizer = { cb in cb(true, nil) }
        ctrl.askNotifications()
        let clearedCrossLocale = await waitUntil(timeout: 2.0) {
            !ctrl.notificationsDenied && ctrl.status.isEmpty
        }
        XCTAssertTrue(clearedCrossLocale, "Granting permission after language switch must still clear denial status")
    }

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

        // While loading: exactly 1 NSProgressIndicator, zero NSSwitch/checkbox controls, and only the
        // always-present "What is shared…" DisclosureGroup focusable control (no telemetry Toggle yet).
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
        XCTAssertEqual(loadingViews.filter { $0 is NSProgressIndicator }.count, 1,
                       "Loading state must render exactly one ProgressView indicator")
        XCTAssertEqual(loadingToggles.count, 0,
                       "Loading state must render ZERO toggle/checkbox controls before preference load finishes")
        XCTAssertLessThanOrEqual(loadingFocusable.count, 1,
                                 "Loading state may only host the static DisclosureGroup control before load finishes")

        // Release the telemetry preference read -> live transition on the SAME host!
        releaseRead.signal()
        let deadline = Date().addingTimeInterval(3.0)
        var resolvedViews: [NSView] = []
        while Date() < deadline {
            renderOffscreen(host)
            resolvedViews = collectSubviews(in: host)
            if !observedStates.isEmpty && resolvedViews.filter({ $0 is NSProgressIndicator }).isEmpty {
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        // After transition on the SAME host: 0 indicators + exactly one newly mounted enabled Off toggle!
        XCTAssertEqual(resolvedViews.filter { $0 is NSProgressIndicator }.count, 0,
                       "Resolved disabled state must remove the loading ProgressView")
        XCTAssertEqual(
            observedStates.last,
            .toggle(identifier: "usage-telemetry-toggle", label: localizedTitle, isOn: false, isEnabled: true),
            "Resolved disabled state must render an enabled, Off, correctly labeled usage-telemetry-toggle"
        )
        let resolvedFocusable = focusableOrToggleViews(in: resolvedViews)
        XCTAssertEqual(
            resolvedFocusable.count,
            loadingFocusable.count + 1,
            "Resolved disabled state must mount exactly one additional enabled focusable toggle control in the host view hierarchy"
        )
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
