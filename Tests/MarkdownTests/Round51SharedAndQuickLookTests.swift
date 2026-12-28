import Foundation
import WebKit
import XCTest

final class Round51SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r51-shared")
        LinkNavigation.localProbeTimeoutForTesting = nil
        LinkNavigation.localFileExistsForTesting = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        DocumentOpenSupport.resolutionTimeoutForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
    }

    override func tearDown() {
        LinkNavigation.localProbeTimeoutForTesting = nil
        LinkNavigation.localFileExistsForTesting = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        DocumentOpenSupport.resolutionTimeoutForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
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

    // MARK: - F-01 (P2): Timed-out filesystem probes transfer to bounded stalled quarantine and never starve healthy probes

    func testF01_HostFileMonitorHealthyPollSucceedsAfterTwoTimedOutPollsAndRestart() throws {
        let hungURL = isolation.rootDirectory.appendingPathComponent("hung-monitor.md")
        let healthyURL = isolation.rootDirectory.appendingPathComponent("healthy-monitor.md")
        try "hung\n".write(to: hungURL, atomically: true, encoding: .utf8)
        try "healthy\n".write(to: healthyURL, atomically: true, encoding: .utf8)
        let healthyRev = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: healthyURL))

        let releaseHung = DispatchSemaphore(value: 0)
        defer {
            releaseHung.signal()
            releaseHung.signal()
        }
        let callLock = NSLock()
        var pollCalls = 0
        var unavailableCount = 0
        var observedRevs: [BoundedFileReader.FileRevisionSnapshot] = []

        let monitor = HostFileMonitor(
            pollTimeout: 0.06,
            revisionProvider: { url in
                callLock.lock()
                pollCalls += 1
                let idx = pollCalls
                callLock.unlock()
                if idx <= 2 || url.standardizedFileURL == hungURL.standardizedFileURL {
                    _ = releaseHung.wait(timeout: .now() + 5.0)
                    return nil
                }
                return healthyRev
            }
        )
        defer { monitor.stop() }

        // Two sequential polls time out while their physical calls stay blocked.
        for _ in 0..<2 {
            monitor.pollOnce(
                url: hungURL,
                isStillActive: { true },
                onPollRevision: { observedRevs.append($0) },
                onPollUnavailable: { unavailableCount += 1 }
            )
            XCTAssertTrue(waitUntil(timeout: 2.0) { !monitor.isPollProbeInFlight })
        }
        XCTAssertEqual(unavailableCount, 1)

        // Third poll on healthy path MUST be admitted immediately without waiting for hung polls!
        monitor.pollOnce(
            url: healthyURL,
            isStillActive: { true },
            onPollRevision: { observedRevs.append($0) },
            onPollUnavailable: { unavailableCount += 1 }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { observedRevs.count == 1 }, "F-01: Healthy poll must not be starved after 2 timed-out polls")
        XCTAssertEqual(observedRevs.first, healthyRev)

        // Stop/start cycle also admits cleanly while old hung calls are still blocked.
        monitor.stop()
        monitor.pollOnce(
            url: healthyURL,
            isStillActive: { true },
            onPollRevision: { observedRevs.append($0) },
            onPollUnavailable: { unavailableCount += 1 }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { observedRevs.count == 2 })
    }

    func testF01_LinkNavigationFinderRevealAndDocumentOpenRecoverAfterFourAndSixTimeouts() throws {
        let baseURL = isolation.rootDirectory.appendingPathComponent("base.md")
        let healthyTarget = isolation.rootDirectory.appendingPathComponent("healthy-target.md")
        try "# Base\n".write(to: baseURL, atomically: true, encoding: .utf8)
        try "# Target\n".write(to: healthyTarget, atomically: true, encoding: .utf8)

        // 1) LinkNavigation: 4 timed-out probes followed by a healthy local-link probe.
        let releaseLinks = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { releaseLinks.signal() } }
        LinkNavigation.localProbeTimeoutForTesting = 0.06
        LinkNavigation.localFileExistsForTesting = { path in
            if path.contains("hung-link-") {
                _ = releaseLinks.wait(timeout: .now() + 5.0)
                return false
            }
            return FileManager.default.fileExists(atPath: path)
        }
        var timedOutLinks = 0
        for i in 0..<4 {
            LinkNavigation.routeHrefAsync("hung-link-\(i).md", relativeTo: baseURL) { route in
                if case .localProbeTimedOut = route { timedOutLinks += 1 }
            }
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { timedOutLinks == 4 })

        var healthyRoute: LinkDestinationRoute?
        LinkNavigation.routeHrefAsync("healthy-target.md", relativeTo: baseURL) { route in
            healthyRoute = route
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { healthyRoute != nil }, "F-01: Healthy link probe must not be starved after 4 timeouts")
        if case .localLink(let target) = healthyRoute {
            XCTAssertEqual(target.url.standardizedFileURL, healthyTarget.standardizedFileURL)
        } else {
            XCTFail("Expected .localLink, got \(String(describing: healthyRoute))")
        }

        // 2) DocumentFinderReveal: 4 timed-out probes followed by a healthy reveal.
        let releaseReveal = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { releaseReveal.signal() } }
        DocumentFinderReveal.defaultTimeoutForTesting = 0.06
        var timedOutReveals = 0
        for i in 0..<4 {
            let hung = isolation.rootDirectory.appendingPathComponent("hung-reveal-\(i).md")
            DocumentFinderReveal.revealAsync(
                hung,
                inspector: { _ in
                    _ = releaseReveal.wait(timeout: .now() + 5.0)
                    return .exists
                },
                activateFileViewer: { _ in },
                completion: { outcome in
                    if case .unreadable = outcome { timedOutReveals += 1 }
                }
            )
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { timedOutReveals == 4 })

        var revealedHealthy = false
        var revealOutcome: DocumentFinderReveal.Outcome?
        DocumentFinderReveal.revealAsync(
            healthyTarget,
            inspector: { _ in .exists },
            activateFileViewer: { _ in revealedHealthy = true },
            completion: { revealOutcome = $0 }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { revealOutcome != nil }, "F-01: Healthy Finder reveal must not be starved after 4 timeouts")
        XCTAssertTrue(revealedHealthy)
        if case .revealed = revealOutcome {} else {
            XCTFail("Expected .revealed, got \(String(describing: revealOutcome))")
        }

        // 3) DocumentOpenSupport: 6 timed-out resolutions followed by a healthy resolution.
        let releaseOpen = DispatchSemaphore(value: 0)
        defer { for _ in 0..<6 { releaseOpen.signal() } }
        DocumentOpenSupport.resolutionTimeoutForTesting = 0.06
        DocumentOpenSupport.resolverForTesting = { url in
            if url.lastPathComponent.hasPrefix("hung-open-") {
                _ = releaseOpen.wait(timeout: .now() + 5.0)
                return .success(url)
            }
            return .success(url)
        }
        var timedOutOpens = 0
        for i in 0..<6 {
            let hung = isolation.rootDirectory.appendingPathComponent("hung-open-\(i).md")
            DocumentOpenSupport.resolveForOpeningAsync(hung) { result in
                if case .failure = result { timedOutOpens += 1 }
            }
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { timedOutOpens == 6 })

        var healthyOpenResult: Result<URL, Error>?
        DocumentOpenSupport.resolveForOpeningAsync(healthyTarget) { result in
            healthyOpenResult = result
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { healthyOpenResult != nil }, "F-01: Healthy document open must not be starved after 6 timeouts")
        if case .success(let resolved) = healthyOpenResult {
            XCTAssertEqual(resolved.standardizedFileURL, healthyTarget.standardizedFileURL)
        } else {
            XCTFail("Expected .success, got \(String(describing: healthyOpenResult))")
        }
    }

    func testF01_LocalSchemeHandlerServesHealthyImageAfterFourTimedOutImageReads() throws {
        let rawDir = isolation.rootDirectory.appendingPathComponent("f01-scheme", isDirectory: true)
        try FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
        let dir = rawDir.standardizedFileURL.resolvingSymlinksInPath()
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        func makeAuth(_ file: URL) throws -> AuthorizedLocalResource {
            let statInfo = try BoundedFileReader.statSecureNoFollow(
                relativeTo: dir,
                relativeComponents: [file.lastPathComponent]
            )
            return AuthorizedLocalResource(
                canonicalURL: file,
                trustedRootURL: dir,
                relativeComponents: [file.lastPathComponent],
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

        var resources: [AuthorizedLocalResource] = []
        var hungFiles: [URL] = []
        var hungPaths: Set<String> = []
        for i in 0..<4 {
            let f = dir.appendingPathComponent("hung-\(i).png")
            try pngBytes.write(to: f)
            let res = try makeAuth(f)
            resources.append(res)
            hungFiles.append(f)
            hungPaths.insert(res.canonicalPath)
        }
        let healthyFile = dir.appendingPathComponent("healthy.png")
        try pngBytes.write(to: healthyFile)
        let healthyRes = try makeAuth(healthyFile)
        resources.append(healthyRes)

        let releaseHung = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { releaseHung.signal() } }

        let handler = LocalSchemeHandler()
        handler.readTimeoutForTesting = 0.08
        handler.readResourceOverride = { resource, _, _ in
            if hungPaths.contains(resource.canonicalPath) {
                _ = releaseHung.wait(timeout: .now() + 5.0)
                return pngBytes
            }
            return pngBytes
        }
        handler.setAuthorizedResources(resources, baseDirectory: dir, renderVersion: 1)

        final class MockSchemeTask: NSObject, WKURLSchemeTask {
            let request: URLRequest
            private let lock = NSLock()
            var receivedData = Data()
            private var _finished = false
            private var _error: Error?
            var finished: Bool { lock.lock(); defer { lock.unlock() }; return _finished }
            var error: Error? { lock.lock(); defer { lock.unlock() }; return _error }
            init(url: URL) { self.request = URLRequest(url: url) }
            func didReceive(_ response: URLResponse) {}
            func didReceive(_ data: Data) { lock.lock(); receivedData.append(data); lock.unlock() }
            func didFinish() { lock.lock(); _finished = true; lock.unlock() }
            func didFailWithError(_ error: Error) { lock.lock(); _error = error; lock.unlock() }
        }

        func schemeURL(_ file: URL) -> URL {
            var c = URLComponents()
            c.scheme = "local-md"
            c.host = ""
            c.path = file.path
            c.queryItems = [URLQueryItem(name: "v", value: "1")]
            return c.url!
        }

        let webView = WKWebView(frame: .zero)
        var hungTasks: [MockSchemeTask] = []
        for f in hungFiles {
            let task = MockSchemeTask(url: schemeURL(f))
            hungTasks.append(task)
            handler.webView(webView, start: task)
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { hungTasks.allSatisfy { $0.error != nil } }, "All 4 stalled reads should time out")

        let healthyTask = MockSchemeTask(url: schemeURL(healthyFile))
        handler.webView(webView, start: healthyTask)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { healthyTask.finished || healthyTask.error != nil },
            "F-01: Healthy image read must not be starved after 4 timed-out image reads"
        )
        XCTAssertNil(healthyTask.error)
        XCTAssertTrue(healthyTask.finished)
        XCTAssertEqual(healthyTask.receivedData, pngBytes)
        for _ in 0..<4 { releaseHung.signal() }
        handler.waitForResourceQueueForTesting()
    }

    @MainActor
    func testF01_PreviewViewControllerHealthySizeProbesSucceedAfterStalledReadingLimitAndSearchProbes() throws {
        let hungDoc = isolation.rootDirectory.appendingPathComponent("f01-ql-hung.md")
        let healthyDoc = isolation.rootDirectory.appendingPathComponent("f01-ql-healthy.md")
        try "# Hung\n".write(to: hungDoc, atomically: true, encoding: .utf8)
        try "# Healthy\n".write(to: healthyDoc, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        vc.fileReadTimeoutIntervalForTesting = 0.08
        vc.maxPhysicalReadingLimitProbesForTesting = 1
        vc.maxPhysicalSearchSizeProbesForTesting = 1

        let releaseHungReading = DispatchSemaphore(value: 0)
        let releaseHungSearch = DispatchSemaphore(value: 0)
        defer {
            releaseHungReading.signal()
            releaseHungSearch.signal()
        }

        vc.prepareFileReaderWithPolicyForTesting = { _, _, _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        vc.readingLimitRecheckForTesting = { url in
            if url.lastPathComponent == hungDoc.lastPathComponent {
                _ = releaseHungReading.wait(timeout: .now() + 5.0)
            }
            return 1024
        }
        vc.searchSizeRecheckForTesting = { url in
            if url.lastPathComponent == hungDoc.lastPathComponent {
                _ = releaseHungSearch.wait(timeout: .now() + 5.0)
            }
            return 1024
        }

        var openInAppURLs: [URL] = []
        vc.readingDocumentOutcomeOpener = { url, done in
            openInAppURLs.append(url)
            done(.confirmed)
        }
        var searchLaunchURLs: [URL] = []
        vc.searchDocumentOutcomeOpener = { url, done in
            searchLaunchURLs.append(url)
            done(.confirmed)
        }

        // 1. Prepare hungDoc (fails read -> triggers Open in FluxMarkdown reading-limit probe AND Search probe -> both time out).
        let prepHung = expectation(description: "prepare hung")
        vc.preparePreviewOfFile(at: hungDoc) { _ in prepHung.fulfill() }
        wait(for: [prepHung], timeout: 3.0)

        let hungReadNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.failureKind == .fileRead })
        hungReadNotice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            vc.currentAllNoticesForTesting().contains { $0.incidentForTesting.stage == "preflight-size" }
        })

        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !vc.isSearchSizeRecheckInFlightForTesting })
        XCTAssertTrue(openInAppURLs.isEmpty)
        XCTAssertTrue(searchLaunchURLs.isEmpty)

        // 2. Switch to healthyDoc while BOTH hungDoc physical probes remain blocked!
        let prepHealthy = expectation(description: "prepare healthy")
        vc.preparePreviewOfFile(at: healthyDoc) { _ in prepHealthy.fulfill() }
        wait(for: [prepHealthy], timeout: 3.0)

        let healthyReadNotice = try XCTUnwrap(vc.currentAllNoticesForTesting().first { $0.failureKind == .fileRead })
        healthyReadNotice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { openInAppURLs.count == 1 },
            "F-01: Healthy reading-limit probe must not be starved after stalled probe timed out"
        )
        XCTAssertEqual(openInAppURLs.first?.standardizedFileURL, healthyDoc.standardizedFileURL)

        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { searchLaunchURLs.count == 1 },
            "F-01: Healthy search-size probe must not be starved after stalled probe timed out"
        )
        let launchedSearchURL = try XCTUnwrap(searchLaunchURLs.first)
        XCTAssertEqual(launchedSearchURL.scheme, "markdownpreview")
        XCTAssertEqual(DocumentOpenRequest(url: launchedSearchURL)?.fileURL.standardizedFileURL, healthyDoc.standardizedFileURL)
    }
}
