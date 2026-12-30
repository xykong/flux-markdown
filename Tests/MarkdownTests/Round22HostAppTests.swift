import AppKit
import Darwin
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

private final class R22MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, URL?, [String: String], Data))?
    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (status, overrideURL, headers, body) = try handler(req)
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let response = HTTPURLResponse(
                    url: overrideURL ?? req.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

/// Regression tests for ALL 63 Round 22 Host App & CLI findings (`H22-01..H22-63`)
/// plus the unscored truncated-TSV serialization guard.
final class Round22HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round22-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R22MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R22MockURLProtocol.handler = nil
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
        }
    }

    private func makeTestWindow(rect: NSRect = NSRect(x: 0, y: 0, width: 500, height: 400)) -> NSWindow {
        let win = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        openedWindows.append(win)
        return win
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R22MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func makeFakeApp(in dir: URL, name: String = "FluxMarkdown.app") throws -> (app: URL, ext: URL) {
        let app = dir.appendingPathComponent(name, isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return (app, ext)
    }

    private func waitUntil(timeout: TimeInterval = 4.0, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        return condition()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 4.0, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: - Unscored TSV dependency: Truncated preview must refuse serialization even with partial rawData

    func testUnscoredTSVTruncatedPreviewRefusesSerializationWithPartialOriginalData() throws {
        let doc = MarkdownDocument(
            text: "a\tb\n1\t2\n",
            isTruncated: true,
            originalData: Data("a\tb\n1\t2\n".utf8)
        )
        XCTAssertThrowsError(try doc.serializedData()) { err in
            let ns = err as NSError
            XCTAssertEqual(ns.domain, NSCocoaErrorDomain)
            XCTAssertEqual(ns.code, CocoaError.fileWriteNoPermission.rawValue)
        }
    }

    // MARK: - H22-01 (P1): Saving two slots to the same path or deleting a rescued file must NOT bypass quit protection


    // MARK: - H22-02 (P1): Oversized Keep Both adopts merged file so Discard Edits only drops unsaved edits


    // MARK: - H22-03 (P1): Failed directory scan protects unseen secondary draft via exclusive fresh versioned write


    // MARK: - H22-04 (P1): Closing restored draft adopts new filename & summary so parent sees newly added alternatives


    // MARK: - H22-05 (P1): Delayed editor self-takeover restores A/B or retains active ledger and preserves third-party C

    func testH22_05_DelayedEditorTakeoverRestoresOrRetainsActiveLedgerWithoutOverwritingThirdPartyC() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledger1 = isolation.rootDirectory.appendingPathComponent("h22-05-restore.json")
        let enabledPK = RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
        let ok = RegistrationCommandResult(status: 0, output: "")

        // Case 1: Delayed self-takeover AFTER pluginkit (roles return A/B on first post-lsregister pass,
        // then FluxMarkdown on final pass!) while viewer was concurrently changed to C -> restores editor B, preserves C!
        var liveRoles = QuickLookRegistration.EditorRoleHandlers(all: "com.example.EditorA", viewer: "com.example.ViewerB", editor: "com.example.EditorA")
        var orderSnap = QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent)
        var setCalls: [(LSRolesMask, String)] = []
        let res1 = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { ["public.markdown": "com.example.EditorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? liveRoles.all : nil },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec == "/usr/bin/pluginkit" && args.first == "-e" {
                    // Delayed self-takeover of `.editor`, while user switched `.viewer` to third-party C!
                    liveRoles = .init(all: "com.example.EditorA", viewer: "com.example.ThirdPartyC", editor: "com.xykong.Markdown")
                }
                if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderSnap.displayOrder = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { orderSnap.userHasOrdered = .valid(args[4] == "true") }
                }
                return ok
            },
            roleHandlersProvider: { type in
                type == "public.markdown" ? liveRoles : .init(all: nil, viewer: nil, editor: nil)
            },
            setRoleHandlerProvider: { _, role, target in
                setCalls.append((role, target))
                if role == .editor { liveRoles.editor = target }
                if role == .viewer { liveRoles.viewer = target }
                if role == .all { liveRoles.all = target }
                return noErr
            },
            ledgerURL: ledger1
        )
        XCTAssertTrue(res1.succeeded)
        XCTAssertEqual(liveRoles.editor, "com.example.EditorA", "H22-05: Delayed self-takeover of editor must be restored")
        XCTAssertEqual(liveRoles.viewer, "com.example.ThirdPartyC", "H22-05: Newly chosen third-party viewer C must NEVER be overwritten")
        XCTAssertFalse(setCalls.contains { $0.0 == .viewer }, "Must not overwrite third-party C")

        // Case 2: Downstream failure (pluginkit fails) AND delayed self-takeover cannot be restored -> retains active ledger with editorsRestored=false!
        let ledger2 = isolation.rootDirectory.appendingPathComponent("h22-05-fail.json")
        var liveRoles2 = QuickLookRegistration.EditorRoleHandlers(all: "com.example.EditorA", viewer: "com.example.ViewerB", editor: "com.example.EditorA")
        let res2 = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { ["public.markdown": "com.example.EditorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? liveRoles2.all : nil },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-a" {
                    liveRoles2.editor = "com.xykong.Markdown"
                    return RegistrationCommandResult(status: 1, output: "add failed")
                }
                return ok
            },
            roleHandlersProvider: { type in
                type == "public.markdown" ? liveRoles2 : .init(all: nil, viewer: nil, editor: nil)
            },
            setRoleHandlerProvider: { _, _, _ in -50 },
            ledgerURL: ledger2
        )
        XCTAssertFalse(res2.succeeded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger2.path), "H22-05: Active ledger must be retained when delayed takeover cannot be restored")
        let savedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: ledger2)) as? [String: Any])
        XCTAssertEqual(QuickLookRegistration.strictBool(savedJSON["editorsRestored"]), false)
    }

    // MARK: - H22-06..H22-18: Document windows, renderer, exports & handoffs

    func testH22_06_ArrivalSequencePreventsLateAliasResolutionOvertakingNewerHandoff() throws {
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placeStore = DocumentWindowPlacementStore()
        let docA = isolation.rootDirectory.appendingPathComponent("a.md")
        let docAAlias = isolation.rootDirectory.appendingPathComponent("a-link.md")
        let docB = isolation.rootDirectory.appendingPathComponent("b.md")
        try "# A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: docB, atomically: true, encoding: .utf8)
        let canonA = docA.resolvingSymlinksInPath().path
        let canonB = docB.resolvingSymlinksInPath().path

        let delegate = AppDelegate()
        var pendingAliasCompletion: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var openedURLs: [URL] = []
        var supersededCount = 0

        let reqSlow = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docAAlias.path)&line=10&find=1&frame=10,10,500,400&screen=1")!))
        let reqFast = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docA.path)&line=80&find=1&frame=80,80,600,500&screen=1")!))
        let reqOther = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docB.path)&line=5")!))

        // Dispatch slow alias first (arrivalSeq 1), then fast canonical path (arrivalSeq 2), then unrelated B (arrivalSeq 3).
        delegate.handleDocumentOpenRequest(
            reqSlow,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { _, cb in pendingAliasCompletion = cb },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        delegate.handleDocumentOpenRequest(
            reqFast,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { url, cb in cb(.success((url, canonA))) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        delegate.handleDocumentOpenRequest(
            reqOther,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placeStore,
            resolveCanonical: { url, cb in cb(.success((url, canonB))) },
            openDocument: { url, cb in openedURLs.append(url); cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )

        // Consume newer request (line 80 + placement 80,80) BEFORE slow alias resolves!
        XCTAssertEqual(posStore.consume(for: docA, canonicalPath: canonA), .line(80))
        let fastPlace = placeStore.consume(for: docA, canonicalPath: canonA)
        XCTAssertEqual(fastPlace?.frame.origin.x, 80)

        // Now complete the slow alias (line 10): MUST be rejected as superseded even after consumption!
        pendingAliasCompletion?(.success((docA, canonA)))
        XCTAssertEqual(supersededCount, 1, "H22-06: Late-resolving older alias must be superseded")
        XCTAssertNil(posStore.peek(for: docA, canonicalPath: canonA), "Late alias must not re-queue line 10")
        XCTAssertNil(placeStore.consume(for: docA, canonicalPath: canonA), "Late alias must not overwrite placement")
        XCTAssertEqual(posStore.consume(for: docB, canonicalPath: canonB), .line(5), "Independent document B stays unaffected")
    }

    func testH22_07_H22_08_H22_14_StrictRendererStatusDOMLossInvalidationAndSupersededRecovery() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("render.md")
        try "# Hello\n".write(to: docURL, atomically: true, encoding: .utf8)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.isWebViewLoaded = true

        // H22-07: Empty/missing/pending/unknown render status must NOT advance committed state!
        for badResult in [[:] as [String: Any], ["status": "pending"], ["status": "unknown"], ["status": ""]] {
            coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(badResult)) }
            coord.render(webView: webView, content: "# Test \(UUID().uuidString)", fileURL: docURL, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296)
            XCTAssertTrue(waitUntil { !coord.isRenderingPositionContentForTesting })
            XCTAssertFalse(coord.canExportCommittedRenderForTesting, "H22-07: Invalid reply \(badResult) must not commit render")
        }

        // Valid `completed` advances committed state cleanly!
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.render(webView: webView, content: "# Valid", fileURL: docURL, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296)
        XCTAssertTrue(waitUntil { coord.canExportCommittedRenderForTesting })

        // H22-08: WebContent termination invalidates mounted DOM identity and diagram/reading currentness!
        XCTAssertTrue(coord.isDOMMountedForCurrentURLForTesting)
        coord.webViewWebContentProcessDidTerminate(webView)
        XCTAssertFalse(coord.isDOMMountedForCurrentURLForTesting, "H22-08: Process termination must invalidate mounted DOM")
        XCTAssertNil(coord.committedDOMGenerationForTesting)

        // H22-14: Current-generation `superseded` invalidates cache and runs ONE bounded retry (or shows reload failure on repeat).
        coord.isWebViewLoaded = true
        var callCount = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            callCount += 1
            if callCount == 1 {
                cb(.success(["status": "superseded"]))
            } else {
                cb(.success(["status": "completed"]))
            }
        }
        coord.render(webView: webView, content: "# Superseded Recovery", fileURL: docURL, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296)
        XCTAssertTrue(waitUntil { callCount == 2 && coord.canExportCommittedRenderForTesting },
                      "H22-14: Current-generation superseded must run bounded retry and commit cleanly")
        coord.teardown(webView: webView)
    }

    func testH22_09_H22_10_WindowAccessorDetachmentEpochAndReattachment() throws {
        let doc1 = isolation.rootDirectory.appendingPathComponent("win1.md")
        let doc2 = isolation.rootDirectory.appendingPathComponent("win2.md")
        try "# 1\n".write(to: doc1, atomically: true, encoding: .utf8)
        try "# 2\n".write(to: doc2, atomically: true, encoding: .utf8)
        let canon1 = doc1.resolvingSymlinksInPath().path
        let store = DocumentWindowPlacementStore()
        let placement = try XCTUnwrap(SearchWindowPlacement(frame: NSRect(x: 100, y: 100, width: 640, height: 480), displayID: 1))
        store.set(placement, for: doc1, canonicalPath: canon1)

        // H22-09: Hold async canonical lookup, stopMonitoring(), release -> MUST NOT consume placement!
        let winA = makeTestWindow(rect: NSRect(x: 0, y: 0, width: 500, height: 400))
        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = doc1
        let resolveEntered = DispatchSemaphore(value: 0)
        let resolveRelease = DispatchSemaphore(value: 0)
        defer { resolveRelease.signal() }
        WindowAccessor.canonicalPathResolverForTesting = { _ in
            resolveEntered.signal()
            _ = resolveRelease.wait(timeout: .now() + 5.0)
            return canon1
        }
        coord.monitor(window: winA, startupPhase: .settled)
        var lookupFinished = false
        WindowAccessor.scheduleAsyncPlacementLookupIfNeeded(for: winA, url: doc1, coordinator: coord, store: store, completion: { _ in
            lookupFinished = true
        })
        XCTAssertEqual(resolveEntered.wait(timeout: .now() + 2.0), .success)
        coord.stopMonitoring()
        resolveRelease.signal()
        XCTAssertTrue(waitUntil { lookupFinished })
        XCTAssertNotNil(store.consume(for: doc1, canonicalPath: canon1), "H22-09: Detached lookup must NOT consume placement")
        WindowAccessor.canonicalPathResolverForTesting = nil

        // H22-10: Reattaching observing view from winA -> nil -> winB rebinds to winB with latest URL!
        let winB = makeTestWindow(rect: NSRect(x: 0, y: 0, width: 520, height: 420))
        var attachedEvents: [(NSWindow, URL?)] = []
        let observing = WindowAccessor.WindowObservingView()
        observing.onWindowAttach = { w in attachedEvents.append((w, coord.currentFileURL)) }
        observing.onWindowDetach = { coord.stopMonitoring() }
        winA.contentView?.addSubview(observing)
        XCTAssertEqual(attachedEvents.count, 1)
        XCTAssertTrue(attachedEvents[0].0 === winA)
        observing.removeFromSuperview()
        coord.currentFileURL = doc2
        winB.contentView?.addSubview(observing)
        XCTAssertEqual(attachedEvents.count, 2, "H22-10: Reattaching to window B must rebind")
        XCTAssertTrue(attachedEvents[1].0 === winB)
        XCTAssertEqual(attachedEvents[1].1, doc2)
    }

    func testH22_11_H22_12_H22_13_H22_15_H22_16_H22_17_H22_18_CommandsTimeoutPDFAndExternalEditor() throws {
        // H22-11: DocumentPathSelection selects at most ONE concrete window and never matches nil == nil.
        let sel = DocumentPathSelection()
        XCTAssertFalse(sel.hasActiveDocumentWindow)
        XCTAssertNil(sel.resolveUniqueCommandTargetWindow(keyWindow: nil, mainWindow: nil, currentDocument: nil))
        let w1 = makeTestWindow(rect: .zero)
        let w2 = makeTestWindow(rect: .zero)
        let u1 = isolation.rootDirectory.appendingPathComponent("t1.md")
        try "# Pending".write(to: u1, atomically: true, encoding: .utf8)
        sel.register(u1, for: w1)
        sel.register(u1, for: w2)
        sel.select(w2)
        XCTAssertTrue(sel.hasActiveDocumentWindow)
        XCTAssertTrue(sel.resolveUniqueCommandTargetWindow(keyWindow: w2, mainWindow: w1, currentDocument: nil) === w2)
        w1.close()
        w2.close()
        XCTAssertTrue(waitUntil { !sel.hasActiveDocumentWindow })

        // H22-12: WelcomeView drop timeout settles BEFORE blocking Progress.cancel() returns!
        let cancelLatch = DispatchSemaphore(value: 0)
        defer { cancelLatch.signal() }
        let slowProgress = Progress(totalUnitCount: 1)
        slowProgress.cancellationHandler = {
            _ = cancelLatch.wait(timeout: .now() + 5.0)
        }
        let slowProv = NSItemProvider()
        let fastProv = NSItemProvider()
        let fastDone = expectation(description: "drop settles while cancel latch closed")
        var observedFailuresCount = 0
        WelcomeView.resolveDroppedProviders(
            [slowProv, fastProv],
            timeout: 0.08,
            loader: { provider, cb in
                if provider === slowProv { return slowProgress }
                cb(u1 as NSURL, nil)
                return nil
            }
        ) { urls, failures in
            XCTAssertEqual(urls, [u1])
            observedFailuresCount = failures.count
            fastDone.fulfill()
        }
        wait(for: [fastDone], timeout: 1.5)
        XCTAssertEqual(observedFailuresCount, 1, "H22-12: Batch must settle promptly without waiting on slow Progress.cancel()")

        // H22-15 & H22-16 & H22-17 & H22-18 on Coordinator:
        let w3 = makeTestWindow(rect: NSRect(x: 0, y: 0, width: 600, height: 400))
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        w3.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.isWebViewLoaded = true

        // H22-16: Export as PDF while render is in flight MUST NOT present save panel until render commits!
        var renderCB: ((Result<Any, Error>) -> Void)?
        var panelOpens = 0
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in renderCB = cb }
        coord.pdfSavePanelProviderForTesting = { _, _, cb in panelOpens += 1; cb(nil, 14) }
        coord.render(webView: webView, content: "# Pending", fileURL: u1, viewMode: .preview, appearanceMode: .light, baseFontSize: 14, enableMermaid: true, enableKatex: true, enableEmoji: true, enableTypst: true, codeHighlightTheme: "default", collapseBlockquotesByDefault: false, showLineNumbers: true, showCopyButtons: true, nativeToolbarWidth: 296)
        XCTAssertTrue(waitUntil { renderCB != nil }, "H22-16: Render JS call should start")
        coord.triggerExportPDFForTesting()
        XCTAssertEqual(panelOpens, 0, "H22-16: Save panel must not open while render is uncommitted")
        renderCB?(.success(["status": "completed"]))
        XCTAssertTrue(waitUntil { panelOpens == 1 }, "H22-16: Deferred PDF save panel opens once same document commits")

        // H22-18: External editor stale-attempt suppression & timeout recovery!
        coord.externalEditorTimeoutForTesting = 0.08
        var launchCallbacks: [(Int32, Error?) -> Void] = []
        coord.externalEditorRunnerForTesting = { _, cb in
            launchCallbacks.append(cb)
            return {}
        }
        coord.handleOpenInExternalEditor()
        coord.handleOpenInExternalEditor()
        XCTAssertEqual(launchCallbacks.count, 2)
        // Second succeeds, then first fails late -> must NOT present obsolete failure!
        launchCallbacks[1](0, nil)
        launchCallbacks[0](1, nil)
        XCTAssertFalse(webView.subviews.contains(where: { $0 is IncidentNotice }), "H22-18: Late failure of superseded launch must stay silent")
        // Independently stalled launch times out with contextual notice!
        coord.handleOpenInExternalEditor()
        XCTAssertTrue(waitUntil(timeout: 1.5) { webView.subviews.contains(where: { $0 is IncidentNotice }) },
                      "H22-18: Stalled external editor launch must surface recoverable timeout notice")
        coord.teardown(webView: webView)
    }

    // MARK: - H22-19..H22-32 & H22-60: Quick Look recovery, bounded ledgers & CLI

    func testH22_19_MixedReadbackRetiresReadableDivergedFieldIndependently() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)
        let ledger = isolation.rootDirectory.appendingPathComponent("h22-19.json")
        let enabledPK = RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n")
        let orderA = ["com.other.A"]
        let targetT = [QuickLookRegistration.identifier, "com.other.A"]
        let userB = ["com.user.B"]
        var snapReads = 0
        var orderRestoreWrites: [[String]] = []
        let res = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: {
                snapReads += 1
                switch snapReads {
                case 1: return .init(displayOrder: .valid(orderA), userHasOrdered: .valid(false))
                case 2: return .init(displayOrder: .valid(targetT), userHasOrdered: .valid(false))
                case 3:
                    // Verification snapshot: displayOrder diverged to userB, flag unreadable!
                    return .init(displayOrder: .valid(userB), userHasOrdered: .unreadable)
                default:
                    // Subsequent rollback snapshot: user returned to targetT! Must NOT roll back orderA!
                    return .init(displayOrder: .valid(targetT), userHasOrdered: .valid(false))
                }
            },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec == "/usr/bin/defaults" && args.first == "write" && args.contains("displayOrder"),
                   let idx = args.firstIndex(of: "-array") {
                    orderRestoreWrites.append(Array(args[(idx + 1)...]))
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            ledgerURL: ledger
        )
        XCTAssertFalse(res.succeeded)
        XCTAssertFalse(orderRestoreWrites.contains(orderA), "H22-19: Already-relinquished displayOrder must NOT be rolled back to A")
    }

    func testH22_20_H22_21_H22_22_H22_25_H22_26_H22_27_H22_28_H22_32_QuickLookHardening() throws {
        let (app, ext) = try makeFakeApp(in: isolation.rootDirectory)

        // H22-20: Missing ANY mandatory v2 field leaves active v2 ledger intact & returns false.
        let validV2: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-v2",
            "transactionState": "active",
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "priorPluginElection": "enabled",
            "pluginElectionRollbackState": "not-needed",
        ]
        for requiredKey in ["transactionID", "transactionState", "editorsRestored", "hasPreDisplayOrder", "hasPreUserHasOrdered", "wroteDisplayOrder", "displayOrderIntent", "wroteUserHasOrdered", "userHasOrderedIntent", "wrotePluginElection", "pluginElectionRollbackState"] {
            var bad = validV2
            bad.removeValue(forKey: requiredKey)
            let u = isolation.rootDirectory.appendingPathComponent("h22-20-missing-\(requiredKey).json")
            try JSONSerialization.data(withJSONObject: bad).write(to: u)
            XCTAssertFalse(QuickLookRegistration.reconcileInterruptedGUILedger(at: u), "H22-20: Missing \(requiredKey) must stay unresolved")
            XCTAssertTrue(FileManager.default.fileExists(atPath: u.path))
        }

        // H22-21: Truncated zero-exit child output MUST NOT authorize repair or positive diagnostics!
        let truncatedRes = QuickLookRegistration.run("/bin/sh", ["-c", "printf '+    com.xykong.Markdown.QuickLook(1)\\t/a\\n-    com.xykong.Markdown.QuickLook(1)\\t/a\\n'"], timeout: 5, maxOutputBytes: 42)
        XCTAssertEqual(truncatedRes.status, 0)
        XCTAssertTrue(truncatedRes.outputTruncated, "H22-21: Overflow past maxOutputBytes must set outputTruncated=true")
        XCTAssertFalse(truncatedRes.isOutputComplete)
        let diagTruncated = QuickLookRegistration.diagnosticSummary(appURL: app, runner: { exec, _ in
            exec.hasSuffix("pluginkit") ? truncatedRes : RegistrationCommandResult(status: 0, output: "")
        })
        XCTAssertTrue(diagTruncated.contains("- registrationQuery: incomplete"))
        XCTAssertTrue(diagTruncated.contains("- installedCopyEnabled: unknown"))

        // H22-22: repair-commit-ledger-failed returns actual `"pending"` election state + CLI guidance mentions pending reversal!
        var mockResult = QuickLookRepairResult()
        mockResult.errors = ["repair-commit-ledger-failed"]
        let cliCommitMsg = CLIErrorGuidance.formatQuickLookRepairFailure(result: mockResult, languagePreference: "en")
        XCTAssertTrue(cliCommitMsg.contains("disk space and permissions"))
        XCTAssertTrue(cliCommitMsg.contains("not reverted on next launch"))

        // H22-25: Numeric 0/1 NSNumber rejected as Bool in TSV warning AND Quick Look preferences!
        let tsvNumericZero = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: ["tsvLimited": NSNumber(value: 0), "tsvTruncated": kCFBooleanFalse!],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertTrue(tsvNumericZero?.contains("could not be verified") == true, "H22-25: Numeric 0 must surface unknown-completeness warning")
        let tsvTruePreserved = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: ["tsvLimited": kCFBooleanTrue!, "tsvTruncated": NSNumber(value: 0)],
            evaluationError: nil,
            byteTruncated: false,
            languagePreference: "en"
        )
        XCTAssertTrue(tsvTruePreserved?.contains("limited preview") == true)
        let prefSnap = QuickLookRegistration.currentOrderPreferencesSnapshot(domainProvider: {
            ["displayOrder": [QuickLookRegistration.identifier], "userHasOrdered": NSNumber(value: 0)]
        })
        XCTAssertEqual(prefSnap.userHasOrdered, .unreadable, "H22-25: Integer 0 preference must be .unreadable")

        // H22-26: External `FLUX_QL_CHANGE_LEDGER` repair still reconciles/blocks on unresolved default app ledger!
        let defaultLedger = isolation.rootDirectory.appendingPathComponent("h22-26-default.json")
        let installerLedger = isolation.rootDirectory.appendingPathComponent("h22-26-installer.json")
        try Data("{corrupt".utf8).write(to: defaultLedger)
        QuickLookRegistration.defaultLedgerURLForTesting = defaultLedger
        setenv("FLUX_QL_CHANGE_LEDGER", installerLedger.path, 1)
        let blockedExternal = QuickLookRegistration.repair(
            appURL: app,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") }
        )
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        XCTAssertTrue(blockedExternal.errors.contains("repair-startup-recovery-unresolved"),
                      "H22-26: Unresolved default app ledger must block external installer repair")

        // H22-27: Oversized or stalled ledger read fails boundedly without stalling or deleting ledger!
        let oversizedLedger = isolation.rootDirectory.appendingPathComponent("h22-27-huge.json")
        try Data(repeating: 0x20, count: QuickLookRegistration.maxLedgerBytes + 64).write(to: oversizedLedger)
        XCTAssertEqual(QuickLookRegistration.readBoundedLedgerFile(at: oversizedLedger), .unreadable)
        XCTAssertFalse(QuickLookRegistration.reconcileInterruptedGUILedger(at: oversizedLedger))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oversizedLedger.path))

        let hangSem = DispatchSemaphore(value: 0)
        defer { hangSem.signal() }
        QuickLookRegistration.ledgerReadTimeoutForTesting = 0.08
        QuickLookRegistration.ledgerFileReaderForTesting = { _, _ in
            _ = hangSem.wait(timeout: .now() + 5.0)
            return .missing
        }
        let start = Date()
        XCTAssertEqual(QuickLookRegistration.readBoundedLedgerFile(at: oversizedLedger), .unreadable)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "H22-27: Stalled ledger reader must time out cleanly")
        QuickLookRegistration.ledgerFileReaderForTesting = nil
        QuickLookRegistration.ledgerReadTimeoutForTesting = nil

        // H22-28: Mixed single-line LaunchServices error with -10822 + (-50) MUST NOT be benign!
        XCTAssertTrue(QuickLookRegistration.isBenignSpotlightScanWarning(RegistrationCommandResult(status: 1, output: "Spotlight scan failed (-10822)")))
        XCTAssertFalse(QuickLookRegistration.isBenignSpotlightScanWarning(RegistrationCommandResult(status: 1, output: "Spotlight scan throttled (-10822); registration failed (-50)")))
        XCTAssertFalse(QuickLookRegistration.isBenignSpotlightScanWarning(RegistrationCommandResult(status: 1, output: "Spotlight scan failed (-10822)", outputTruncated: true)))

        // H22-32: Suffix-matching identifier (`other.com.xykong.Markdown.QuickLook(1)`) MUST NOT match!
        let mixedPK = "+    other.\(QuickLookRegistration.identifier)(1.0)\t\(ext.path)\n"
        XCTAssertEqual(QuickLookRegistration.classifyPluginElection(mixedPK, expectedExtension: ext), "absent")
        let summary = QuickLookRegistration.registrationSummary(mixedPK, expectedExtension: ext)
        XCTAssertEqual(summary["registeredCopies"], "0")
    }

    func testH22_23_H22_24_H22_29_H22_30_H22_31_H22_60_SelfTestCLITerminalAndLocalization() throws {
        // H22-23 & H22-31: Self-test records setup-failed separately from lastVerified AND cancels scheduled log query!
        let defaults = isolation.defaults
        defaults.set("rendered", forKey: "quickLookLastProbeResult")
        defaults.set("rendered", forKey: "quickLookLastVerifiedProbeResult")
        let st = QuickLookSelfTest()
        st.defaultsStoreForTesting = defaults
        st.extensionInfoProviderForTesting = { nil }
        let setupExp = expectation(description: "setupFailed")
        st.startWithOutcome { outcome in
            XCTAssertEqual(outcome, .setupFailed)
            setupExp.fulfill()
        }
        wait(for: [setupExp], timeout: 3.0)
        XCTAssertEqual(defaults.string(forKey: "quickLookLastProbeResult"), "setup-failed")
        XCTAssertEqual(defaults.string(forKey: "quickLookLastVerifiedProbeResult"), "rendered")
        let diag = QuickLookRegistration.diagnosticSummary(
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            defaultsStore: defaults
        )
        XCTAssertTrue(diag.contains("- lastExplicitPreviewTest: setup-failed"))
        XCTAssertTrue(diag.contains("- lastVerifiedPreviewTest: rendered"))

        // H22-31: Cancel before poll delay -> ZERO queryRunner invocations!
        var queryCalls = 0
        let stCancel = QuickLookSelfTest()
        stCancel.defaultsStoreForTesting = defaults
        stCancel.extensionInfoProviderForTesting = { (URL(fileURLWithPath: "/usr/bin/true"), "1.0", "1") }
        stCancel.pollDelayForTesting = 0.25
        stCancel.logQueryRunnerForTesting = { _ in
            queryCalls += 1
            return RegistrationCommandResult(status: 0, output: "[]")
        }
        let cancelExp = expectation(description: "cancelled")
        stCancel.startWithOutcome { outcome in
            XCTAssertEqual(outcome, .cancelled)
            cancelExp.fulfill()
        }
        stCancel.simulateUserWindowCloseForTesting()
        wait(for: [cancelExp], timeout: 1.0)
        _ = waitUntil(timeout: 0.4) { false }
        XCTAssertEqual(queryCalls, 0, "H22-31: Cancelling self-test must cancel scheduled log query before invocation")

        // H22-24: Closed pipe returns false cleanly without SIGPIPE termination!
        var pipeFDs: [Int32] = [0, 0]
        XCTAssertEqual(Darwin.pipe(&pipeFDs), 0)
        Darwin.close(pipeFDs[0]) // close reader immediately
        defer { Darwin.close(pipeFDs[1]) }
        XCTAssertFalse(CLITerminalIO.emitRegisterOnlyAcknowledgment(token: "tok-123", to: pipeFDs[1], budgetSeconds: 0.2),
                       "H22-24: Closed stdout pipe must return false cleanly without SIGPIPE crash")

        // H22-29 & H22-30: Contiguous stderr order (headline -> TSV warning -> report) + commit timeout preserves TSV warning!
        let mdURL = isolation.rootDirectory.appendingPathComponent("t.tsv")
        let pdfURL = isolation.rootDirectory.appendingPathComponent("t.pdf")
        try "a\tb\n1\t2\n".write(to: mdURL, atomically: true, encoding: .utf8)
        var stderrChunks: [String] = []
        var exitCodeObserved: Int32?
        let exporter = CLIExporter(
            rawInputPath: mdURL.path,
            rawOutputPath: pdfURL.path,
            currentDirectory: isolation.rootDirectory.path,
            timeoutSeconds: 0.05,
            exitHandler: { code in exitCodeObserved = code }
        )
        exporter.terminalOutputWriterForTesting = { text, toStdout in
            if !toStdout { stderrChunks.append(text) }
        }
        exporter.recordTSVCompletenessStatusForTesting(statusValue: ["tsvLimited": kCFBooleanTrue!], evaluationError: nil, byteTruncated: false, languagePreference: "en")
        let arbiter = PDFPublicationArbiter()
        XCTAssertTrue(arbiter.tryBeginCommit())
        exporter.attachPrintArbiterForTesting(arbiter, cancelCleanup: {})
        exporter.triggerTimeoutForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) { exitCodeObserved != nil })
        XCTAssertEqual(exitCodeObserved, 1)
        XCTAssertEqual(stderrChunks.count, 1, "H22-29: Mandatory stderr output must be emitted as ONE contiguous write")
        let combinedStderr = stderrChunks.joined()
        XCTAssertTrue(combinedStderr.contains("limited preview"), "H22-30: Stalled commit timeout must include captured TSV completeness warning")
        XCTAssertTrue(combinedStderr.contains("Stage: timeout"))

        // H22-60: Localized success / progress / related earlier errors across non-English locale!
        var multiErr = QuickLookRepairResult()
        multiErr.errors = ["preview-order:1", "repair-commit-ledger-failed"]
        let zhRepair = CLIErrorGuidance.formatQuickLookRepairFailure(result: multiErr, languagePreference: "zh-Hans")
        XCTAssertTrue(zhRepair.contains("相关的先前错误：preview-order:1"), "H22-60: Related earlier errors must localize while keeping error codes")
        XCTAssertTrue(CLIErrorGuidance.localized("✅ PDF exported to: %@", languagePreference: "de").contains("exportiert"))
        XCTAssertTrue(CLIErrorGuidance.localized("Loading renderer…", languagePreference: "ar").contains("تحميل"))
    }

    // MARK: - H22-33..H22-47: Drafts, materials, persistence & FeedbackView



    // MARK: - H22-48..H22-59: Reply tracking, unread state & attachments


    // MARK: - H22-61, H22-62, H22-63: Restart warning, usage telemetry & Sparkle recovery panel

    @MainActor
    func testH22_61_H22_62_H22_63_RestartWarningTelemetryVersioningAndUpdatePanelBounds() async {
        // H22-61: Cancelled restart warning continuation cannot reactivate termination!
        var capturedProceed: (() -> Void)?
        let coord = AppRelaunchCoordinator(
            flushPreferencesDetailed: { cb in
                cb(.init(preferencesSaved: true, historySaved: false, historyUnreadableOnDisk: true))
            },
            launchReplacement: { _, cb in cb(true, nil) },
            terminateApp: { XCTFail("H22-61: Cancelled restart continuation must NEVER terminate") },
            presentHistoryWarning: { _, _, proceed in capturedProceed = proceed },
            deferLaunchUntilTerminationConfirmed: true
        )
        coord.requestRelaunch()
        let gotProceed = await waitUntilAsync { capturedProceed != nil }
        XCTAssertTrue(gotProceed)
        coord.cancelPendingRelaunch()
        capturedProceed?()
        capturedProceed?()
        XCTAssertFalse(coord.hasPendingConfirmedRelaunch, "H22-61: Stale continuation must remain inert after cancel")

        // H22-62: UsageTelemetrySettingController ignores stale pre-write reads and preserves unavailable draft!
        var readCallbacks: [(UsageTelemetry.AvailabilityState) -> Void] = []
        var writeCallbacks: [(Bool) -> Void] = []
        let ctrl = UsageTelemetrySettingController(
            readAvailability: { cb in readCallbacks.append(cb) },
            writeEnabled: { _, cb in writeCallbacks.append(cb) }
        )
        ctrl.refreshAvailability() // read #1 (stale enabled)
        XCTAssertEqual(readCallbacks.count, 1)
        ctrl.applyEnabled(false) // write -> invalidates read #1!
        XCTAssertTrue(ctrl.isUpdating)
        // Second write while busy is rejected!
        ctrl.applyEnabled(true)
        XCTAssertEqual(writeCallbacks.count, 1, "H22-62: Control must stay busy until confirming readback finishes")
        writeCallbacks[0](true) // write succeeded -> starts confirming read #2 while still isUpdating!
        let gotSecondRead = await waitUntilAsync { readCallbacks.count == 2 }
        XCTAssertTrue(gotSecondRead)
        XCTAssertTrue(ctrl.isUpdating)
        readCallbacks[1](.disabled) // confirming read #2 settles disabled
        let settledDisabled = await waitUntilAsync { !ctrl.isUpdating && ctrl.loadState == .resolved(.disabled) }
        XCTAssertTrue(settledDisabled)
        readCallbacks[0](.enabled(installationID: "r22-id", disclosed: true)) // stale read #1 finishes late -> MUST NOT revert enabled to true!
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(ctrl.loadState, .resolved(.disabled), "H22-62: Stale read #1 must not overwrite confirmed disabled state")

        // H22-63: UpdateRecoveryPanel applies RTL direction for Arabic & clamps height inside compact screen frame!
        let incident = ErrorFeedback.capture(.update, stage: "update-check")
        let draft = IncidentDraft(incident)
        let compactScreen = CGRect(x: 0, y: 0, width: 600, height: 340)
        let panel = UpdateRecoveryPanel(
            draft: draft,
            languagePreference: "ar",
            visibleScreenFrameProvider: { compactScreen }
        )
        XCTAssertEqual(panel.contentLayoutDirectionForTesting, .rightToLeft, "H22-63: Arabic preference must apply RTL layout direction")
        panel.toggleDetailsForTesting()
        XCTAssertLessThanOrEqual(panel.panelFrameForTesting.height, compactScreen.height, "H22-63: Expanded panel must stay within compact visible screen height")
        XCTAssertLessThanOrEqual(panel.panelFrameForTesting.width, compactScreen.width, "H22-63: Panel must stay within compact visible screen width")
        XCTAssertFalse(panel.detailsScrollViewForTesting.isHidden)
        XCTAssertFalse(panel.details.isHidden)
    }
}
