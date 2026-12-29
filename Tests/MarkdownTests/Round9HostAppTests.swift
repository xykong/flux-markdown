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

    func testH9_03_ConflictChangedPreservesUnrelatedUnsavedReportAndOtherResolutions() async throws {
        let dir = try makeTempDir("h9-03")
        let file = dir.appendingPathComponent("follow-up.json")
        let incidentX = UUID()
        let incidentY = UUID()
        let reportR = ErrorIncident(kind: .renderer, source: .app)

        let issueA = FeedbackIssue(number: 10, title: "A", body: "", author: "u", createdAt: Date())
        let issueB = FeedbackIssue(number: 20, title: "B", body: "", author: "u", createdAt: Date())
        let issueC = FeedbackIssue(number: 30, title: "C", body: "", author: "u", createdAt: Date())
        let issueY1 = FeedbackIssue(number: 40, title: "Y1", body: "", author: "u", createdAt: Date())
        let issueY2 = FeedbackIssue(number: 50, title: "Y2", body: "", author: "u", createdAt: Date())

        // Seed disk with conflicts X:(A/B) and Y:(Y1/Y2)
        var base = FeedbackFollowUpState()
        base.register(incident: incidentX, date: Date())
        try base.associate(incident: incidentX, candidates: [issueA], manual: true)
        var other = FeedbackFollowUpState()
        other.register(incident: incidentX, date: Date())
        try other.associate(incident: incidentX, candidates: [issueB], manual: true)
        other.register(incident: incidentY, date: Date())
        try other.associate(incident: incidentY, candidates: [issueY2], manual: true)
        base.register(incident: incidentY, date: Date())
        try base.associate(incident: incidentY, candidates: [issueY1], manual: true)
        base.mergeRecoveredDiskHistory(other)
        try base.save(to: file)

        let (session, _) = makeMockSession()
        let controller = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults())
        controller.enable(false)

        // Hold first write so we simulate: (1) unsaved report R added, (2) another session changes X on disk to A/C,
        // (3) user resolves X (stale A/B -> Keep A) and Y (Keep Y1).
        // Always guarantee release + bounded semaphore wait so fixture setup failures never strand a worker (B10-37).
        let writeStarted = XCTestExpectation(description: "write started")
        let allowWrite = DispatchSemaphore(value: 0)
        var allowWriteSignaled = false
        var hookTimedOut = false
        defer {
            if !allowWriteSignaled {
                allowWriteSignaled = true
                allowWrite.signal()
            }
        }
        var hookedOnce = false
        controller.beforePersistWriteHook = {
            if !hookedOnce {
                hookedOnce = true
                writeStarted.fulfill()
                if allowWrite.wait(timeout: .now() + 5.0) == .timedOut {
                    hookTimedOut = true
                }
            }
        }

        // Register unsaved R by mutating via enable(true) temporarily or direct register -> use enable(true) with mock empty session
        controller.enable(true)
        controller.register(reportR)
        await fulfillment(of: [writeStarted], timeout: 3.0)

        // Mutate disk X conflict from A/B to A/C while controller's save is held, and resolve Y + X in controller.
        var diskMutated = FeedbackFollowUpState()
        diskMutated.register(incident: incidentX, date: Date())
        try diskMutated.associate(incident: incidentX, candidates: [issueC], manual: true)
        var diskBase = FeedbackFollowUpState()
        diskBase.register(incident: incidentX, date: Date())
        try diskBase.associate(incident: incidentX, candidates: [issueA], manual: true)
        diskBase.register(incident: incidentY, date: Date())
        try diskBase.associate(incident: incidentY, candidates: [issueY1], manual: true)
        var diskY2 = FeedbackFollowUpState()
        diskY2.register(incident: incidentY, date: Date())
        try diskY2.associate(incident: incidentY, candidates: [issueY2], manual: true)
        diskBase.mergeRecoveredDiskHistory(diskY2)
        diskMutated.mergeRecoveredDiskHistory(diskBase)
        try diskMutated.save(to: file)

        allowWriteSignaled = true
        allowWrite.signal()
        await controller.waitForPersistenceForTesting()
        XCTAssertFalse(hookTimedOut, "Persistence write hook timed out waiting for test release")

        // Now test the exact H9-03 trigger deterministically via directory permission failure:
        let subDir = dir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let file3 = subDir.appendingPathComponent("follow-up-3.json")
        try base.save(to: file3)
        let controller3 = FeedbackFollowUpController(file: file3, session: session, defaults: makeIsolatedDefaults())

        // Make subDir read-only so registering R fails to persist (leaving R unsaved in memory).
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: subDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: subDir.path) }
        controller3.register(reportR)
        await controller3.waitForPersistenceForTesting()
        XCTAssertTrue(controller3.hasUnsavedSessionChanges)
        XCTAssertTrue(controller3.state.reports.contains(where: { $0.incident == reportR.id }))

        // Restore write permission and let another session change disk X from A/B to A/C.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: subDir.path)
        try diskMutated.save(to: file3)

        // Resolve Y (valid!) and X (stale A/B -> throws conflictChanged on X!).
        controller3.resolveIssueConflict(incident: incidentY, adoptConflicting: false)
        await controller3.waitForPersistenceForTesting()
        // Wait: Y succeeded and merged disk! Now test X throwing conflictChanged directly while R is unsaved!
        // Re-seed clean file4 with A/B, fail R, mutate disk X to A/C, then call resolveIssueConflict(X) BEFORE retry!
        let subDir4 = dir.appendingPathComponent("sub4", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir4, withIntermediateDirectories: true)
        let file4 = subDir4.appendingPathComponent("follow-up-4.json")
        try base.save(to: file4)
        let controller4 = FeedbackFollowUpController(file: file4, session: session, defaults: makeIsolatedDefaults())
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: subDir4.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: subDir4.path) }
        let reportR4 = ErrorIncident(kind: .renderer, source: .app)
        controller4.register(reportR4)
        await controller4.waitForPersistenceForTesting()
        XCTAssertTrue(controller4.hasUnsavedSessionChanges)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: subDir4.path)
        try diskMutated.save(to: file4)

        // Now resolve stale X (A/B) -> throws conflictChanged(X, latestDisk) -> R4 MUST survive!
        controller4.resolveIssueConflict(incident: incidentX, adoptConflicting: false)
        await controller4.waitForPersistenceForTesting()

        XCTAssertTrue(controller4.hasUnsavedSessionChanges, "Unsaved report R4 must keep hasUnsavedSessionChanges = true after conflictChanged on X")
        XCTAssertTrue(controller4.state.reports.contains(where: { $0.incident == reportR4.id }), "H9-03: conflictChanged on X must NEVER discard unrelated unsaved report R4")
        let xReport = try XCTUnwrap(controller4.state.reports.first(where: { $0.incident == incidentX }))
        XCTAssertEqual(Set([xReport.issue?.number, xReport.conflictingIssue?.number].compactMap { $0 }), Set([10, 30]), "X must reflect latest disk conflict A/C")

        // Retry Save persists R4 cleanly to disk and survives restart!
        let retried = await withCheckedContinuation { cont in
            controller4.retrySaveAsync { ok in cont.resume(returning: ok) }
        }
        XCTAssertTrue(retried)
        let reloaded = try FeedbackFollowUpState.load(from: file4)
        XCTAssertTrue(reloaded.reports.contains(where: { $0.incident == reportR4.id }), "R4 must survive retry save and restart")
    }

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

    func testH9_16_And_H9_30_BoundedAsyncTerminationFlushDoesNotHangMainThread() async throws {
        let standardLanguagesBefore = UserDefaults.standard.array(forKey: "AppleLanguages") as? [String]
        let dir = try makeTempDir("h9-16-30")
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL)
        // B10-23: Use a non-language preference (`baseFontSize`) to dirty the shared store so
        // `LocalizationManager.applyAppleLanguages` never mutates `UserDefaults.standard`.
        let pref = AppearancePreference(sharedStore: store, localStore: makeIsolatedDefaults(), migrateFromAppGroup: false, history: nil, reportSaveFailures: false)
        pref.baseFontSize = 22
        XCTAssertTrue(pref.hasPendingSharedPreferenceWrites)
        XCTAssertEqual(UserDefaults.standard.array(forKey: "AppleLanguages") as? [String], standardLanguagesBefore)

        // Hold cross-process flock on prefs.plist.lock so writer blocks!
        let lockURL = dir.appendingPathComponent(".prefs.plist.lock")
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        defer {
            _ = flock(fd, LOCK_UN)
            Darwin.close(fd)
        }

        // B22-70: Use independent bounded XCTestExpectations + once-only guards instead of
        // unbounded withCheckedContinuation, and always release holdSem + flock in defer so a
        // timeout regression fails boundedly instead of hanging the entire XCTest suite!
        let start = Date()
        let prefDone = XCTestExpectation(description: "shared preference flush timed out boundedly")
        let prefLock = NSLock()
        var prefCallbackCount = 0
        var prefResult: Bool?
        pref.flushSharedPreferencesAsync(timeout: 0.2) { ok in
            prefLock.lock()
            prefCallbackCount += 1
            let isFirst = (prefCallbackCount == 1)
            if isFirst { prefResult = ok }
            prefLock.unlock()
            if isFirst { prefDone.fulfill() }
        }
        await fulfillment(of: [prefDone], timeout: 3.0)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(prefCallbackCount, 1, "Shared preference flush callback must fire exactly once")
        XCTAssertEqual(prefResult, false, "Held interprocess lock must return false after bounded timeout instead of hanging quit")
        XCTAssertLessThan(elapsed, 1.5)

        // Follow-up termination flush waits cleanly for accepted in-flight write and returns false on timeout!
        let followUpFile = dir.appendingPathComponent("follow-up.json")
        let (session, _) = makeMockSession()
        let controller = FeedbackFollowUpController(file: followUpFile, session: session, defaults: makeIsolatedDefaults())
        let holdSem = DispatchSemaphore(value: 0)
        var holdReleased = false
        let releaseHoldOnce: () -> Void = {
            if !holdReleased {
                holdReleased = true
                holdSem.signal()
            }
        }
        defer { releaseHoldOnce() }
        let hitHook = XCTestExpectation(description: "hit persist hook")
        var didHold = false
        controller.beforePersistWriteHook = {
            if !didHold {
                didHold = true
                hitHook.fulfill()
                holdSem.wait()
            }
        }
        let inc = ErrorIncident(kind: .renderer, source: .app)
        controller.register(inc)
        await fulfillment(of: [hitHook], timeout: 3.0)
        XCTAssertTrue(controller.hasPendingTerminationPersistence)

        let timeoutDone = XCTestExpectation(description: "follow-up termination flush timed out boundedly")
        let timeoutLock = NSLock()
        var timeoutCallbackCount = 0
        var timedOut: Bool?
        controller.flushPendingPersistenceForTermination(timeout: 0.15) { ok in
            timeoutLock.lock()
            timeoutCallbackCount += 1
            let isFirst = (timeoutCallbackCount == 1)
            if isFirst { timedOut = ok }
            timeoutLock.unlock()
            if isFirst { timeoutDone.fulfill() }
        }
        await fulfillment(of: [timeoutDone], timeout: 3.0)
        XCTAssertEqual(timeoutCallbackCount, 1, "Termination flush callback must fire exactly once")
        XCTAssertEqual(timedOut, false, "Stalled follow-up save must time out boundedly without blocking main actor")

        // Release write and verify flush completes true and file contains inc!
        let flushed = XCTestExpectation(description: "flushed")
        var flushOK = false
        controller.flushPendingPersistenceForTermination(timeout: 3.0) { ok in
            flushOK = ok
            flushed.fulfill()
        }
        releaseHoldOnce()
        await fulfillment(of: [flushed], timeout: 3.0)
        XCTAssertTrue(flushOK)
        let saved = try FeedbackFollowUpState.load(from: followUpFile)
        XCTAssertTrue(saved.reports.contains(where: { $0.incident == inc.id }))
    }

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

    func testH9_23_StalePendingReportDoesNotBlockNewerReportAndResumesAcrossBatches() async throws {
        let dir = try makeTempDir("h9-23")
        let file = dir.appendingPathComponent("follow-up.json")
        let oldIncident = UUID()
        let newIncident = UUID()
        let now = Date()
        let oldDate = now.addingTimeInterval(-86400 * 5) // 5 days ago (separate bucket)
        let newDate = now.addingTimeInterval(-60)        // 1 minute ago

        var seed = FeedbackFollowUpState()
        seed.register(incident: oldIncident, date: oldDate)
        seed.register(incident: newIncident, date: newDate)
        try seed.save(to: file)

        let iso = ISO8601DateFormatter()
        let newSince = iso.string(from: newDate.addingTimeInterval(-300))

        Round9MockGitHubProtocol.handler = { req in
            let q = req.url?.query ?? ""
            let path = req.url?.path ?? ""
            if path.hasSuffix("/comments") {
                return (200, [:], Data("[]".utf8))
            }
            // Newer bucket matches immediately on page 1 with hasMore=false!
            if q.contains("since=\(newSince)") {
                let rows: [[String: Any]] = [[
                    "number": 701,
                    "title": "New report",
                    "body": "Incident: \(newIncident.uuidString)",
                    "user": ["login": "alice"],
                    "created_at": iso.string(from: newDate),
                ]]
                return (200, [:], try! JSONSerialization.data(withJSONObject: rows))
            }
            let pageParam = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value
            // Older bucket spans 2 pages with maxPages=1 per batch!
            if pageParam == "1" {
                let rows: [[String: Any]] = [[
                    "number": 600,
                    "title": "Unrelated",
                    "body": "nothing",
                    "user": ["login": "bob"],
                    "created_at": iso.string(from: oldDate),
                ]]
                return (200, ["Link": "<https://api.github.com/issues?page=2>; rel=\"next\""], try! JSONSerialization.data(withJSONObject: rows))
            }
            if pageParam == "2" {
                let rows: [[String: Any]] = [[
                    "number": 601,
                    "title": "Old report",
                    "body": "Incident: \(oldIncident.uuidString)",
                    "user": ["login": "alice"],
                    "created_at": iso.string(from: oldDate),
                ]]
                return (200, ["Link": "<https://api.github.com/issues?page=1>; rel=\"prev\""], try! JSONSerialization.data(withJSONObject: rows))
            }
            return (200, [:], Data("[]".utf8))
        }

        let (session, _) = makeMockSession()
        let controller = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults())
        controller.discoveryMaxPagesPerBatchForTesting = 1
        controller.refresh(force: true)

        // Batch 1: newer report MUST link immediately even while older report hit page bound!
        let linkedNew = await waitUntil(timeout: 5.0) {
            controller.state.reports.first(where: { $0.incident == newIncident })?.issue?.number == 701
        }
        XCTAssertTrue(linkedNew, "H9-23: Stale report hitting page bound must NOT block newer report discovery")
        let oldProgress = controller.state.reports.first(where: { $0.incident == oldIncident })?.discoveryProgress
        XCTAssertEqual(oldProgress?.nextPage, 2, "Stale report must persist resumable discovery cursor")

        // Batch 2: resuming from page=2 completes older report discovery cleanly!
        controller.refresh(force: true)
        let linkedOld = await waitUntil(timeout: 5.0) {
            controller.state.reports.first(where: { $0.incident == oldIncident })?.issue?.number == 601
        }
        XCTAssertTrue(linkedOld, "H9-23: Resumed discovery batch must finish and link older report")
        await controller.waitForPersistenceForTesting()
    }

    func testH9_24_CommentPaginationAdvancesPastAuthorOnlyBatchToReachReply() async throws {
        let dir = try makeTempDir("h9-24")
        let file = dir.appendingPathComponent("follow-up.json")
        let incident = UUID()
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        var seed = FeedbackFollowUpState()
        seed.register(incident: incident, date: created)
        try seed.associate(incident: incident, candidates: [
            FeedbackIssue(number: 88, title: "T", body: "", author: "reporter", createdAt: created)
        ], manual: true)
        try seed.save(to: file)

        let iso = ISO8601DateFormatter()
        Round9MockGitHubProtocol.handler = { req in
            let pageParam = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value
            if pageParam == "1" {
                // Batch 1: 100% author-only comments with Link rel="next" -> lastReplyDate does NOT move!
                let rows: [[String: Any]] = [[
                    "id": 1001,
                    "user": ["login": "reporter"],
                    "body": "self note",
                    "created_at": iso.string(from: created.addingTimeInterval(60)),
                ]]
                return (200, ["Link": "<https://api.github.com/comments?page=2>; rel=\"next\""], try! JSONSerialization.data(withJSONObject: rows))
            }
            if pageParam == "2" {
                // Batch 2: maintainer reply on page 2!
                let rows: [[String: Any]] = [[
                    "id": 2001,
                    "user": ["login": "maintainer"],
                    "body": "Fixed!",
                    "created_at": iso.string(from: created.addingTimeInterval(120)),
                ]]
                return (200, ["Link": "<https://api.github.com/comments?page=1>; rel=\"prev\""], try! JSONSerialization.data(withJSONObject: rows))
            }
            return (200, [:], Data("[]".utf8))
        }

        let (session, _) = makeMockSession()
        let controller = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults())
        controller.commentMaxPagesPerBatchForTesting = 1

        // Batch 1: saves commentCursor.nextPage = 2
        controller.refresh(force: true)
        let savedCursor = await waitUntil {
            controller.state.reports.first(where: { $0.incident == incident })?.commentCursor?.nextPage == 2
        }
        XCTAssertTrue(savedCursor, "H9-24: Author-only batch with hasMore must persist commentCursor.nextPage = 2")
        XCTAssertEqual(controller.unreadCount, 0)

        // Batch 2: resumes at page=2 and reaches maintainer reply #2001!
        controller.refresh(force: true)
        let gotReply = await waitUntil { controller.unreadCount == 1 }
        XCTAssertTrue(gotReply, "H9-24: Second refresh must resume at page=2 and deliver unread reply #2001")
        XCTAssertEqual(controller.state.unread.first?.reply.id, 2001)
        XCTAssertNil(controller.state.reports.first(where: { $0.incident == incident })?.commentCursor)
        await controller.waitForPersistenceForTesting()
    }

    func testH9_25_And_H9_26_MalformedRowsNullUserAndShortPageNextLink() async throws {
        let dir = try makeTempDir("h9-25-26")
        let file = dir.appendingPathComponent("follow-up.json")
        let incNullUser = UUID()
        let incMalformed = UUID()
        let incShortPage = UUID()
        let now = Date()
        var seed = FeedbackFollowUpState()
        seed.register(incident: incNullUser, date: now)
        seed.register(incident: incMalformed, date: now)
        seed.register(incident: incShortPage, date: now)
        try seed.save(to: file)

        let iso = ISO8601DateFormatter()
        Round9MockGitHubProtocol.handler = { req in
            let pageParam = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value
            if pageParam == "1" {
                // Short page (< 100 rows!) WITH explicit Link: rel="next" (H9-26)
                // Contains:
                // - incNullUser matched by #11 (valid) AND #12 (user: null -> must NOT be dropped!)
                // - incMalformed matched by #21 (valid) AND #22 (missing created_at -> must mark ambiguous!)
                // - incShortPage matched by #31 on page 1, AND #32 on page 2!
                let rows: [[String: Any]] = [
                    ["number": 11, "title": "A", "body": "Incident: \(incNullUser.uuidString)", "user": ["login": "u"], "created_at": iso.string(from: now)],
                    ["number": 12, "title": "B", "body": "Incident: \(incNullUser.uuidString)", "user": NSNull(), "created_at": iso.string(from: now)],
                    ["number": 21, "title": "C", "body": "Incident: \(incMalformed.uuidString)", "user": ["login": "u"], "created_at": iso.string(from: now)],
                    ["number": 22, "title": "Broken", "body": "Incident: \(incMalformed.uuidString)"], // missing created_at!
                    ["number": 31, "title": "Short1", "body": "Incident: \(incShortPage.uuidString)", "user": ["login": "u"], "created_at": iso.string(from: now)],
                ]
                return (200, ["Link": "<https://api.github.com/issues?page=2>; rel=\"next\""], try! JSONSerialization.data(withJSONObject: rows))
            }
            if pageParam == "2" {
                let rows: [[String: Any]] = [
                    ["number": 32, "title": "Short2", "body": "Incident: \(incShortPage.uuidString)", "user": ["login": "u"], "created_at": iso.string(from: now)],
                ]
                return (200, ["Link": "<https://api.github.com/issues?page=1>; rel=\"prev\""], try! JSONSerialization.data(withJSONObject: rows))
            }
            return (200, [:], Data("[]".utf8))
        }

        let (session, _) = makeMockSession()
        let controller = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults())
        controller.refresh(force: true)

        let finished = await waitUntil(timeout: 5.0) { controller.scopedFailures[.replySync] != nil }
        XCTAssertTrue(finished, "H9-25: Malformed discovery row must surface partial discovery error")
        XCTAssertNil(controller.state.reports.first(where: { $0.incident == incNullUser })?.issue, "H9-25: user:null second match must prevent false auto-link")
        XCTAssertNil(controller.state.reports.first(where: { $0.incident == incMalformed })?.issue, "H9-25: Malformed row carrying marker must prevent false auto-link")
        XCTAssertNil(controller.state.reports.first(where: { $0.incident == incShortPage })?.issue, "H9-26: Short page with rel=\"next\" must fetch page 2 and detect ambiguity")
        await controller.waitForPersistenceForTesting()
    }

    func testH9_27_StaleSaveCallbackDoesNotResurrectExternallyUntrackedReport() async throws {
        let dir = try makeTempDir("h9-27")
        let file = dir.appendingPathComponent("follow-up.json")
        let incR = UUID()
        let incOther = ErrorIncident(kind: .renderer, source: .app)
        let incOther2 = ErrorIncident(kind: .renderer, source: .app)

        var initial = FeedbackFollowUpState()
        initial.register(incident: incR, date: Date())
        try initial.save(to: file)

        let (session, _) = makeMockSession()
        let instance1 = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults())
        let instance2 = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults())

        // Instance 1 untracks R on disk.
        instance1.untrack(incR)
        await instance1.waitForPersistenceForTesting()
        XCTAssertFalse(try FeedbackFollowUpState.load(from: file).reports.contains(where: { $0.incident == incR }))

        // Instance 2 starts save #1 (held), makes another edit advancing persistRevision, then releases save #1.
        let hold1 = DispatchSemaphore(value: 0)
        let hit1 = XCTestExpectation(description: "hit1")
        var heldOnce = false
        instance2.beforePersistWriteHook = {
            if !heldOnce {
                heldOnce = true
                hit1.fulfill()
                hold1.wait()
            }
        }
        instance2.register(incOther)
        await fulfillment(of: [hit1], timeout: 3.0)
        instance2.register(incOther2) // advances persistRevision while save #1 is in flight!
        hold1.signal()
        await instance2.waitForPersistenceForTesting()

        let finalDisk = try FeedbackFollowUpState.load(from: file)
        XCTAssertFalse(finalDisk.reports.contains(where: { $0.incident == incR }), "H9-27: Stale save callback must NOT resurrect externally untracked R")
        XCTAssertTrue(finalDisk.reports.contains(where: { $0.incident == incOther.id }))
        XCTAssertTrue(finalDisk.reports.contains(where: { $0.incident == incOther2.id }))
    }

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

    func testH9_29_StartupNotificationClicksQueuedAndReplayedOnLoadAndLoadFailure() async throws {
        let dir = try makeTempDir("h9-29")
        let file = dir.appendingPathComponent("follow-up.json")
        let inc = UUID()
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        var seed = FeedbackFollowUpState()
        seed.register(incident: inc, date: created)
        try seed.associate(incident: inc, candidates: [
            FeedbackIssue(number: 55, title: "Notify", body: "", author: "reporter", createdAt: created)
        ], manual: true)
        seed.merge(number: 55, replies: [
            FeedbackReply(id: 777, author: "maintainer", body: "Ready", createdAt: created.addingTimeInterval(10))
        ])
        try seed.save(to: file)

        // Case 1: Click arrives while initial async load is blocked -> opens reply #777 after load completes!
        let holdLoad = DispatchSemaphore(value: 0)
        let loadStarted = XCTestExpectation(description: "load started")
        var openedURLs: [URL] = []
        let (session, _) = makeMockSession()
        let controller = FeedbackFollowUpController(
            file: file,
            session: session,
            openURL: { openedURLs.append($0); return true },
            defaults: makeIsolatedDefaults(),
            deferInitialLoad: true,
            beforeInitialLoadHook: {
                loadStarted.fulfill()
                holdLoad.wait()
            }
        )
        await fulfillment(of: [loadStarted], timeout: 3.0)
        controller.handleNotificationClick(replyID: "55:777")
        XCTAssertTrue(openedURLs.isEmpty)
        holdLoad.signal()

        let opened = await waitUntil { openedURLs.count == 1 }
        XCTAssertTrue(opened, "H9-29: Startup notification click queued during load must open once history loads")
        XCTAssertEqual(openedURLs.first?.absoluteString, "https://github.com/xykong/flux-markdown/issues/55#issuecomment-777")
        await controller.waitForPersistenceForTesting()

        // Case 2: Corrupt history file -> startup notification click opens My Feedback window for recovery!
        let badFile = dir.appendingPathComponent("corrupt.json")
        try Data("{corrupt".utf8).write(to: badFile)
        let holdBad = DispatchSemaphore(value: 0)
        let badStarted = XCTestExpectation(description: "bad load started")
        var showedMyFeedback = false
        let controller2 = FeedbackFollowUpController(
            file: badFile,
            session: session,
            defaults: makeIsolatedDefaults(),
            deferInitialLoad: true,
            beforeInitialLoadHook: {
                badStarted.fulfill()
                holdBad.wait()
            }
        )
        controller2.showMyFeedbackHookForTesting = { showedMyFeedback = true }
        await fulfillment(of: [badStarted], timeout: 3.0)
        controller2.handleNotificationClick(replyID: "55:777")
        holdBad.signal()

        let fellBack = await waitUntil { showedMyFeedback }
        XCTAssertTrue(fellBack, "H9-29: Failed initial history load must open My Feedback instead of silently dropping notification click")
    }

    // MARK: - H9-31, H9-32, H9-33, H9-34: Attachment delete key scope, keyMismatch vs read error, showDraft cache boundary, review outcomes

    func testH9_31_H9_32_H9_33_H9_34_AttachmentScopedFailuresKeyMismatchShowDraftAndReviewOutcomes() async throws {
        let dir = try makeTempDir("h9-31-34")
        let inc = ErrorIncident(kind: .renderer, source: .app)

        // Prepare job A on disk (uncertain so Delete hits mock 500 -> failure)
        let draftA = IncidentDraft(inc)
        draftA.notes = "Notes for job A"
        draftA.materialContext = .captured(document: "# Doc A", url: nil, first: nil, last: nil)
        draftA.includeDocument = true
        let zipA = try draftA.prepareDocumentAttachment()
        let jobA = try FeedbackAttachmentJob.prepare(draftA, zip: zipA, expectedZipSHA256: try XCTUnwrap(draftA.attachmentZipSHA256))
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: inc.id, expectedKey: jobA.key) { j in
            j.uploadState = .uncertain
            return true
        }

        let (session, failConfig) = makeMockSession()
        Round9MockGitHubProtocol.handler = { req in
            if req.url?.host == "t.xykong.cc" { return (500, [:], Data()) }
            return (200, [:], Data("[]".utf8))
        }
        let followFile = dir.appendingPathComponent("follow-up.json")
        let controller = FeedbackFollowUpController(file: followFile, session: session, defaults: makeIsolatedDefaults())
        controller.attachmentClientProvider = { FeedbackAttachmentClient(configuration: failConfig) }

        // Fail delete on job A -> failure scoped to (inc.id, jobA.key)
        controller.deleteAttachmentJob(jobA)
        let sawFailA = await waitUntil { controller.scopedFailures[.attachmentDelete(inc.id, jobA.key)] != nil }
        XCTAssertTrue(sawFailA)

        // Replace job A on disk with job B (different key!)
        try FileManager.default.removeItem(at: jobA.folder)
        let draftB = IncidentDraft(inc)
        draftB.notes = "Notes for job B"
        draftB.includeDiagnostics = false
        draftB.materialContext = .captured(document: "# Doc B", url: nil, first: nil, last: nil)
        draftB.includeDocument = true
        let zipB = try draftB.prepareDocumentAttachment()
        let jobB = try FeedbackAttachmentJob.prepare(draftB, zip: zipB, expectedZipSHA256: try XCTUnwrap(draftB.attachmentZipSHA256))
        XCTAssertNotEqual(jobA.key, jobB.key)

        // H9-31: Reloading attachment jobs retires job A's delete failure so it NEVER attaches to job B!
        let reloadedJobs = XCTestExpectation(description: "reloaded jobs")
        controller.reloadAttachmentJobs { reloadedJobs.fulfill() }
        await fulfillment(of: [reloadedJobs], timeout: 3.0)
        XCTAssertNil(controller.scopedFailures[.attachmentDelete(inc.id, jobA.key)], "H9-31: Replacing A with B must retire A's delete failure")
        XCTAssertNil(controller.scopedFailures[.attachmentDelete(inc.id, jobB.key)])

        // H9-32: Revoking stale job A returns explicit `.keyMismatch` (NOT `.notFound`!), and unreadable metadata throws!
        let mismatchOutcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: inc.id,
            expectedKey: jobA.key,
            client: FeedbackAttachmentClient(configuration: failConfig)
        )
        XCTAssertEqual(mismatchOutcome, .keyMismatch, "H9-32: Key mismatch must be distinct from absent (.notFound)")

        // H9-33: Reviewing job A caches A; reviewing replacement job B through ErrorFeedback.showDraft switches to B and archives A's notes!
        let cachedA = jobA.draft()
        ErrorFeedback.showDraft(cachedA, bringForward: false)
        ErrorFeedback.windowForTesting(incidentID: inc.id)?.window?.close()
        let hydratedB = jobB.draft()
        ErrorFeedback.showDraft(hydratedB, bringForward: false)
        let shownDraft = try XCTUnwrap(ErrorFeedback.cachedDraft(for: inc.id))
        XCTAssertEqual(shownDraft.preparedAttachmentJobKey, jobB.key, "H9-33: showDraft must adopt selected job B")
        XCTAssertEqual(shownDraft.materialContext?.document, "# Doc B")
        XCTAssertEqual(shownDraft.notes, "Notes for job B")
        XCTAssertEqual(shownDraft.includeDiagnostics, false)
        XCTAssertEqual(shownDraft.archivedUnrelatedJobNotes[jobA.key], "Notes for job A")
        ErrorFeedback.windowForTesting(incidentID: inc.id)?.window?.close()

        // H9-34: reviewAttachmentJobWithOutcome distinguishes changedOrRemoved vs readFailed!
        let changedOutcome = await withCheckedContinuation { cont in
            controller.reviewAttachmentJobWithOutcome(jobA) { cont.resume(returning: $0) }
        }
        XCTAssertEqual(changedOutcome, .changedOrRemoved)

        // Corrupt job B's metadata -> readFailed + scoped .attachmentReview failure!
        try Data("not-json".utf8).write(to: jobB.metadataFile)
        let readFailedOutcome = await withCheckedContinuation { cont in
            controller.reviewAttachmentJobWithOutcome(jobB) { cont.resume(returning: $0) }
        }
        XCTAssertEqual(readFailedOutcome, .readFailed)
        XCTAssertNotNil(controller.scopedFailures[.attachmentReview(inc.id, jobB.key)])
    }

    // MARK: - H9-35, H9-36, H9-37, H9-38, H9-39, H9-49, H9-53: FeedbackView & FeedbackMaterialWindow

    func testH9_35_H9_36_H9_37_H9_38_H9_39_H9_49_H9_53_FeedbackMaterialAndGeneralDraftInvariants() async throws {
        // H9-35 & H9-36: Reopening materials preserves explicit diagnostics exclusion AND adopts newer general-form notes!
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.notes = "Initial general description"
        store.includeDiagnostics = true

        let mat = FeedbackMaterialWindow(store.makeMaterialDraft())
        defer { mat.window?.close() }
        // User unchecks Include diagnostics in materials window
        mat.setIncludeDiagnosticsForTesting(false)
        XCTAssertFalse(mat.includeDiagnosticsStateForTesting)

        // Reopen materials from unchanged parent -> explicit exclusion MUST survive (H9-35)!
        mat.sync(from: store.makeMaterialDraft())
        XCTAssertFalse(mat.includeDiagnosticsStateForTesting, "H9-35: Reopening materials from unchanged parent must NOT re-enable diagnostics")

        // H9-36: Open review, edit notes in review, then edit general-form notes -> newer general-form description MUST win!
        var latestHandoff: IncidentDraft?
        mat.reportHandler = { latestHandoff = $0 }
        mat.setEditorTextForTesting("# Sample")
        mat.openPage()
        let firstHandoff = try XCTUnwrap(latestHandoff)
        ErrorFeedback.showDraft(firstHandoff, bringForward: false)
        let reportWin = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: store.trackingIncident.id))
        reportWin.simulateNotesEditForTesting("Older review edit")

        // Now edit general-form notes (including deliberate replacement or clear!)
        store.notes = "Newer general edit"
        mat.sync(from: store.makeMaterialDraft())
        mat.openPage()
        let secondHandoff = try XCTUnwrap(latestHandoff)
        ErrorFeedback.showDraft(secondHandoff, bringForward: false)
        XCTAssertEqual(ErrorFeedback.cachedDraft(for: store.trackingIncident.id)?.notes, "Newer general edit",
                       "H9-36: Newer description from Report an Issue must win over older review-window edit")
        reportWin.window?.close()

        // H9-37: Typing after a failed document replacement preserves BOTH existing non-empty sample S AND previous doc!
        let dir = try makeTempDir("h9-37")
        let validDoc = dir.appendingPathComponent("valid.md")
        try "# Original Doc".write(to: validDoc, atomically: true, encoding: .utf8)
        let mat2 = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app)))
        defer { mat2.window?.close() }
        let probeDeadline = Date().addingTimeInterval(2.0)
        while !mat2.hasCompletedInitialSpillProbeForTesting && Date() < probeDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        mat2.setEditorTextForTesting("Existing Sample S")
        mat2.applyChosenDocument(validDoc)
        mat2.applyChosenDocument(dir.appendingPathComponent("missing.md"))
        XCTAssertTrue(mat2.canRestorePreviousDocumentForTesting)
        mat2.setEditorTextForTesting("Fallback pasted fragment")
        XCTAssertEqual(mat2.sampleTextForTesting, "Existing Sample S", "H9-37: Existing non-empty sample S must NOT be overwritten")
        XCTAssertTrue(mat2.canRestorePreviousDocumentForTesting, "H9-37: Previous document must remain restorable")
        XCTAssertTrue(mat2.isSaveEnabledForTesting)

        // H9-38: Async save checks incident ID before writing status
        let outURL = dir.appendingPathComponent("saved-report.md")
        let saveOK = await withCheckedContinuation { cont in
            store.saveReportAsync(to: outURL) { cont.resume(returning: $0) }
        }
        XCTAssertTrue(saveOK)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))

        // H9-39: Both General Feedback and My Feedback fit strictly inside a 640pt desktop!
        let compactDesktop = NSRect(x: 0, y: 0, width: 1024, height: 640)
        let fbGeom = FeedbackWindowController.fittedWindowGeometry(forVisibleFrame: compactDesktop)
        XCTAssertLessThanOrEqual(fbGeom.initialSize.height, 600)
        XCTAssertLessThanOrEqual(fbGeom.minSize.height, 600)
        let fuGeom = FeedbackFollowUpController.fittedWindowGeometry(forVisibleFrame: compactDesktop)
        XCTAssertLessThanOrEqual(fuGeom.initialSize.height, 600)
        XCTAssertLessThanOrEqual(fuGeom.minSize.height, 600)

        // H9-49: Stale async Quick Look summary rejected even when base strings are identical!
        let token1 = store.applyGeneratedDiagnostics("Same base text")
        let oldID = store.trackingIncident.id
        store.startNewReport(preserveCurrent: true)
        let token2 = store.applyGeneratedDiagnostics("Same base text")
        XCTAssertNotEqual(token1.incidentID, token2.incidentID)
        XCTAssertNotEqual(token1.generation, token2.generation)
        store.appendAsyncDiagnosticsIfUnedited("\nWRONG-A", expectingBase: "Same base text", incidentID: token1.incidentID, generation: token1.generation)
        XCTAssertEqual(store.diagnostics, "Same base text", "H9-49: Stale Quick Look completion for A must NOT populate B")
        store.appendAsyncDiagnosticsIfUnedited("\nRIGHT-B", expectingBase: "Same base text", incidentID: token2.incidentID, generation: token2.generation)
        XCTAssertEqual(store.diagnostics, "Same base text\nRIGHT-B")

        // H9-53: startNewReport preserved the previous unsaved draft so it can be restored!
        XCTAssertTrue(store.previousDrafts.contains(where: { $0.id == oldID }))
        XCTAssertTrue(store.restorePreviousDraft(oldID))
        XCTAssertEqual(store.trackingIncident.id, oldID)
        XCTAssertEqual(store.notes, "Newer general edit")
    }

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

    func testH9_50_H9_51_H9_54_RowScopedFailuresNotificationErrorsAndBatchedCompaction() async throws {
        let dir = try makeTempDir("h9-50-54")
        let file = dir.appendingPathComponent("follow-up.json")
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let incLinked = UUID()
        let incUnlinked = UUID()

        var seed = FeedbackFollowUpState()
        seed.register(incident: incLinked, date: created)
        try seed.associate(incident: incLinked, candidates: [
            FeedbackIssue(number: 123, title: "Linked", body: "", author: "reporter", createdAt: created)
        ], manual: true)
        seed.merge(number: 123, replies: [
            FeedbackReply(id: 5001, author: "maintainer", body: "Reply body", createdAt: created.addingTimeInterval(60))
        ])
        seed.register(incident: incUnlinked, date: created)
        try seed.save(to: file)

        let (session, _) = makeMockSession()
        var openShouldSucceed = false
        let controller = FeedbackFollowUpController(
            file: file,
            session: session,
            openURL: { _ in openShouldSucceed },
            defaults: makeIsolatedDefaults()
        )

        // H9-50: Reply open failure & manual link failure stay durably scoped across unrelated refresh!
        let item = try XCTUnwrap(controller.state.unread.first)
        controller.open(item)
        XCTAssertNotNil(controller.scopedFailures[.replyOpen(item.id)])
        controller.link("not-a-valid-issue-url", incident: incUnlinked)
        XCTAssertNotNil(controller.scopedFailures[.manualLink(incUnlinked)])

        // Run unrelated successful refresh -> BOTH row-scoped failures MUST survive!
        Round9MockGitHubProtocol.handler = { _ in (200, [:], Data("[]".utf8)) }
        controller.refresh(force: true)
        let refreshed = await waitUntil { controller.status == ErrorFeedback.text("Replies checked. Unread reminders stay until you click them.") }
        XCTAssertTrue(refreshed)
        XCTAssertNotNil(controller.scopedFailures[.replyOpen(item.id)], "H9-50: Unrelated refresh must not wipe reply-open failure")
        XCTAssertNotNil(controller.scopedFailures[.manualLink(incUnlinked)], "H9-50: Unrelated refresh must not wipe manual-link failure")

        // Succeed opening reply -> clears ONLY .replyOpen(item.id)!
        openShouldSucceed = true
        controller.open(item)
        XCTAssertNil(controller.scopedFailures[.replyOpen(item.id)])
        XCTAssertNotNil(controller.scopedFailures[.manualLink(incUnlinked)])

        // H9-51: Notification authorization error MUST NOT mark notificationsDenied = true!
        controller.notificationAuthorizer = { cb in
            cb(false, NSError(domain: "UNErrorDomain", code: 1))
        }
        controller.askNotifications()
        let sawAuthErr = await waitUntil { controller.scopedFailures[.notificationAuthorization] != nil }
        XCTAssertTrue(sawAuthErr)
        XCTAssertFalse(controller.notificationsDenied, "H9-51: Authorization error must NOT be misreported as user denial")

        // Failed openNotificationSettings records scoped failure!
        openShouldSucceed = false
        controller.openNotificationSettings()
        XCTAssertNotNil(controller.scopedFailures[.notificationSettings])

        // H9-54: 100 pending reports + existing unread history does NOT encode 100x on @MainActor!
        let file54 = dir.appendingPathComponent("follow-up-54.json")
        var bigState = FeedbackFollowUpState()
        let now = Date()
        var pendingIDs: [UUID] = []
        for _ in 0..<100 {
            let id = UUID()
            pendingIDs.append(id)
            bigState.register(incident: id, date: now)
        }
        try bigState.save(to: file54)

        let iso = ISO8601DateFormatter()
        let mockIssues: [[String: Any]] = pendingIDs.enumerated().map { idx, id in
            [
                "number": 1000 + idx,
                "title": "Issue \(idx)",
                "body": "Incident: \(id.uuidString)",
                "user": ["login": "reporter"],
                "created_at": iso.string(from: now),
            ]
        }
        let issuesData = try JSONSerialization.data(withJSONObject: mockIssues)
        Round9MockGitHubProtocol.handler = { req in
            if (req.url?.path ?? "").hasSuffix("/comments") {
                return (200, [:], Data("[]".utf8))
            }
            let pageParam = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value
            if pageParam == "1" {
                return (200, ["Link": "<https://api.github.com/issues?page=1>; rel=\"last\""], issuesData)
            }
            return (200, [:], Data("[]".utf8))
        }

        FeedbackFollowUpState.compactEncodeCountForTesting = 0
        let controller54 = FeedbackFollowUpController(file: file54, session: session, defaults: makeIsolatedDefaults())
        controller54.refresh(force: true)
        let allLinked = await waitUntil(timeout: 10.0) {
            controller54.state.reports.filter({ $0.issue != nil }).count == 100
        }
        XCTAssertTrue(allLinked)
        await controller54.waitForPersistenceForTesting()
        XCTAssertLessThanOrEqual(
            FeedbackFollowUpState.compactEncodeCountForTesting,
            5,
            "H9-54: Linking 100 pending reports must batch-compact off main (<= 5 encodes, not 100+)"
        )
    }
}
