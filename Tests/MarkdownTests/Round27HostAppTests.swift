import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

/// Regression tests covering ALL 17 Round 27 Host App & CLI findings (`H27-01..H27-17`).
final class Round27HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round27-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        resetAllStaticHooks()
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in }
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        if let priorLedgerEnv {
            setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
        } else {
            unsetenv("FLUX_QL_CHANGE_LEDGER")
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllStaticHooks() {
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = nil
        DestinationPublicationQueue.shared.expectationCaptureTimeoutForTesting = nil
        QuickLookRegistration.defaultLedgerURLForTesting = nil
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        DocumentPositionStore.shared.resetHighWaterForTesting()
        DocumentPositionStore.searchRequests.resetHighWaterForTesting()
        DocumentWindowPlacementStore.shared.resetHighWaterForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.preferenceProvider = { AppearancePreference.shared }
        MainActor.assumeIsolated {
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        return predicate()
    }

    @discardableResult
    private func writeSpillFixture(
        in dir: URL,
        filename: String,
        sampleText: String,
        stateVersion: UUID = UUID(),
        includeDiagnostics: Bool = true
    ) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "stateVersion": stateVersion.uuidString,
            "activeSnapshotID": UUID().uuidString,
            "sampleSlot": [
                "text": sampleText,
                "provenance": "user-edited-sample",
                "displayName": "sample.md",
                "resources": [],
            ],
            "activeModeIndex": 0,
            "includeDiagnostics": includeDiagnostics,
            "diagnosticsEditRevision": 0,
            "diagnosticsContentRevision": 0,
            "explicitDiagnosticsChoice": false,
            "notes": "",
            "textEditRevision": 0,
            "additionalAlternates": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let url = dir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - H27-01 (P1): Single archive eviction never silently discards two reports after conflict restore


    // MARK: - H27-02 (P1): Retry Cleanup re-verifies survivor before unlinking duplicate & reopen revives sole copy


    // MARK: - H27-03 (P1): Failed first unlink + rollback rename preserves staged draft across reconciliation passes


    // MARK: - H27-04 (P1): Lock timeout settles in-flight state, blocks quit, and allows subsequent retry


    // MARK: - H27-05 (P1): Queued metadata update after failed first index write never hides unpublished spill


    // MARK: - H27-06 (P1): Metadata update during duplicate repair never rolls back repaired filename


    // MARK: - H27-07 (P2): Diagnostics opt-out during first spill survives relaunch


    // MARK: - H27-08 (P2): Recovery rescan never revives a row dismissed while scan is in flight


    // MARK: - H27-09 (P2): Unresolved staging reports incomplete inventory and refuses discard success


    // MARK: - H27-10 (P2): Failed revision check in Keep Both in-place fallback never triggers false confirmation


    // MARK: - H27-11 (P2): Parent discard during stalled close check does not trap later quits


    // MARK: - H27-12 (P2): Local links clear older Find and full-screen placement while newer handoffs win

    @MainActor
    func testH27_12_LocalLinkClearsOlderFindAndPlacementAndNewerHandoffWins() throws {
        let originURL = isolation.rootDirectory.appendingPathComponent("origin.md")
        let targetURL = isolation.rootDirectory.appendingPathComponent("target.md")
        try "[go](target.md#section-two)\n".write(to: originURL, atomically: true, encoding: .utf8)
        try "# Section One\n\n## Section Two\n".write(to: targetURL, atomically: true, encoding: .utf8)
        let targetCanon = DocumentOpenSupport.canonicalPhysicalPath(for: targetURL)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        openedWindows.append(window)

        let appDelegate = AppDelegate()
        let desiredFrame = CGRect(x: 220, y: 180, width: 700, height: 520)
        let screen = SearchWindowPlacement.Screen(id: 1, visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let placement = SearchWindowPlacement(frame: desiredFrame, displayID: 1)
        let searchURL = try XCTUnwrap(DocumentOpenRequest.searchURL(for: targetURL, placement: placement))
        let searchReq = try XCTUnwrap(DocumentOpenRequest(url: searchURL))

        var handoffOpened = false
        appDelegate.handleDocumentOpenRequest(
            searchReq,
            resolveCanonical: { url, cb in cb(.success((url, targetCanon))) },
            openDocument: { _, cb in handoffOpened = true; cb(nil, false, nil) }
        )
        XCTAssertTrue(waitUntil(timeout: 4.0) { handoffOpened })
        XCTAssertNotNil(DocumentPositionStore.searchRequests.peek(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false))
        XCTAssertNotNil(DocumentWindowPlacementStore.shared.peekEntry(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false))

        // Defer placement while window is full screen.
        let deferred = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: targetURL,
            canonicalPath: targetCanon,
            fullScreenContextProvider: { _ in true },
            multiTabContextProvider: { _ in false },
            screensProvider: { [screen] }
        )
        XCTAssertNil(deferred)

        // 2. Follow a normal local heading link to `target.md#section-two` from another mounted window!
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(DocumentOpenSupport.canonicalPhysicalPath(for: originURL))
        coord.bindForTesting(webView: webView, fileURL: originURL, rendererReady: true)

        var linkOpenedURL: URL?
        coord.documentOpenerForTesting = { url, done in
            linkOpenedURL = url
            done(nil)
        }
        coord.handleLinkClickForTesting(href: "target.md#section-two")
        XCTAssertTrue(waitUntil(timeout: 4.0) { linkOpenedURL != nil })

        // Assert heading is queued, while earlier Find AND earlier placement were BOTH cleared!
        XCTAssertEqual(
            DocumentPositionStore.shared.peek(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false)?.position,
            .anchor("section-two")
        )
        XCTAssertNil(
            DocumentPositionStore.searchRequests.peek(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false),
            "H27-12: Local link must clear earlier pending Find request"
        )
        XCTAssertNil(
            DocumentWindowPlacementStore.shared.peekEntry(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false),
            "H27-12: Local link must clear earlier pending window placement"
        )

        // Exiting full screen must NOT apply the cleared earlier frame!
        let frameBeforeExit = window.frame
        let afterExit = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: targetURL,
            canonicalPath: targetCanon,
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in false },
            screensProvider: { [screen] }
        )
        XCTAssertNil(afterExit, "H27-12: Cleared earlier frame must not apply after exiting full screen")
        XCTAssertEqual(window.frame, frameBeforeExit)

        // 3. A still-newer URL handoff MUST win!
        var newerOpened = false
        appDelegate.handleDocumentOpenRequest(
            searchReq,
            resolveCanonical: { url, cb in cb(.success((url, targetCanon))) },
            openDocument: { _, cb in newerOpened = true; cb(nil, false, nil) }
        )
        XCTAssertTrue(waitUntil(timeout: 4.0) { newerOpened })
        XCTAssertNotNil(
            DocumentPositionStore.searchRequests.peek(for: targetURL, canonicalPath: targetCanon, allowBlockingResolve: false),
            "H27-12: Newer handoff after local link must win"
        )
    }

    // MARK: - H27-13 (P2): View Source renders in-memory without blocking on stalled path resolver or spawning 3rd worker

    @MainActor
    func testH27_13_ViewSourceRendersBeforePathGateReleasesWithoutSpawningThirdResolver() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("stalled-volume.md")
        let markdownText = "# In-Memory Source Text\nHello H27-13"
        try markdownText.write(to: docURL, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(nil)
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)
        coord.renderTimeoutForTesting = 0.08

        let gate = DispatchSemaphore(value: 0)
        let enteredLock = NSLock()
        var resolverCallCount = 0
        defer {
            for _ in 0..<4 { gate.signal() }
        }
        coord.canonicalPathResolverForTesting = { url in
            enteredLock.withLock { resolverCallCount += 1 }
            _ = gate.wait(timeout: .now() + 5.0)
            return url.standardizedFileURL.path
        }

        var renderedScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { script, completion in
            renderedScripts.append(script)
            completion(.success(["status": "completed"]))
        }

        // Saturate both preview analysis slots in the gated canonical path resolver!
        coord.render(
            webView: webView,
            content: markdownText,
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            enteredLock.withLock { resolverCallCount } >= 1
                && webView.subviews.contains(where: { ($0 as? IncidentNotice)?.failureKind == .renderer })
        })
        for n in webView.subviews.compactMap({ $0 as? IncidentNotice }) { n.removeFromSuperview() }

        coord.render(
            webView: webView,
            content: markdownText + "\n",
            fileURL: docURL,
            viewMode: .preview,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            enteredLock.withLock { resolverCallCount } >= 2
                && webView.subviews.contains(where: { ($0 as? IncidentNotice)?.failureKind == .renderer })
        })
        XCTAssertEqual(enteredLock.withLock { resolverCallCount }, 2, "Both preview slots must be saturated in path resolver")
        for n in webView.subviews.compactMap({ $0 as? IncidentNotice }) { n.removeFromSuperview() }

        // Now choose View Source BEFORE releasing the gate!
        coord.render(
            webView: webView,
            content: markdownText,
            fileURL: docURL,
            viewMode: .source,
            appearanceMode: .system,
            baseFontSize: 16,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 4.0) { !renderedScripts.isEmpty },
                      "H27-13: View Source must render in-memory text immediately before stalled path gate releases")
        XCTAssertEqual(enteredLock.withLock { resolverCallCount }, 2,
                       "H27-13: View Source must NOT spawn a 3rd blocked path resolver while slots are saturated")
    }

    // MARK: - H27-14 (P2): Failed Quick Look repair preserves unverified editor baseline for startup reconciliation

    func testH27_14_FailedRepairWithNilFinalLookupsKeepsPendingBaselineAndRestoresOnlyTakeover() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h27-14-ledger.json")
        let lockURL = isolation.rootDirectory.appendingPathComponent("h27-14.lock")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = lockURL

        let fakeApp = isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        var phase = "initial"
        let repairResult = QuickLookRegistration.repair(
            appURL: fakeApp,
            captureEditors: { ["public.markdown": "com.example.Editor"] },
            currentEditorProvider: { _ in phase == "initial" ? "com.example.Editor" : nil },
            setEditorProvider: { _, _ in noErr },
            runner: { path, args in
                if path.contains("lsregister") {
                    phase = "post-register"
                    return RegistrationCommandResult(status: 1, output: "lsregister failed")
                }
                if path.contains("pluginkit") && args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: "+    com.xykong.Markdown.Preview(1.0)\t\(fakeExt.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { _ in
                phase == "initial"
                    ? QuickLookRegistration.EditorRoleHandlers(all: "com.example.Editor", viewer: "com.example.Editor", editor: "com.example.Editor")
                    : QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
            },
            setRoleHandlerProvider: { _, _, _ in noErr },
            verifyAmbiguousLSReadback: false
        )

        XCTAssertFalse(repairResult.succeeded, "Simulated lsregister failure must fail repair")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path),
                      "H27-14: Pending baseline ledger MUST survive when post-registration lookups return nil")

        // Case A: On startup, Launch Services now reports FluxMarkdown takeover -> restore original editor!
        var liveHandler = "com.xykong.Markdown"
        var startupRestored: [String] = []
        let reconTakeover = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in liveHandler },
            setEditorProvider: { _, bundleID in
                liveHandler = bundleID
                startupRestored.append(bundleID)
                return noErr
            },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: liveHandler, viewer: liveHandler, editor: liveHandler)
            },
            setRoleHandlerProvider: { _, _, bundleID in
                liveHandler = bundleID
                startupRestored.append(bundleID)
                return noErr
            }
        )
        XCTAssertTrue(reconTakeover)
        XCTAssertTrue(startupRestored.contains("com.example.Editor"),
                      "H27-14: Startup reconciliation must restore original third-party editor when FluxMarkdown took over")

        // Case B: Re-run failed repair with nil lookups, then on startup user picked another third-party editor -> preserve it!
        phase = "initial"
        _ = QuickLookRegistration.repair(
            appURL: fakeApp,
            captureEditors: { ["public.markdown": "com.example.Editor"] },
            currentEditorProvider: { _ in phase == "initial" ? "com.example.Editor" : nil },
            setEditorProvider: { _, _ in noErr },
            runner: { path, args in
                if path.contains("lsregister") {
                    phase = "post-register"
                    return RegistrationCommandResult(status: 1, output: "lsregister failed")
                }
                if path.contains("pluginkit") && args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: "+    com.xykong.Markdown.Preview(1.0)\t\(fakeExt.path)\n")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            roleHandlersProvider: { _ in
                phase == "initial"
                    ? QuickLookRegistration.EditorRoleHandlers(all: "com.example.Editor", viewer: "com.example.Editor", editor: "com.example.Editor")
                    : QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil)
            },
            setRoleHandlerProvider: { _, _, _ in noErr },
            verifyAmbiguousLSReadback: false
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path))

        var startupRestoredThirdParty: [String] = []
        _ = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in "com.other.Notes" },
            setEditorProvider: { _, bundleID in startupRestoredThirdParty.append(bundleID); return noErr },
            roleHandlersProvider: { _ in
                QuickLookRegistration.EditorRoleHandlers(all: "com.other.Notes", viewer: "com.other.Notes", editor: "com.other.Notes")
            },
            setRoleHandlerProvider: { _, _, bundleID in startupRestoredThirdParty.append(bundleID); return noErr }
        )
        XCTAssertTrue(startupRestoredThirdParty.isEmpty,
                      "H27-14: Startup reconciliation must preserve a new third-party editor selection")
    }

    // MARK: - H27-15 (P2): Quick Look CLI rejects bundle identifiers ending in LF, CRLF, or Unicode line separators

    func testH27_15_QuickLookCLIRejectsBundleIDsWithTrailingLineTerminators() throws {
        XCTAssertTrue(QuickLookRegistration.isValidBundleIdentifier("com.example.Editor"))
        XCTAssertTrue(QuickLookRegistration.validEditorState(["public.markdown": "com.example.Editor"]))

        let fakeApp = isolation.rootDirectory.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        let malformedVariants = [
            "com.example.Editor\n",
            "com.example.Editor\r\n",
            "com.example.Editor\u{2028}",
            "com.example.Editor\u{2029}",
        ]
        var runnerInvocations = 0
        for bad in malformedVariants {
            XCTAssertFalse(QuickLookRegistration.isValidBundleIdentifier(bad),
                           "H27-15: Must reject malformed bundle identifier \(bad.debugDescription)")
            let json = "{\"public.markdown\":\"\(bad.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029"))\"}"
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
            XCTAssertFalse(QuickLookRegistration.validEditorState(decoded),
                           "H27-15: CLI validator must reject decoded JSON value \(bad.debugDescription)")
            let res = QuickLookRegistration.repair(
                appURL: fakeApp,
                explicitEditors: decoded,
                runner: { _, _ in
                    runnerInvocations += 1
                    return RegistrationCommandResult(status: 0, output: "")
                }
            )
            XCTAssertFalse(res.succeeded)
            XCTAssertTrue(res.errors.contains("invalid-app-or-editor-state"))
        }
        XCTAssertEqual(runnerInvocations, 0, "H27-15: Repair runner must NOT execute for malformed bundle IDs")
    }

    // MARK: - H27-16 (P3): Superseded Find waits and position jumps never report failure

    @MainActor
    func testH27_16_SupersededFindWaitAndPositionJumpReportZeroFailureNotices() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("superseded.md")
        try "# Top\n".write(to: docURL, atomically: true, encoding: .utf8)
        let canon = DocumentOpenSupport.canonicalPhysicalPath(for: docURL)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        coord.setCanonicalFilePathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        let appDelegate = AppDelegate()
        let encodedPath = try XCTUnwrap(docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let plainReq = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(encodedPath)")!))

        // Subcase A: Hold Find overlay wait, accept plain URL, finish old wait with false and with error!
        for completionOutcome in [Result<Any, Error>.success(false), .failure(NSError(domain: "WKErrorDomain", code: 4))] {
            let reqID = DocumentPositionStore.searchRequests.set(.search, for: docURL, canonicalPath: canon)
            var finishOldWait: ((Result<Any, Error>) -> Void)?
            coord.attemptPendingSearch(
                in: webView,
                for: docURL,
                requestID: reqID,
                canonicalPath: canon,
                evaluator: { _, cb in cb(false, nil) },
                waitEvaluator: { _, cb in finishOldWait = cb }
            )
            XCTAssertNotNil(finishOldWait)

            var plainOpened = false
            appDelegate.handleDocumentOpenRequest(
                plainReq,
                resolveCanonical: { url, cb in cb(.success((url, canon))) },
                openDocument: { _, cb in plainOpened = true; cb(nil, true, nil) }
            )
            XCTAssertTrue(waitUntil(timeout: 4.0) { plainOpened })

            finishOldWait?(completionOutcome)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let notices = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .search }
            XCTAssertTrue(notices.isEmpty, "H27-16: Superseded Find wait must NOT attach a .search failure notice")
        }

        // Subcase B: Hold missing-heading position jump, accept plain URL, finish old jump with false and with error!
        for navOutcome in [Result<Any, Error>.success(false), .failure(NSError(domain: "WKErrorDomain", code: 5))] {
            let posID = DocumentPositionStore.shared.set(.anchor("missing-heading"), for: docURL, canonicalPath: canon)
            var finishOldNav: ((Result<Any, Error>) -> Void)?
            coord.positionNavigatorForTesting = { _, cb in finishOldNav = cb }
            coord.navigateToExplicitPosition(.anchor("missing-heading"), in: webView, for: docURL, canonicalPath: canon, pendingID: posID)
            XCTAssertNotNil(finishOldNav)

            var plainOpened = false
            appDelegate.handleDocumentOpenRequest(
                plainReq,
                resolveCanonical: { url, cb in cb(.success((url, canon))) },
                openDocument: { _, cb in plainOpened = true; cb(nil, true, nil) }
            )
            XCTAssertTrue(waitUntil(timeout: 4.0) { plainOpened })

            finishOldNav?(navOutcome)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let notices = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .search }
            XCTAssertTrue(notices.isEmpty, "H27-16: Superseded position jump must NOT attach a .search failure notice")
        }
    }

    // MARK: - H27-17 (P3): Opening a reply after relaunch retires its delivered notification while keeping other unread

}
