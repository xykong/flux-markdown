import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class Round31HostMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func setHandler(_ newHandler: ((URLRequest) -> (Int, [String: String], Data))?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let h: ((URLRequest) -> (Int, [String: String], Data))?
        Self.lock.lock()
        h = Self.handler
        Self.lock.unlock()
        guard let h, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (status, headers, data) = h(req)
            if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            }
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 31 Wave R31-3 (Host App & CLI: H-01..H-09).
final class Round31HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r31-host")
        Round31HostMockProtocol.lock.lock()
        Round31HostMockProtocol.handler = nil
        Round31HostMockProtocol.lock.unlock()
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: Round31HostAppTests.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
        Round31HostMockProtocol.lock.lock()
        Round31HostMockProtocol.handler = nil
        Round31HostMockProtocol.lock.unlock()
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    @MainActor
    private static func resetMainActorHooks() {
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "flux.test.r31.host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeMockURLSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round31HostMockProtocol.self]
        return URLSession(configuration: cfg)
    }

    // MARK: - H-01 (P0): Materials window diagnostics toggle cannot leak diagnostics through an unchecked open report window


    // MARK: - H-02 (P1): Save Oldest Draft keeps excluded user-edited diagnostics recoverable instead of evicting them


    // MARK: - H-03 (P1): Failed/timed-out document replacement never restores an upload link invalidated by toggling diagnostics off


    // MARK: - H-04 (P1): Copy Current Version and Save Current Version succeed on unchanged open materials editor, and require review after a genuine edit


    // MARK: - H-05 (P2): Automatic discovery defers while a manual Link Issue verification is in flight


    // MARK: - H-06 (P2): Delayed viewer takeover when initial viewer was nil is detected and restored, preserving third-party choices

    func testH31_06_QuickLookRepairRestoresDelayedViewerTakeoverWhenInitialViewerWasNil() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h06-ql-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let extURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: extURL, withIntermediateDirectories: true)
        let ledgerURL = dir.appendingPathComponent("ql-ledger.json")

        let orderSnapshot = QuickLookRegistration.OrderPreferencesSnapshot(
            displayOrder: .valid([QuickLookRegistration.identifier]),
            userHasOrdered: .valid(true)
        )

        // Part A: Initial `.all == A`, `.editor == A`, `.viewer == nil`.
        // First restore pass sees unchanged state; THEN after `qlmanage -r` (before delayed scan),
        // `.viewer` becomes `com.xykong.Markdown` while `.all` & `.editor` stay A!
        var liveViewer: String? = nil
        var viewerRestoreTargets: [String] = []
        let delayedViewerHijackRunner: QuickLookRegistration.Runner = { exe, args in
            if exe.hasSuffix("pluginkit") {
                return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(extURL.path)\n")
            }
            if exe.hasSuffix("qlmanage") && args == ["-r"] {
                // Delayed takeover lands AFTER initial restore pass!
                liveViewer = "com.xykong.Markdown"
            }
            return RegistrationCommandResult(status: 0, output: "")
        }

        let r1 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: delayedViewerHijackRunner,
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: "com.other.A", viewer: liveViewer, editor: "com.other.A")
            },
            setRoleHandlerProvider: { _, role, target in
                if role == .viewer {
                    viewerRestoreTargets.append(target)
                    liveViewer = target
                }
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r1.succeeded, "H31-06: Delayed viewer takeover from nil must be detected and restored cleanly: \(r1.errors)")
        XCTAssertEqual(liveViewer, "com.other.A")
        XCTAssertFalse(viewerRestoreTargets.isEmpty, "H31-06: Fallback setter for A must be invoked for delayed viewer takeover")

        // Part B: If `.viewer` instead became a NEW third-party handler C, repair MUST preserve C!
        var thirdPartyViewer: String? = nil
        var wroteOverThirdParty = false
        let thirdPartyRunner: QuickLookRegistration.Runner = { exe, args in
            if exe.hasSuffix("pluginkit") {
                return RegistrationCommandResult(status: 0, output: "+ \(QuickLookRegistration.identifier)(1.0)\t\(extURL.path)\n")
            }
            if exe.hasSuffix("qlmanage") && args == ["-r"] {
                thirdPartyViewer = "com.thirdparty.C"
            }
            return RegistrationCommandResult(status: 0, output: "")
        }
        let r2 = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: nil,
            currentEditorProvider: { _ in "com.other.A" },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { orderSnapshot },
            runner: thirdPartyRunner,
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: "com.other.A", viewer: thirdPartyViewer, editor: "com.other.A")
            },
            setRoleHandlerProvider: { _, role, target in
                if role == .viewer {
                    wroteOverThirdParty = true
                    thirdPartyViewer = target
                }
                return noErr
            },
            ledgerURL: ledgerURL
        )
        XCTAssertTrue(r2.succeeded, "H31-06: Newly selected third-party viewer C must succeed: \(r2.errors)")
        XCTAssertFalse(wroteOverThirdParty, "H31-06: Repair must NOT overwrite a newly selected third-party viewer")
        XCTAssertEqual(thirdPartyViewer, "com.thirdparty.C")
    }

    // MARK: - H-07 (P2): Successful position jump retires prior failed position notice while preserving independent Find failures, and stale Try Again is a no-op

    @MainActor
    func testH31_07_SuccessfulPositionJumpRetiresPriorFailedPositionNoticeAndGuardsStaleTryAgain() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("h07.md")
        try "# Heading\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: docURL)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        coord.setCanonicalFilePathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        // Step 1: First position jump to `#missing` returns `false` -> mounts Find… position notice.
        var navCalls: [DocumentPosition] = []
        var nextNavResult: Result<Any, Error> = .success(false)
        coord.positionNavigatorForTesting = { pos, cb in
            navCalls.append(pos)
            cb(nextNavResult)
        }
        coord.navigateToExplicitPosition(.anchor("missing"), in: webView, for: docURL, canonicalPath: canon, pendingID: nil)
        XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.count, 1)

        // Mount an independent explicit Find failure (no position-jump noticeGroupKey) to verify it survives!
        coord.showFailure(.search, guidance: "Independent Find failure", recoveryTitle: "Find...", recovery: {})
        XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.count, 2)

        // Step 2: Second position jump to `line=1` returns `true` -> retires ONLY the position-jump notice!
        nextNavResult = .success(true)
        coord.navigateToExplicitPosition(.line(1), in: webView, for: docURL, canonicalPath: canon, pendingID: nil)
        let remainingAfterSuccess = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(remainingAfterSuccess.count, 1,
                       "H31-07: Successful position jump must retire prior failed position notice while keeping independent Find failure")
        XCTAssertNil(remainingAfterSuccess.first?.noticeGroupKey)

        // Step 3: Failed/timed-out position jump creates a Try Again notice; after a newer jump succeeds,
        // invoking the old Try Again closure MUST NOT jump back to the stale target!
        nextNavResult = .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
        coord.navigateToExplicitPosition(.anchor("timed-out-old"), in: webView, for: docURL, canonicalPath: canon, pendingID: nil)
        let timedOutNotice = try XCTUnwrap(webView.subviews.compactMap { $0 as? IncidentNotice }.first(where: { $0.noticeGroupKey != nil }))

        // Newer jump supersedes the timed-out attempt.
        nextNavResult = .success(true)
        coord.navigateToExplicitPosition(.line(2), in: webView, for: docURL, canonicalPath: canon, pendingID: nil)
        let callsBeforeStaleRetry = navCalls.count
        timedOutNotice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(navCalls.count, callsBeforeStaleRetry,
                       "H31-07: Stale Try Again closure must not navigate back to an obsolete target")
    }

    // MARK: - H-08 (P2): Automatic discovery respects excludedIssueOverflow after 65th unlink while explicit manual link remains available


    // MARK: - H-09 (P2): Persisted comment cursor at Int.max or Int.max - 1 loads and refreshes without trapping

}
