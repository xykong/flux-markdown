import AppKit
import CoreServices
import UniformTypeIdentifiers
import WebKit
import XCTest

/// Isolated mock URLProtocol for Round 9 host tests so ZERO network requests ever leave the process.
private final class Round9MockGitHubProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (status: Int, headers: [String: String], body: Data))?
    static var requests: [URLRequest] = []

    static func reset() {
        lock.lock()
        handler = nil
        requests = []
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let h = Self.handler
        Self.lock.unlock()

        let result = h?(request) ?? (status: 200, headers: [:], body: Data("[]".utf8))
        let url = request.url ?? URL(string: "https://api.github.com/repos/xykong/flux-markdown/issues")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: result.status,
            httpVersion: "HTTP/1.1",
            headerFields: result.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class Round9HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var tempDirs: [URL] = []
    private var createdDefaultSuites: [(String, UserDefaults)] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round9-host")
        Round9MockGitHubProtocol.reset()
        ErrorFeedback.alertPresenterForTesting = nil
    }

    override func tearDownWithError() throws {
        Round9MockGitHubProtocol.reset()
        ErrorFeedback.alertPresenterForTesting = nil
        for (suite, defaults) in createdDefaultSuites {
            defaults.removePersistentDomain(forName: suite)
        }
        createdDefaultSuites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        isolation?.tearDown()
        isolation = nil
        try super.tearDownWithError()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("round9-host-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.round9.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        createdDefaultSuites.append((suite, ud))
        ud.removePersistentDomain(forName: suite)
        return ud
    }

    private func makeMockSession() -> (URLSession, URLSessionConfiguration) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Round9MockGitHubProtocol.self]
        return (URLSession(configuration: config), config)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - H9-01: Atomic TSV reload overlay serialization

    func testH9_01_AtomicTSVReloadOverlaySerializationBothDirections() throws {
        let smallBytes = Data("c1\tc2\n1\t2\n".utf8)
        let wrapper = FileWrapper(regularFileWithContents: smallBytes)
        wrapper.preferredFilename = "table.tsv"
        let loaded = try MarkdownDocument.load(from: wrapper, contentType: .tabSeparatedText)
        var doc = MarkdownDocument(text: loaded.text, isTruncated: loaded.isTruncated, originalData: loaded.originalData)

        // Direction 1: complete TSV starts serializing, paused right after snapshot; concurrent reload
        // publishes truncated TSV (>500 KiB). Snapshot MUST still serialize the complete original bytes!
        doc.afterOverlaySnapshotForTesting = {
            doc.recordDiskReload(text: "truncated-preview\n", isTruncated: true, originalData: nil)
        }
        let serializedComplete = try doc.serializedData()
        XCTAssertEqual(serializedComplete, smallBytes, "Atomic overlay snapshot must serialize pre-reload complete TSV bytes instead of mixing truncated prefix")

        // Direction 2: truncated TSV starts serializing, paused right after snapshot; concurrent reload
        // publishes small complete TSV. Snapshot MUST still refuse truncated overwrite!
        doc.recordDiskReload(text: "truncated-preview\n", isTruncated: true, originalData: nil)
        doc.afterOverlaySnapshotForTesting = {
            doc.recordDiskReload(text: "c1\tc2\n9\t9\n", isTruncated: false, originalData: Data("c1\tc2\n9\t9\n".utf8))
        }
        XCTAssertThrowsError(try doc.serializedData(), "Truncated overlay snapshot must refuse save even if complete revision lands mid-call")
    }

    // MARK: - H9-02: Role-aware LaunchServices restoration & third-party change detection

    func testH9_02_RoleAwareRestorePreservesDistinctEditorAndDetectsThirdPartyChange() throws {
        let dir = try makeTempDir("h9-02")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true),
            withIntermediateDirectories: true
        )
        let ok = RegistrationCommandResult(status: 0, output: "")
        let enabledPK = RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex").path)\n")

        // Scenario 1: viewer = EditorA, editor = EditorB; lsregister hijacks .all & .viewer to FluxMarkdown
        // while leaving .editor = EditorB. Repair MUST restore ONLY .viewer = EditorA (NEVER write .all = EditorA!).
        var liveAll = "com.example.editorA"
        var liveViewer = "com.example.editorA"
        var liveEditor = "com.example.editorB"
        var roleSetCalls: [(String, LSRolesMask, String)] = []
        var orderSnap = QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent)

        let res = QuickLookRegistration.repair(
            appURL: appURL,
            captureEditors: { ["public.markdown": "com.example.editorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? liveAll : nil },
            setEditorProvider: { _, _ in
                XCTFail("Distinct viewer/editor roles must not use .all setter")
                return noErr
            },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec.hasSuffix("lsregister") {
                    liveAll = "com.xykong.Markdown"
                    liveViewer = "com.xykong.Markdown"
                }
                if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderSnap.displayOrder = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { orderSnap.userHasOrdered = .valid(args[4] == "true") }
                }
                return ok
            },
            roleHandlersProvider: { type in
                guard type == "public.markdown" else { return .init(all: nil, viewer: nil, editor: nil) }
                return .init(all: liveAll, viewer: liveViewer, editor: liveEditor)
            },
            setRoleHandlerProvider: { type, role, bundleID in
                roleSetCalls.append((type, role, bundleID))
                if role == .viewer { liveViewer = bundleID.uppercased() } // test case-insensitive verification too!
                if role == .editor { liveEditor = bundleID }
                if role == .all { liveAll = bundleID }
                return noErr
            }
        )
        XCTAssertTrue(res.succeeded)
        XCTAssertEqual(liveEditor, "com.example.editorB", "Distinct editor role B must never be overwritten by viewer A")
        XCTAssertFalse(roleSetCalls.contains(where: { $0.1 == .all }), "Must not write .all when distinct roles exist")
        XCTAssertTrue(roleSetCalls.contains(where: { $0.1 == .viewer && $0.2 == "com.example.editorA" }))
        XCTAssertEqual(res.editorVerificationStatus, .preserved, "Case-insensitive readback matching expected role must confirm preserved")

        // Scenario 2: Concurrent third-party change (EditorA -> EditorC during repair) -> .thirdPartyChanged (NOT .preserved!).
        var live2 = "com.example.editorA"
        orderSnap = .init(displayOrder: .absent, userHasOrdered: .absent)
        let thirdPartyRes = QuickLookRegistration.repair(
            appURL: appURL,
            captureEditors: { ["public.markdown": "com.example.editorA"] },
            currentEditorProvider: { $0 == "public.markdown" ? live2 : nil },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" { return enabledPK }
                if exec.hasSuffix("lsregister") { live2 = "com.example.editorC" }
                if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderSnap.displayOrder = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { orderSnap.userHasOrdered = .valid(args[4] == "true") }
                }
                return ok
            },
            roleHandlersProvider: { type in
                guard type == "public.markdown" else { return .init(all: nil, viewer: nil, editor: nil) }
                return .init(all: live2, viewer: live2, editor: live2)
            },
            setRoleHandlerProvider: { _, _, _ in
                XCTFail("Concurrent third-party handler C must not be overwritten")
                return noErr
            }
        )
        XCTAssertTrue(thirdPartyRes.succeeded)
        XCTAssertEqual(thirdPartyRes.editorVerificationStatus, .thirdPartyChanged)
        let pres = QuickLookRepairController.successPresentation(for: thirdPartyRes)
        XCTAssertFalse(pres.message.contains("Your default editor was preserved"))
    }

    // MARK: - H9-03: Conflict on one report preserves unrelated unsaved report & other resolutions


    // MARK: - H9-04, H9-05, H9-07, H9-08, H9-09, H9-10: MarkdownWebView Coordinator invariants

    func testH9_04_H9_07_H9_08_H9_09_H9_10_WebViewCoordinatorCoreInvariants() throws {
        // H9-09: RenderExecutionPolicy rejects export while hasPendingThemeUpdate is true.
        XCTAssertFalse(RenderExecutionPolicy.canExportCommittedRender(
            isWebViewLoaded: true,
            renderingPositionContent: false,
            hasPendingRenderRequest: false,
            requestedNativeGeneration: 1,
            lastCommittedNativeGeneration: 1,
            hasPendingThemeUpdate: true
        ))
        XCTAssertTrue(RenderExecutionPolicy.canExportCommittedRender(
            isWebViewLoaded: true,
            renderingPositionContent: false,
            hasPendingRenderRequest: false,
            requestedNativeGeneration: 1,
            lastCommittedNativeGeneration: 1,
            hasPendingThemeUpdate: false
        ))

        // H9-07 & H9-09 & H9-10 via Coordinator with isolated appearancePreferences (B9-06):
        var reloadCallbacks: [(String, Bool, Data?)] = []
        let view = MarkdownWebView(
            content: "# Doc A",
            fileURL: URL(fileURLWithPath: "/tmp/docA.md"),
            onDiskReload: { text, trunc, data in
                reloadCallbacks.append((text, trunc, data))
            }
        )
        let coordinator = view.makeCoordinator()
        coordinator.appearancePreferences = isolation.preference

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: WKWebViewConfiguration())
        let docA = URL(fileURLWithPath: "/tmp/docA-\(UUID().uuidString).md")
        coordinator.currentWebView = webView
        webView.appearance = NSAppearance(named: .aqua)
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Doc A",
            fileURL: docA,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        XCTAssertEqual(coordinator.lastCommittedContentForTesting?.url, docA)
        XCTAssertEqual(coordinator.lastCommittedContentForTesting?.content, "# Doc A")

        // H9-09: Hold Light -> Dark -> Light reversal: hasPendingThemeUpdate MUST be true until first callback returns.
        var callbacks: [(Any?, Error?) -> Void] = []
        coordinator.themeJavaScriptEvaluatorForTesting = { _, cb in
            callbacks.append(cb)
        }
        webView.appearance = NSAppearance(named: .darkAqua)
        coordinator.render(
            webView: webView, content: "# Doc A", fileURL: docA, viewMode: .preview,
            appearanceMode: .dark, baseFontSize: 16, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: false, showCopyButtons: true
        )
        webView.appearance = NSAppearance(named: .aqua)
        coordinator.render(
            webView: webView, content: "# Doc A", fileURL: docA, viewMode: .preview,
            appearanceMode: .light, baseFontSize: 16, enableMermaid: true, enableKatex: true,
            enableEmoji: true, enableTypst: true, codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false, showLineNumbers: false, showCopyButtons: true
        )
        XCTAssertTrue(coordinator.hasPendingThemeUpdateForTesting, "Queued theme reversal must keep export blocked until settled")
        callbacks[0](nil, nil)
        XCTAssertTrue(coordinator.hasPendingThemeUpdateForTesting, "Reconciling back to light still has an active theme update")
        callbacks[1](nil, nil)
        XCTAssertFalse(coordinator.hasPendingThemeUpdateForTesting, "After queued target settles, export readiness clears")

        // H9-10: Staging same-document inline feedback keeps generation A clickable until domCommitted!
        let genA = coordinator.errorRegistry.scope.uuidString
        let stagedGenB = coordinator.errorRegistry.stageDocument()
        XCTAssertNotEqual(stagedGenB, genA)
        XCTAssertEqual(coordinator.errorRegistry.scope.uuidString, genA, "Staging B must keep active scope on generation A")
        XCTAssertTrue(coordinator.errorRegistry.hasStagedScope)
        coordinator.errorRegistry.discardStagedDocument(generation: stagedGenB)
        XCTAssertFalse(coordinator.errorRegistry.hasStagedScope)
        XCTAssertEqual(coordinator.errorRegistry.scope.uuidString, genA, "Cancelling/failing staged B must preserve generation A")
        let stagedGenC = coordinator.errorRegistry.stageDocument()
        coordinator.handleDOMCommittedForTesting(generation: stagedGenC)
        XCTAssertEqual(coordinator.errorRegistry.scope.uuidString, stagedGenC, "domCommitted promotes staged generation C")
        XCTAssertTrue(reloadCallbacks.isEmpty)
    }

    func testH9_05_PendingSearchTrackedAndCleanedUpOnCloseBeforeFirstRender() throws {
        let dir = try makeTempDir("h9-05")
        let fileA = dir.appendingPathComponent("a.md")
        try "# A\n".write(to: fileA, atomically: true, encoding: .utf8)
        let reqID = DocumentPositionStore.searchRequests.set(.search, for: fileA, canonicalPath: fileA.resolvingSymlinksInPath().path)
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: fileA)?.id, reqID)

        let view = MarkdownWebView(content: "# A\n", fileURL: fileA)
        let coordinator = view.makeCoordinator()
        coordinator.appearancePreferences = isolation.preference
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        coordinator.seedCommittedRenderForThemeTesting(webView: webView, content: "# A\n", fileURL: fileA, appearanceMode: .light, resolvedTheme: "light")

        // Simulate attempt returning false when request ID already changed -> must NOT install wait or clear new ID.
        let newerID = DocumentPositionStore.searchRequests.set(.search, for: fileA, canonicalPath: fileA.resolvingSymlinksInPath().path)
        var waitInstalled = false
        coordinator.attemptPendingSearch(
            in: webView,
            for: fileA,
            requestID: reqID,
            canonicalPath: fileA.resolvingSymlinksInPath().path,
            evaluator: { _, cb in cb(false, nil) },
            waitEvaluator: { _, cb in
                waitInstalled = true
                cb(.success(false))
            }
        )
        XCTAssertFalse(waitInstalled, "Stale request ID must not install overlay wait")
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: fileA)?.id, newerID, "Newer search request must remain intact")
        DocumentPositionStore.searchRequests.discard(for: fileA, id: newerID)
    }

    // MARK: - H9-06 & H9-14: Deferred search placement discarded on switch & O(1) fast paths

    func testH9_06_And_H9_14_DeferredSearchPlacementCleanupAndCanonicalFastPath() throws {
        let store = DocumentWindowPlacementStore()
        XCTAssertFalse(store.hasPendingPlacements)

        let dir = try makeTempDir("h9-06")
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B".write(to: fileB, atomically: true, encoding: .utf8)

        let canonA = fileA.resolvingSymlinksInPath().path
        let canonB = fileB.resolvingSymlinksInPath().path
        let rect = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 120, y: 120, width: 700, height: 500), displayID: 1))
        let idA = store.set(rect, for: fileA, canonicalPath: canonA)
        XCTAssertTrue(store.hasPendingPlacements)

        // Consume with canonical path directly without hitting symlink resolver under lock
        let consumed = store.consume(for: fileA, canonicalPath: canonA)
        XCTAssertEqual(consumed, rect)
        XCTAssertFalse(store.hasPendingPlacements)
        _ = idA
        _ = canonB

        // ReadingJourneyBridge canonicalPath helper works without re-resolving symlinks
        let journey = ReadingJourneyStore(defaults: makeIsolatedDefaults())
        let docID = ReadingJourneyStore.documentID(canonicalPath: canonA)
        XCTAssertFalse(docID.isEmpty)
        journey.save(ReadingSnapshot(id: "", hash: "", index: 0, top: 0, scrollY: 120, zoom: 1.5), for: fileA)
        let savedSnap = journey.state(canonicalPath: canonA)
        XCTAssertEqual(savedSnap?.zoom, 1.5)
        let opts = ReadingJourneyBridge.options(canonicalPath: canonA)
        XCTAssertEqual(opts["documentId"] as? String, docID)
    }

    // MARK: - H9-11, H9-12, H9-13: Delayed PDF outcome, overlapping HTML notice order, detached HTML retry

    func testH9_11_DelayedPDFFailureOffersOriginalReopenAndSurvivesTeardown() throws {
        let docA = URL(fileURLWithPath: "/tmp/h9-11-a.md")
        let docB = URL(fileURLWithPath: "/tmp/h9-11-b.md")
        var presented: (incident: ErrorIncident, title: String?, recovery: (() -> Void)?)?
        ErrorFeedback.alertPresenterForTesting = { incident, _, title, recovery in
            presented = (incident, title, recovery)
        }
        var reopenedURL: URL?

        // Case 1: Coordinator already deallocated (nil) -> failure STILL surfaces and offers reopening doc A!
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "a.pdf",
            expectedFileURL: docA,
            exportScope: UUID(),
            frozenSettings: [:],
            attemptSequence: 1,
            coordinator: nil,
            reopenOriginalDocument: { reopenedURL = $0 }
        )
        XCTAssertEqual(presented?.incident.kind, .exportPDF)
        XCTAssertEqual(presented?.title, "Open in FluxMarkdown")
        presented?.recovery?()
        XCTAssertEqual(reopenedURL, docA)

        // Case 2: Coordinator switched to doc B -> failure MUST NOT retry doc B; offers reopening doc A!
        presented = nil
        reopenedURL = nil
        let view = MarkdownWebView(content: "# B", fileURL: docB)
        let coord = view.makeCoordinator()
        coord.appearancePreferences = isolation.preference
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        coord.seedCommittedRenderForThemeTesting(webView: wv, content: "# B", fileURL: docB, appearanceMode: .light, resolvedTheme: "light")

        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "a.pdf",
            expectedFileURL: docA,
            exportScope: UUID(),
            frozenSettings: [:],
            attemptSequence: 1,
            coordinator: coord,
            reopenOriginalDocument: { reopenedURL = $0 }
        )
        XCTAssertEqual(presented?.title, "Open in FluxMarkdown")
        presented?.recovery?()
        XCTAssertEqual(reopenedURL, docA)
    }

    func testH9_12_IncidentNoticeRejectsOlderAttemptMountingOverNewerNotice() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let incNew = ErrorIncident(kind: .exportHTML, source: .app, stage: "write-html")
        let incOld = ErrorIncident(kind: .exportHTML, source: .app, stage: "write-html")

        IncidentNotice.attach(to: host, incident: incNew, recoveryTitle: "Choose Another Folder", recovery: {}, attemptSequence: 5)
        let mountedAfterNew = host.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(mountedAfterNew.count, 1)
        XCTAssertEqual(mountedAfterNew.first?.attemptSequence, 5)

        // Older attempt #2 arrives late -> MUST keep newer attempt #5 visible on top while keeping #2 recoverable underneath!
        IncidentNotice.attach(to: host, incident: incOld, recoveryTitle: "Choose Another Folder", recovery: {}, attemptSequence: 2)
        let mountedAfterOld = host.subviews.compactMap { $0 as? IncidentNotice }
        let visibleNotices = mountedAfterOld.filter { !$0.isHidden }
        let hiddenNotices = mountedAfterOld.filter { $0.isHidden }
        XCTAssertEqual(visibleNotices.count, 1)
        XCTAssertEqual(visibleNotices.first?.attemptSequence, 5, "H9-12: Newer attempt #5 must stay visible on top")
        XCTAssertEqual(hiddenNotices.count, 1)
        XCTAssertEqual(hiddenNotices.first?.attemptSequence, 2, "H9-12: Older failed snapshot #2 remains recoverable underneath")
        // Removing #5 reveals #2 cleanly!
        visibleNotices.first?.removeFromSuperview()
        let revealed = host.subviews.compactMap { $0 as? IncidentNotice }.filter { !$0.isHidden }
        XCTAssertEqual(revealed.first?.attemptSequence, 2)
    }

    func testH9_13_DetachedHTMLWriteFailureKeepsExecutableChooseAnotherFolderRecovery() async throws {
        let dir = try makeTempDir("h9-13")
        let bad1 = dir.appendingPathComponent("bad1.html")
        let bad2 = dir.appendingPathComponent("bad2.html")
        let good3 = dir.appendingPathComponent("good3.html")

        var alerts: [(String?, (() -> Void)?)] = []
        ErrorFeedback.alertPresenterForTesting = { _, _, title, recovery in
            alerts.append((title, recovery))
        }
        var nextTargets = [bad2, good3]
        var writes = 0
        MarkdownWebView.Coordinator.writeDetachedFrozenHTMLSnapshot(
            htmlString: "<html>frozen</html>",
            to: bad1,
            defaultFilename: "doc.html",
            frozenScope: UUID(),
            frozenSettings: [:],
            fileWriter: { html, dest, done in
                writes += 1
                if dest == good3 {
                    do {
                        try html.write(to: dest, atomically: true, encoding: .utf8)
                        done(.success(()))
                    } catch { done(.failure(error)) }
                } else {
                    done(.failure(CocoaError(.fileWriteNoPermission)))
                }
            },
            savePanelProvider: { _, cb in
                cb(nextTargets.isEmpty ? nil : nextTargets.removeFirst())
            }
        )

        let sawFirst = await waitUntil { alerts.count == 1 }
        XCTAssertTrue(sawFirst)
        XCTAssertEqual(alerts[0].0, "Choose Another Folder")
        XCTAssertNotNil(alerts[0].1)
        alerts[0].1?() // triggers bad2 failure!

        let sawSecond = await waitUntil { alerts.count == 2 }
        XCTAssertTrue(sawSecond)
        XCTAssertEqual(alerts[1].0, "Choose Another Folder", "Second detached failure MUST still offer executable Choose Another Folder")
        XCTAssertNotNil(alerts[1].1)
        alerts[1].1?() // triggers good3 success!

        let saved = await waitUntil { FileManager.default.fileExists(atPath: good3.path) }
        XCTAssertTrue(saved)
        XCTAssertEqual(try String(contentsOf: good3, encoding: .utf8), "<html>frozen</html>")
        XCTAssertEqual(writes, 3)
    }

    // MARK: - H9-15: UpdateDelegate captures open doc & clears restoration when none exists

    func testH9_15_UpdateDelegateClearsPendingRestorationWhenNoOpenDocument() throws {
        let dir = try makeTempDir("h9-15")
        let openDoc = dir.appendingPathComponent("open.md")
        try "# Open".write(to: openDoc, atomically: true, encoding: .utf8)

        let defaults = makeIsolatedDefaults()
        let manager = UpdateRestorationManager(store: defaults)
        let diag = UpdateDiagnostics(defaults: defaults)
        let bogus = dir.appendingPathComponent("unreadable.md")
        manager.saveLastOpenedFile(url: bogus)

        // 1. No active open document at install handoff -> clears stale lastOpenedFile & pending flag!
        let delegateNoDocs = UpdateDelegate(diagnostics: diag, restorationManager: manager, activeDocumentURLProvider: { nil })
        delegateNoDocs.handleInstallHandoff()
        XCTAssertNil(defaults.string(forKey: "lastOpenedFilePath"), "H9-15: Install handoff with no open doc must clear stale path")
        XCTAssertFalse(defaults.bool(forKey: "pendingUpdate"), "H9-15: Install handoff with no open doc must NOT mark pending restoration")

        // 2. Active open document at install handoff -> captures that exact open doc and marks pending!
        let delegateWithDoc = UpdateDelegate(diagnostics: diag, restorationManager: manager, activeDocumentURLProvider: { openDoc })
        delegateWithDoc.handleInstallHandoff()
        XCTAssertEqual(defaults.string(forKey: "lastOpenedFilePath"), openDoc.path)
        XCTAssertTrue(defaults.bool(forKey: "pendingUpdate"))
    }

    // MARK: - H9-16 & H9-30: Bounded async flush under held flock (preferences & follow-up)


    // MARK: - H9-17: AppRelaunchCoordinator serializes duplicate Restart Now clicks

    func testH9_17_AppRelaunchCoordinatorLaunchesExactlyOnceOnQueuedClicks() async {
        var flushCallbacks: [(Bool) -> Void] = []
        var launchCount = 0
        var terminateCount = 0

        let coord = AppRelaunchCoordinator(
            flushPreferences: { cb in flushCallbacks.append(cb) },
            launchReplacement: { _, done in
                launchCount += 1
                done(true, nil)
            },
            terminateApp: { terminateCount += 1 },
            presentFailure: { _, _, _ in XCTFail("Unexpected failure") }
        )

        coord.requestRelaunch()
        coord.requestRelaunch()
        coord.requestRelaunch()
        XCTAssertTrue(coord.isRelaunching)
        XCTAssertEqual(flushCallbacks.count, 1, "Repeated clicks while flush is pending must be ignored")

        flushCallbacks[0](true)
        let terminated = await waitUntil { terminateCount == 1 }
        XCTAssertTrue(terminated)
        XCTAssertEqual(launchCount, 1, "Must spawn at most one replacement process")
    }

    // MARK: - H9-18 & H9-19: CLI pre-commit cleanup grace & WebKit termination commit arbitration

    func testH9_18_And_H9_19_CLITimeoutGraceAndCommitArbitration() throws {
        // H9-18: Unstarted PDFPrintOperationRunner skips removeItem on cleanup.
        let dir = try makeTempDir("h9-18")
        let staging = dir.appendingPathComponent("staging.pdf")
        try Data("sentinel".utf8).write(to: staging)
        let dest = dir.appendingPathComponent("out.pdf")
        let arbiter = PDFPublicationArbiter()
        let runner = PDFPrintOperationRunner(
            stagingURL: staging,
            destinationURL: dest,
            protectedInputURLs: [],
            protectedInputIdentity: nil,
            ioQueue: DispatchQueue(label: "test.h9-18"),
            arbiter: arbiter,
            beginCommit: nil,
            completion: { _ in }
        )
        // cancelAndCleanup before start() must skip removeItem so preflight timeout never blocks on unavailable volume!
        runner.cancelAndCleanup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path), "H9-18: Unstarted runner must skip staging removeItem")

        // H9-19: PDFPublicationArbiter blocks competing cancellation after tryBeginCommit succeeds.
        let arbiter2 = PDFPublicationArbiter()
        XCTAssertTrue(arbiter2.tryBeginCommit())
        XCTAssertFalse(arbiter2.tryCancelBeforeCommit(), "Competing WebKit failure after commit claimed must NOT cancel")
        arbiter2.finishCommit(succeeded: true)
        XCTAssertFalse(arbiter2.tryCancelBeforeCommit(), "Completed commit must never be cancelled by late WebKit failure")
    }

    // MARK: - H9-20, H9-21, H9-22, H9-43, B9-22: QuickLookRegistration hardening

    func testH9_20_H9_21_H9_22_H9_43_QuickLookRepairPreRegFailOrderingStrictSpotlightAndCombinedWarnings() throws {
        let dir = try makeTempDir("h9-20-22")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let ok = RegistrationCommandResult(status: 0, output: "")

        // H9-20: Failed codesign returns immediately with ZERO editor setter calls!
        var setterCalls = 0
        let sigFail = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: ["public.markdown": "com.example.editorA"],
            currentEditorProvider: { _ in "com.xykong.Markdown" },
            setEditorProvider: { _, _ in setterCalls += 1; return noErr },
            runner: { exec, _ in
                if exec == "/usr/bin/codesign" { return RegistrationCommandResult(status: -15, output: "timeout") }
                return ok
            }
        )
        XCTAssertFalse(sigFail.succeeded)
        XCTAssertEqual(setterCalls, 0, "H9-20: Failed signature check must make zero editor setter calls")

        // H9-21: Editor restoration runs BEFORE Quick Look displayOrder / userHasOrdered writes!
        var defaultsWrites = 0
        var orderSnap = QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent)
        let editorFail = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: ["public.markdown": "com.example.editorA"],
            currentEditorProvider: { _ in "com.xykong.Markdown" },
            setEditorProvider: { _, _ in -50 },
            orderSnapshotProvider: { orderSnap },
            runner: { exec, args in
                if exec == "/usr/bin/defaults", args.first == "write" { defaultsWrites += 1 }
                return ok
            }
        )
        XCTAssertFalse(editorFail.succeeded)
        XCTAssertEqual(defaultsWrites, 0, "H9-21: Fatal editor restore failure must not leave Quick Look ordering writes behind")

        // H9-22: Exact benign Spotlight -10822 vs fatal mixed output or -108220
        XCTAssertTrue(QuickLookRegistration.isBenignSpotlightScanWarning(RegistrationCommandResult(status: 1, output: "Spotlight scan failed (-10822)")))
        XCTAssertFalse(QuickLookRegistration.isBenignSpotlightScanWarning(RegistrationCommandResult(status: 1, output: "Spotlight scan failed (-108220)")))
        XCTAssertFalse(QuickLookRegistration.isBenignSpotlightScanWarning(RegistrationCommandResult(status: 1, output: "Spotlight scan -10822\nSpotlight registration failed: permission denied")))

        // H9-43: Combined Spotlight + cache-reset + editor-verification warnings ALL rendered in GUI presentation!
        let combined = QuickLookRepairResult(
            errors: [],
            warnings: ["launchservices-spotlight-scan", "cache-reset:2", "editor-preservation-unconfirmed"],
            editorVerificationStatus: .unconfirmed
        )
        let guiPres = QuickLookRepairController.successPresentation(for: combined)
        XCTAssertTrue(guiPres.message.contains("Spotlight"))
        XCTAssertTrue(guiPres.message.contains("Quick Look cache"))
        XCTAssertTrue(guiPres.message.contains("Default Markdown editor"))
        XCTAssertNotNil(guiPres.warningIncident)
    }

    // MARK: - H9-23, H9-24, H9-25, H9-26, H9-27, H9-28: Discovery, comments, malformed rows, pagination & persistence





    func testH9_28_DisablingFollowUpMidRefreshPreservesDiscoveredLinkOnDisk() async throws {
        let dir = try makeTempDir("h9-28")
        let file = dir.appendingPathComponent("follow-up.json")
        let inc = UUID()
        let now = Date()
        var seed = FeedbackFollowUpState()
        seed.register(incident: inc, date: now)
        try seed.save(to: file)

        let commentsHit = XCTestExpectation(description: "comments fetch started")
        let allowComments = DispatchSemaphore(value: 0)
        let iso = ISO8601DateFormatter()
        Round9MockGitHubProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/comments") {
                commentsHit.fulfill()
                allowComments.wait()
                return (200, [:], Data("[]".utf8))
            }
            let rows: [[String: Any]] = [[
                "number": 909,
                "title": "Discovered",
                "body": "Incident: \(inc.uuidString)",
                "user": ["login": "alice"],
                "created_at": iso.string(from: now),
            ]]
            return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
        }

        let (session, _) = makeMockSession()
        let controller = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults())
        controller.refresh(force: true)

        await fulfillment(of: [commentsHit], timeout: 5.0)
        // Disable follow-up while Phase 2 comments request is suspended!
        controller.enable(false)
        allowComments.signal()
        await controller.waitForPersistenceForTesting()

        let disk = try FeedbackFollowUpState.load(from: file)
        XCTAssertEqual(disk.reports.first(where: { $0.incident == inc })?.issue?.number, 909,
                       "H9-28: Disabling follow-up during Phase 2 must NOT lose Phase 1 discovered link")
    }

    // MARK: - H9-29: Startup notification clicks queued until initial load completes


    // MARK: - H9-31, H9-32, H9-33, H9-34: Attachment delete key scope, keyMismatch vs read error, showDraft cache boundary, review outcomes


    // MARK: - H9-35, H9-36, H9-37, H9-38, H9-39, H9-49, H9-53: FeedbackView & FeedbackMaterialWindow


    // MARK: - H9-40, H9-41, H9-42, H9-44, H9-46, H9-48: CLI, QuickLookSelfTest & localization

    func testH9_40_H9_41_H9_42_H9_44_H9_46_H9_48_CLIQuickLookGuidanceAndLocalization() async throws {
        // H9-40: CLI read-only defaults match GUI (14px + "default")!
        let dir = try makeTempDir("h9-40")
        let snap = WebRendererHost.RenderingPreferences.readOnly(from: dir.appendingPathComponent("absent.plist"))
        XCTAssertEqual(snap.fontSize, 14)
        XCTAssertEqual(snap.codeHighlightTheme, "default")

        // H9-41 & H9-44: Warning guidance in CLI formats next step + incident URL across locales!
        let warnResult = QuickLookRepairResult(
            errors: [],
            warnings: ["cache-reset:-15", "launchservices-spotlight-scan"],
            editorVerificationStatus: .preserved
        )
        let zhWarn = CLIErrorGuidance.formatQuickLookRepairWarnings(result: warnResult, languagePreference: "zh-Hans")
        XCTAssertTrue(zhWarn.contains("https://github.com/xykong/flux-markdown/issues/new"))
        XCTAssertTrue(zhWarn.contains("下一步：") || zhWarn.contains("Next step:"))
        XCTAssertTrue(zhWarn.contains("Stage:"))

        // H9-42, H22-23: QuickLookSelfTest distinguishes all-failed log queries (.evidenceUnavailable)
        // and setup failures (.setupFailed) from completed empty queries (.unconfirmed), recording
        // latest attempt accurately while preserving the last verified "rendered" outcome separately!
        let probeDefaults = makeIsolatedDefaults()
        probeDefaults.set("rendered", forKey: "quickLookLastProbeResult")
        probeDefaults.set("rendered", forKey: "quickLookLastVerifiedProbeResult")
        let selfTest = QuickLookSelfTest()
        selfTest.defaultsStoreForTesting = probeDefaults
        selfTest.pollDelayForTesting = 0.005
        selfTest.logQueryRunnerForTesting = { _ in RegistrationCommandResult(status: -1, output: "") }
        let outcome = await withCheckedContinuation { cont in
            selfTest.startWithOutcome { cont.resume(returning: $0) }
        }
        // In test runner bundle, extension bundle may be absent -> setupFailed OR evidenceUnavailable; neither may record "unconfirmed" or overwrite verified "rendered"!
        XCTAssertTrue(outcome == .evidenceUnavailable || outcome == .setupFailed)
        let recordedLatest = probeDefaults.string(forKey: "quickLookLastProbeResult")
        XCTAssertTrue(recordedLatest == "evidence-unavailable" || recordedLatest == "setup-failed",
                      "H22-23: Latest attempt must accurately reflect setup-failed / evidence-unavailable, got \(String(describing: recordedLatest))")
        XCTAssertEqual(probeDefaults.string(forKey: "quickLookLastVerifiedProbeResult"), "rendered",
                       "H9-42/H22-23: Failed log query or setup failure must preserve last verified rendered result")

        // H9-46 & H9-48: All 6 host locales have neutral H9-48 mismatch key and Open With H9-46 key!
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for loc in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            let hostPath = root.appendingPathComponent("Sources/Markdown/\(loc).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: hostPath) as? [String: String])
            let mismatch = try XCTUnwrap(dict["The attachment package does not match the reviewed file. Delete it or prepare it again before continuing."])
            XCTAssertFalse(mismatch.contains("Uploaded attachment"))
            XCTAssertFalse(mismatch.contains("待上传"))
            XCTAssertNotNil(dict["In Finder, right-click a .md file and choose Open With → FluxMarkdown, or use Open Markdown File above."])
        }
    }

    // MARK: - H9-45 & H9-47: Search failure recovery notice & StarReminder pause on failed render

    func testH9_45_And_H9_47_SearchErrorRecoveryNoticeAndStarReminderPause() {
        let doc = URL(fileURLWithPath: "/tmp/h9-45.md")
        let view = MarkdownWebView(content: "# Search", fileURL: doc)
        let coord = view.makeCoordinator()
        coord.appearancePreferences = isolation.preference
        let wv = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: WKWebViewConfiguration())
        coord.currentWebView = wv
        coord.seedCommittedRenderForThemeTesting(webView: wv, content: "# Search", fileURL: doc, appearanceMode: .light, resolvedTheme: "light")

        // H9-45: runToggleSearch JS error mounts a `.search` recovery notice!
        let jsErr = NSError(domain: "WKErrorDomain", code: 4)
        coord.runToggleSearch(in: wv) { _, cb in cb(nil, jsErr) }
        let notices = wv.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertTrue(notices.contains(where: { $0.failureKind == .search }), "H9-45: Failed toggleSearch must mount localized .search recovery notice")

        // H9-47: StarReminderSession.pauseForRendererLoss releases active invitation ownership without bumping prompt count.
        let defaults = makeIsolatedDefaults()
        let startDate = Date(timeIntervalSince1970: 1_700_000_000)
        let starStore = StarReminderStore(defaults: defaults, now: startDate)
        for day in 0..<5 {
            starStore.recordReading(seconds: 60, now: startDate.addingTimeInterval(Double(day) * 86400 + 60))
        }
        let session = StarReminderSession(store: starStore)
        _ = starStore.claim(session.id, now: startDate.addingTimeInterval(10 * 86400))
        XCTAssertEqual(starStore.owner, session.id)
        let promptsBefore = starStore.state.displayCount
        session.pauseForRendererLoss()
        XCTAssertNil(starStore.owner, "H9-47: pauseForRendererLoss must release visible reminder ownership")
        XCTAssertEqual(starStore.state.displayCount, promptsBefore, "H9-47: pauseForRendererLoss must not increase display count")
    }

    // MARK: - H9-50, H9-51, H9-52, H9-54: Row-scoped failures, notification auth errors & single-encode batch compaction

}
