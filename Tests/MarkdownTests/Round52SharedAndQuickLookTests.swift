import Foundation
import WebKit
import XCTest

final class Round52SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r52-shared")
        LinkNavigation.localProbeTimeoutForTesting = nil
        LinkNavigation.localFileExistsForTesting = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        DocumentOpenSupport.resolutionTimeoutForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = nil
    }

    override func tearDown() {
        LinkNavigation.localProbeTimeoutForTesting = nil
        LinkNavigation.localFileExistsForTesting = nil
        DocumentFinderReveal.defaultTimeoutForTesting = nil
        DocumentOpenSupport.resolutionTimeoutForTesting = nil
        DocumentOpenSupport.resolverForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = nil
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = nil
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

    // MARK: - F-01 (P2): Saturated stalled-probe quarantine still admits healthy probes on unrelated paths

    func testF01_SaturatedStalledQuotaStillAdmitsHealthyOpenLinkRevealAndMonitor() throws {
        // 1. Direct BoundedProbeAdmission saturation: 8 stalled tickets fill maxStalledTotal=8.
        let pool = BoundedProbeAdmission(maxActive: 2, maxStalledTotal: 8)
        var stalledTickets: [BoundedProbeAdmission.Ticket] = []
        for i in 0..<8 {
            let t = try XCTUnwrap(pool.tryAcquire(pathKey: "/hung/\(i)"))
            t.markTimedOut()
            stalledTickets.append(t)
        }
        XCTAssertEqual(pool.counts.stalled, 8)
        XCTAssertNil(pool.tryAcquire(pathKey: "/hung/0"), "F-01: Already-stalled path must still be rejected when saturated")
        let healthyTicket1 = try XCTUnwrap(pool.tryAcquire(pathKey: "/healthy/a.md"), "F-01: Healthy unrelated path must acquire reserve lane")
        healthyTicket1.finishPhysicalWork()
        let healthyTicket2 = try XCTUnwrap(pool.tryAcquire(pathKey: "/healthy/b.md"), "F-01: Subsequent healthy path must acquire released reserve lane")
        healthyTicket2.finishPhysicalWork()
        for t in stalledTickets { t.finishPhysicalWork() }
        XCTAssertEqual(pool.counts.stalled, 0)
        XCTAssertEqual(pool.counts.active, 0)

        // 2. HostFileMonitor saturated across 8 timed-out polls -> healthy poll STILL succeeds!
        let healthyURL = isolation.rootDirectory.appendingPathComponent("f01-healthy.md")
        try "# Healthy\n".write(to: healthyURL, atomically: true, encoding: .utf8)
        let healthyRev = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: healthyURL))

        let releaseMonitor = DispatchSemaphore(value: 0)
        defer { for _ in 0..<10 { releaseMonitor.signal() } }
        var observedRevs: [BoundedFileReader.FileRevisionSnapshot] = []
        let monitor = HostFileMonitor(
            pollTimeout: 0.05,
            revisionProvider: { url in
                if url.lastPathComponent.hasPrefix("f01-hung-mon-") {
                    _ = releaseMonitor.wait(timeout: .now() + 5.0)
                    return nil
                }
                return healthyRev
            }
        )
        defer { monitor.stop() }

        for i in 0..<8 {
            let hung = isolation.rootDirectory.appendingPathComponent("f01-hung-mon-\(i).md")
            monitor.pollOnce(
                url: hung,
                isStillActive: { true },
                onPollRevision: { observedRevs.append($0) },
                onPollUnavailable: {}
            )
            XCTAssertTrue(waitUntil(timeout: 2.0) { !monitor.isPollProbeInFlight })
        }
        monitor.stop()
        monitor.pollOnce(
            url: healthyURL,
            isStillActive: { true },
            onPollRevision: { observedRevs.append($0) },
            onPollUnavailable: {}
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { observedRevs.count == 1 }, "F-01: Healthy monitor poll must succeed even when 8 stalled polls fill quota")

        // 3. LinkNavigation (16 stalled), DocumentFinderReveal (16 stalled), DocumentOpenSupport (24 stalled):
        let baseURL = isolation.rootDirectory.appendingPathComponent("f01-base.md")
        try "# Base\n".write(to: baseURL, atomically: true, encoding: .utf8)

        let releaseLinks = DispatchSemaphore(value: 0)
        defer { for _ in 0..<20 { releaseLinks.signal() } }
        LinkNavigation.localProbeTimeoutForTesting = 0.05
        LinkNavigation.localFileExistsForTesting = { path in
            if path.contains("f01-sat-link-") {
                _ = releaseLinks.wait(timeout: .now() + 5.0)
                return false
            }
            return FileManager.default.fileExists(atPath: path)
        }
        var linkTimeouts = 0
        for batch in 0..<4 {
            let before = linkTimeouts
            for j in 0..<4 {
                LinkNavigation.routeHrefAsync("f01-sat-link-\(batch)-\(j).md", relativeTo: baseURL) { route in
                    if case .localProbeTimedOut = route { linkTimeouts += 1 }
                }
            }
            XCTAssertTrue(waitUntil(timeout: 2.0) { linkTimeouts == before + 4 })
        }
        var healthyLinkRoute: LinkDestinationRoute?
        LinkNavigation.routeHrefAsync("f01-healthy.md", relativeTo: baseURL) { healthyLinkRoute = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { healthyLinkRoute != nil })
        if case .localLink(let target) = healthyLinkRoute {
            XCTAssertEqual(target.url.standardizedFileURL, healthyURL.standardizedFileURL)
        } else {
            XCTFail("F-01: Healthy local link must succeed after 16 stalled link probes, got \(String(describing: healthyLinkRoute))")
        }

        let releaseReveal = DispatchSemaphore(value: 0)
        defer { for _ in 0..<20 { releaseReveal.signal() } }
        DocumentFinderReveal.defaultTimeoutForTesting = 0.05
        var revealTimeouts = 0
        for batch in 0..<4 {
            let before = revealTimeouts
            for j in 0..<4 {
                let hung = isolation.rootDirectory.appendingPathComponent("f01-sat-reveal-\(batch)-\(j).md")
                DocumentFinderReveal.revealAsync(
                    hung,
                    inspector: { _ in
                        _ = releaseReveal.wait(timeout: .now() + 5.0)
                        return .exists
                    },
                    activateFileViewer: { _ in },
                    completion: { outcome in
                        if case .unreadable = outcome { revealTimeouts += 1 }
                    }
                )
            }
            XCTAssertTrue(waitUntil(timeout: 5.0) { revealTimeouts == before + 4 })
        }
        DocumentFinderReveal.defaultTimeoutForTesting = 2.0
        var revealOutcome: DocumentFinderReveal.Outcome?
        DocumentFinderReveal.revealAsync(
            healthyURL,
            inspector: { _ in .exists },
            activateFileViewer: { _ in },
            completion: { revealOutcome = $0 }
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { revealOutcome != nil })
        if case .revealed = revealOutcome {} else {
            XCTFail("F-01: Healthy reveal must succeed after 16 stalled reveal probes, got \(String(describing: revealOutcome))")
        }

        let releaseOpen = DispatchSemaphore(value: 0)
        defer { for _ in 0..<30 { releaseOpen.signal() } }
        DocumentOpenSupport.resolutionTimeoutForTesting = 0.05
        DocumentOpenSupport.resolverForTesting = { url in
            if url.lastPathComponent.hasPrefix("f01-sat-open-") {
                _ = releaseOpen.wait(timeout: .now() + 5.0)
            }
            return .success(url)
        }
        var openTimeouts = 0
        for batch in 0..<4 {
            let before = openTimeouts
            for j in 0..<6 {
                let hung = isolation.rootDirectory.appendingPathComponent("f01-sat-open-\(batch)-\(j).md")
                DocumentOpenSupport.resolveForOpeningAsync(hung) { res in
                    if case .failure = res { openTimeouts += 1 }
                }
            }
            XCTAssertTrue(waitUntil(timeout: 5.0) { openTimeouts == before + 6 })
        }
        DocumentOpenSupport.resolutionTimeoutForTesting = 2.0
        var healthyOpen: Result<URL, Error>?
        DocumentOpenSupport.resolveForOpeningAsync(healthyURL) { healthyOpen = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { healthyOpen != nil })
        if case .success(let resolved) = healthyOpen {
            XCTAssertEqual(resolved.standardizedFileURL, healthyURL.standardizedFileURL)
        } else {
            XCTFail("F-01: Healthy open must succeed after 24 stalled resolutions, got \(String(describing: healthyOpen))")
        }
    }

    // MARK: - F-02 (P2): LocalSchemeHandler live-generation reserve serves healthy image after 20 blocked reads

    func testF02_LocalSchemeHandlerServesHealthyImageInNewGenerationAfterTwentyBlockedReads() throws {
        let rawDir = isolation.rootDirectory.appendingPathComponent("f02-scheme", isDirectory: true)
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

        var hungFiles: [URL] = []
        var hungResources: [AuthorizedLocalResource] = []
        var hungPaths: Set<String> = []
        for i in 0..<20 {
            let f = dir.appendingPathComponent("hung-\(i).png")
            try pngBytes.write(to: f)
            let res = try makeAuth(f)
            hungFiles.append(f)
            hungResources.append(res)
            hungPaths.insert(res.canonicalPath)
        }
        let healthyFile = dir.appendingPathComponent("healthy-gen2.png")
        try pngBytes.write(to: healthyFile)
        let healthyRes = try makeAuth(healthyFile)

        let releaseHung = DispatchSemaphore(value: 0)
        defer { for _ in 0..<24 { releaseHung.signal() } }

        let handler = LocalSchemeHandler()
        handler.readTimeoutForTesting = 0.05
        handler.readResourceOverride = { resource, _, _ in
            if hungPaths.contains(resource.canonicalPath) {
                _ = releaseHung.wait(timeout: .now() + 5.0)
            }
            return pngBytes
        }
        handler.setAuthorizedResources(hungResources, baseDirectory: dir, renderVersion: 1)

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

        func schemeURL(_ file: URL, v: Int) -> URL {
            var c = URLComponents()
            c.scheme = "local-md"
            c.host = ""
            c.path = file.path
            c.queryItems = [URLQueryItem(name: "v", value: "\(v)")]
            return c.url!
        }

        let webView = WKWebView(frame: .zero)
        // Saturate 16 stalled + 4 active = 20 blocked reads across 5 waves of 4.
        for wave in 0..<5 {
            var tasks: [MockSchemeTask] = []
            for j in 0..<4 {
                let t = MockSchemeTask(url: schemeURL(hungFiles[wave * 4 + j], v: 1))
                tasks.append(t)
                handler.webView(webView, start: t)
            }
            XCTAssertTrue(waitUntil(timeout: 2.0) { tasks.allSatisfy { $0.error != nil } })
        }

        // Rotate to generation 2 with a healthy image -> MUST succeed immediately on the live-generation reserve!
        handler.setAuthorizedResources([healthyRes], baseDirectory: dir, renderVersion: 2)
        let healthyTask = MockSchemeTask(url: schemeURL(healthyFile, v: 2))
        handler.webView(webView, start: healthyTask)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { healthyTask.finished || healthyTask.error != nil },
            "F-02: Healthy image in new generation must not be starved when 16+ stalled reads saturate quota"
        )
        XCTAssertNil(healthyTask.error)
        XCTAssertTrue(healthyTask.finished)
        XCTAssertEqual(healthyTask.receivedData, pngBytes)

        for _ in 0..<24 { releaseHung.signal() }
        handler.waitForResourceQueueForTesting()
    }

    // MARK: - F-03 (P2): Superseding 4 blocked image analyses marks their slots timed out for immediate bounded fallback

    @MainActor
    func testF03_FourSupersededBlockedImageAnalysesMarkSlotsTimedOutForFastFallback() throws {
        PreviewViewController.maxPhysicalImageAnalysesGlobalForTesting = 4
        PreviewViewController.maxPhysicalImageAnalysesPerPathForTesting = 1

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.webView?.stopLoading()
        vc.setPreviewModeForTesting(.expanded)
        // Long 4s analysis timeout so we prove the 5th healthy doc takes the <=0.25s fast fallback
        // (because superseded slots were marked timedOut) rather than sitting for 4 seconds!
        vc.imageAnalysisTimeoutIntervalForTesting = 4.0
        vc.asyncScriptRunnerForTesting = { _, cb in cb(.success(["status": ["status": "completed"]])) }
        vc.evalScriptRunnerForTesting = { _, cb in cb(true, nil) }

        let enteredSem = DispatchSemaphore(value: 0)
        let releaseBlocked = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { releaseBlocked.signal() } }

        vc.imageAnalysisRunnerForTesting = { url, _, _ in
            if url.lastPathComponent.hasPrefix("f03-hung-") {
                enteredSem.signal()
                _ = releaseBlocked.wait(timeout: .now() + 8.0)
            }
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: url.deletingLastPathComponent(),
                prefixAliases: []
            )
        }

        // Open 4 distinct image-bearing docs on a hung volume and switch BEFORE the 4s deadline!
        for i in 0..<4 {
            let hung = isolation.rootDirectory.appendingPathComponent("f03-hung-\(i).md")
            try "# Hung \(i)\n![pic](pic-\(i).png)\n".write(to: hung, atomically: true, encoding: .utf8)
            let prep = expectation(description: "prep hung \(i)")
            vc.preparePreviewOfFile(at: hung) { _ in prep.fulfill() }
            wait(for: [prep], timeout: 3.0)
            if i == 0 {
                vc.deliverRendererReadyHandshakeForTesting()
            }
            XCTAssertEqual(enteredSem.wait(timeout: .now() + 2.0), .success)
        }
        XCTAssertEqual(PreviewViewController.activePhysicalImageAnalysesCountForTesting, 4)

        // 5th healthy document: MUST take immediate bounded fallback (<=0.25s), NOT sit for 4s!
        let healthy = isolation.rootDirectory.appendingPathComponent("f03-healthy-5.md")
        try "# Healthy 5\n![ok](ok.png)\n".write(to: healthy, atomically: true, encoding: .utf8)
        let t0 = Date()
        let prepHealthy = expectation(description: "prep healthy 5")
        vc.preparePreviewOfFile(at: healthy) { _ in prepHealthy.fulfill() }
        wait(for: [prepHealthy], timeout: 3.0)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { vc.hasCommittedUsableRenderForTesting && vc.lastCommittedPreviewContentForTesting == "# Healthy 5\n![ok](ok.png)\n" },
            "F-03: 5th healthy doc must commit fast fallback when 4 superseded slots are marked timed out"
        )
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.5, "F-03: Fast fallback must not wait for the full 4.0s analysis deadline")

        // Releasing all 4 superseded workers frees all 4 slots cleanly to 0!
        for _ in 0..<8 { releaseBlocked.signal() }
        XCTAssertTrue(waitUntil(timeout: 3.0) { PreviewViewController.activePhysicalImageAnalysesCountForTesting == 0 })
    }
}
