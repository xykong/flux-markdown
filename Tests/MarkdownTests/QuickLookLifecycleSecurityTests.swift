import AppKit
import WebKit
import XCTest

@MainActor
final class QuickLookLifecycleSecurityTests: XCTestCase {
    private var isolatedPrefDir: URL?
    private var isolatedPrefSuite: String?
    private var previousPrefsProvider: (() -> AppearancePreference)?
    private var previousBootstrapper: ((String) -> Void)?

    override func setUpWithError() throws {
        try super.setUpWithError()
        // B5-36: Isolate both defaultAppearancePreferencesProvider and localizationBootstrapper
        // BEFORE any PreviewViewController construction so real home preferences and AppleLanguages are untouched.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-lifecycle-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "com.fluxmarkdown.test.qllifecycle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: dir.appendingPathComponent("prefs.plist")),
            localStore: defaults,
            migrateFromAppGroup: false,
            history: nil
        )
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        isolatedPrefDir = dir
        isolatedPrefSuite = suite
        previousPrefsProvider = PreviewViewController.defaultAppearancePreferencesProvider
        previousBootstrapper = PreviewViewController.localizationBootstrapper
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
    }

    override func tearDownWithError() throws {
        if let prev = previousPrefsProvider { PreviewViewController.defaultAppearancePreferencesProvider = prev }
        if let prevBoot = previousBootstrapper { PreviewViewController.localizationBootstrapper = prevBoot }
        if let suite = isolatedPrefSuite { UserDefaults().removePersistentDomain(forName: suite) }
        if let dir = isolatedPrefDir { try? FileManager.default.removeItem(at: dir) }
        try super.tearDownWithError()
    }

    private func projectRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - Q1: Lifecycle & WebView teardown safety

    func testPrepareFollowedByImmediateDisappearCancelsCleanlyWithoutCrash() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-q1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("doc.md")
        try "# Hello".write(to: file, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()
        _ = controller.view
        XCTAssertNotNil(controller.webView)

        var completionCount = 0
        var receivedError: Error?
        let done = expectation(description: "prepare completed")
        controller.preparePreviewOfFile(at: file) { error in
            completionCount += 1
            receivedError = error
            done.fulfill()
        }
        // Disappear synchronously BEFORE the queued main-queue block in preparePreviewOfFile executes.
        controller.viewWillDisappear()
        XCTAssertNil(controller.webView)
        XCTAssertFalse(controller.isWebViewLoaded)

        wait(for: [done], timeout: 2)
        // Drain another main-queue turn to verify the queued async block does not crash or double-complete.
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { drained.fulfill() }
        wait(for: [drained], timeout: 2)

        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual((receivedError as NSError?)?.code, CocoaError.userCancelled.rawValue)
    }

    func testSupersededPrepareCancelsFirstExactlyOnceAndReuseRecreatesWebView() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-q1-reuse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B".write(to: fileB, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()
        _ = controller.view
        controller.viewWillDisappear()
        XCTAssertNil(controller.webView)

        var firstCalls = 0
        var firstError: Error?
        let secondDone = expectation(description: "second prepare completed")
        var secondError: Error?

        controller.preparePreviewOfFile(at: fileA) { err in
            firstCalls += 1
            firstError = err
        }
        XCTAssertNotNil(controller.webView, "Reusing controller after disappear must recreate WebView")

        controller.preparePreviewOfFile(at: fileB) { err in
            secondError = err
            secondDone.fulfill()
        }

        wait(for: [secondDone], timeout: 3)
        controller.viewWillDisappear()

        XCTAssertEqual(firstCalls, 1)
        XCTAssertEqual((firstError as NSError?)?.code, CocoaError.userCancelled.rawValue)
        XCTAssertNil(secondError)
        XCTAssertEqual(controller.currentURL, fileB)
    }

    // MARK: - Q2 & Q11: Document switch revocation and notice isolation

    func testFailedSwitchToSecondDocumentRevokesFirstImageGrantsAndIgnoresStaleFailures() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-q2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = dir.appendingPathComponent("ok.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)
        let missingFile = dir.appendingPathComponent("missing.md")

        let controller = PreviewViewController()
        _ = controller.view
        defer { controller.viewWillDisappear() }

        let handler = try XCTUnwrap(controller.localSchemeHandler)
        handler.baseDirectory = dir
        handler.allowedFileURLs = [img]
        XCTAssertFalse(handler.allowedFileURLs.isEmpty)

        let staleGeneration = handler.currentAuthorizedResourcesSnapshot().generation
        let done = expectation(description: "missing file prepared")
        controller.preparePreviewOfFile(at: missingFile) { _ in
            done.fulfill()
        }
        // Immediately after starting preparePreviewOfFile for B, A's resources must be revoked.
        XCTAssertTrue(handler.allowedFileURLs.isEmpty)
        XCTAssertNil(handler.baseDirectory)

        wait(for: [done], timeout: 3)
        // A's fileRead notice should be present, and firing A's stale generation callback must NOT displace it.
        let noticesBefore = controller.view.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(noticesBefore.first?.failureKind, .fileRead)

        handler.onReadFailureWithGeneration?(staleGeneration)
        let noticesAfter = controller.view.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(noticesAfter.first?.failureKind, .fileRead)
    }

    // MARK: - Q4: Early Follow does not cancel initial preparation

    func testEarlyFollowClickDuringPrepareDoesNotCancelInitialRead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-q4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("stream.md")
        try "# Stream\n\nline 1\n".write(to: file, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()
        _ = controller.view
        defer { controller.viewWillDisappear() }

        let done = expectation(description: "initial prepare finishes without cancellation")
        var prepareErr: Error?
        controller.preparePreviewOfFile(at: file) { err in
            prepareErr = err
            done.fulfill()
        }
        // Click Follow immediately while initial prepare is still queued/running.
        let followButton = controller.view.subviews.compactMap { $0 as? CircularToolbarButton }
            .first { $0.accessibilityLabel() == "Follow Changes" }
        XCTAssertNotNil(followButton)
        followButton?.performClick(nil)
        XCTAssertEqual(followButton?.state, .on)

        wait(for: [done], timeout: 3)
        XCTAssertNil(prepareErr, "Early Follow activation must not cancel preparePreviewOfFile")
        XCTAssertEqual(followButton?.state, .on)
    }

    // MARK: - Q9: Process termination & failed render readiness

    func testWebContentProcessTerminationClearsReadyStateAndAttachesNotice() {
        let controller = PreviewViewController()
        _ = controller.view
        defer { controller.viewWillDisappear() }

        controller.isWebViewLoaded = true
        controller.isSearchReady = true
        let webView = controller.webView!

        controller.webViewWebContentProcessDidTerminate(webView)
        XCTAssertFalse(controller.isWebViewLoaded)
        XCTAssertFalse(controller.isSearchReady)
        XCTAssertTrue(controller.view.subviews.contains { ($0 as? IncidentNotice)?.failureKind == .renderer })
    }

    // MARK: - B1 & B3: Logging privacy & XPC-only search handoff

    func testQuickLookAndBundleHandlerDoNotLogDynamicErrorsOrJSLogsPublicly() throws {
        let previewSource = try String(
            contentsOf: projectRoot().appendingPathComponent("Sources/MarkdownPreview/PreviewViewController.swift"),
            encoding: .utf8
        )
        let bundleSource = try String(
            contentsOf: projectRoot().appendingPathComponent("Sources/Shared/RendererBundleSchemeHandler.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(previewSource.contains("JS Log: %{private}@"))
        XCTAssertFalse(previewSource.contains("JS Log: %{public}@"))
        XCTAssertFalse(previewSource.contains("error.localizedDescription"))
        XCTAssertFalse(previewSource.contains("context.open(url)"),
                       "Quick Look must not fall back to unauthenticated extensionContext.open(url) with raw paths.")

        XCTAssertFalse(bundleSource.contains("fileURL.path, error.localizedDescription"))
        XCTAssertFalse(bundleSource.contains("Stopped renderer resource load: %{public}@"))
    }

    // MARK: - B4: Race-safe diagram clipboard copy

    func testDiagramBridgePreventsStaleAndExternalClipboardOverwrite() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()

        let service = DiagramExportService()
        var pendingCallbacks: [(Result<Data, Error>) -> Void] = []
        service.rasterizeOverride = { _, completion in
            pendingCallbacks.append(completion)
            return nil
        }

        let bridge = DiagramExportBridge(service: service, pasteboard: pasteboard)
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>"#
        var current = true

        let req1 = DiagramExportRequest(id: "1", generation: "genA", action: "copy", svg: svg)
        let req2 = DiagramExportRequest(id: "2", generation: "genA", action: "copy", svg: svg)
        bridge.handleRequest(req1, webView: webView, generation: "genA", fileURL: nil, quickLook: true, isCurrent: { current }, reload: {})
        bridge.handleRequest(req2, webView: webView, generation: "genA", fileURL: nil, quickLook: true, isCurrent: { current }, reload: {})
        XCTAssertEqual(pendingCallbacks.count, 2)

        // Complete request 2 first, then stale request 1 later.
        let png2 = Data("PNG_TWO".utf8)
        let png1 = Data("PNG_ONE".utf8)
        pendingCallbacks[1](.success(png2))
        XCTAssertEqual(pasteboard.data(forType: .png), png2)

        pendingCallbacks[0](.success(png1))
        XCTAssertEqual(pasteboard.data(forType: .png), png2, "Stale diagram 1 must not overwrite newer diagram 2")

        // External clipboard change while diagram 3 is rasterizing must not be overwritten.
        let req3 = DiagramExportRequest(id: "3", generation: "genA", action: "copy", svg: svg)
        bridge.handleRequest(req3, webView: webView, generation: "genA", fileURL: nil, quickLook: true, isCurrent: { current }, reload: {})
        XCTAssertEqual(pendingCallbacks.count, 3)

        pasteboard.clearContents()
        pasteboard.setString("User copied text", forType: .string)
        pendingCallbacks[2](.success(Data("PNG_THREE".utf8)))
        XCTAssertEqual(pasteboard.string(forType: .string), "User copied text")
        XCTAssertNil(pasteboard.data(forType: .png))

        // Generation change prevents late completion from touching pasteboard.
        let req4 = DiagramExportRequest(id: "4", generation: "genA", action: "copy", svg: svg)
        bridge.handleRequest(req4, webView: webView, generation: "genA", fileURL: nil, quickLook: true, isCurrent: { current }, reload: {})
        current = false
        pendingCallbacks[3](.success(Data("PNG_FOUR".utf8)))
        XCTAssertEqual(pasteboard.string(forType: .string), "User copied text")
    }

    // MARK: - B5: Localized invalid-diagram recovery button title

    func testInvalidDiagramRecoveryTitleIsLocalizedInAllQuickLookLanguages() throws {
        let invalidError = NSError(domain: "DiagramExport", code: 1)
        let titleKey = DiagramExportBridge.failureRecoveryTitle(for: invalidError, action: "copy")
        XCTAssertEqual(titleKey, "Reload")

        let root = projectRoot()
        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            let stringsURL = root.appendingPathComponent("Sources/MarkdownPreview/\(lang).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: stringsURL) as? [String: String])
            let localized = dict[titleKey]
            XCTAssertNotNil(localized, "Missing '\(titleKey)' in MarkdownPreview/\(lang).lproj")
            if lang != "en" {
                XCTAssertNotEqual(localized, "Reload File")
            }
        }
    }
}
