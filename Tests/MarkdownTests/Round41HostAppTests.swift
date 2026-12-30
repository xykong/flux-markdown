import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R41HostGitHubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> (Int, [String: String], Data))?

    static func setHandler(_ handler: ((URLRequest) -> (Int, [String: String], Data))?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> (Int, [String: String], Data))? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let (code, headers, data) = handler?(request) ?? (404, [:], Data())
        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: code,
            httpVersion: nil,
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 41 Wave R41-3 (Host App & CLI: F-01..F-18 + verified inherited lock handoff).
final class Round41HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []
    private var isolatedSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r41-host")
        resetHooks()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        resetHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetHooks() {
        R41HostGitHubURLProtocol.setHandler(nil)
        MainActor.assumeIsolated {
        }
        QuickLookRegistration.globalRepairLockURLForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        QuickLookRegistration.inheritedGlobalLockFDForTesting = nil
        ReadingJourneyStore.onSynchronousPathResolveForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        ErrorFeedback.materialPresenter = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }


    // MARK: - F-01 (P0): Post-timeout small edit cached on close is still persisted to fresh protected file on Quit


    // MARK: - F-02 (P0): Damaged failed-save index cannot delete valid g1 snapshot; handles missing newer & genuine retirement


    // MARK: - F-03 (P0): Two consecutive read failures followed by readable retry still offer Keep Both


    // MARK: - F-04 (P0): Save Oldest Draft exports delimiter-only TSV sample alongside non-empty document


    // MARK: - F-05 (P1): Quit while Discard Draft is pending never recreates discarded draft; retains on removal error


    // MARK: - F-06 (P1): Role-aware repair honors unambiguous FluxMarkdown --default-md-roles across upgrade gap

    func testF06_RoleAwareRepairPreservesUnambiguousSelfChoiceAcrossUpgradeFallbackAndHandlesSplits() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06-ql", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        QuickLookRegistration.globalRepairLockURLForTesting = dir.appendingPathComponent("global.lock")
        let appURL = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let appexURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: appexURL, withIntermediateDirectories: true)

        let selfID = "com.xykong.Markdown"
        let fallbackB = "com.example.FallbackB"
        var didRegister = false
        var writtenRoles: [(String, LSRolesMask, String)] = []

        var rolesJSON: [String: [String: String]] = [:]
        var flatEditors: [String: String] = [:]
        for uti in QuickLookRegistration.types {
            rolesJSON[uti] = ["all": selfID, "viewer": selfID, "editor": selfID]
            flatEditors[uti] = selfID
        }

        let extID = QuickLookRegistration.identifier
        let mockOrderSnapshot = QuickLookRegistration.OrderPreferencesSnapshot(
            displayOrder: .valid([extID]),
            userHasOrdered: .valid(true)
        )
        let mockPluginKitOutput = "+    \(extID)(1.0)\tUUID\t\(appexURL.path)\n"

        let resSelf = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: flatEditors,
            explicitEditorRoles: rolesJSON,
            captureEditors: { Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, fallbackB) }) },
            currentEditorProvider: { _ in didRegister ? selfID : fallbackB },
            setEditorProvider: { uti, handler in
                writtenRoles.append((uti, .all, handler))
                return noErr
            },
            orderSnapshotProvider: { mockOrderSnapshot },
            runner: { cmd, args in
                if cmd.hasSuffix("lsregister") { didRegister = true }
                if cmd.hasSuffix("pluginkit"), args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: mockPluginKitOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { _ in
                let cur = didRegister ? selfID : fallbackB
                return QuickLookRegistration.EditorRoleHandlers(all: cur, viewer: cur, editor: cur)
            },
            setRoleHandlerProvider: { uti, mask, handler in
                writtenRoles.append((uti, mask, handler))
                return noErr
            },
            ledgerURL: dir.appendingPathComponent("ledger-self.json")
        )
        XCTAssertTrue(resSelf.succeeded, "F-06 self repair errors: \(resSelf.errors)")
        XCTAssertTrue(writtenRoles.isEmpty, "F-06: Must NOT write temporary upgrade fallback B when explicit snapshot selected FluxMarkdown for all three roles")
        XCTAssertEqual(resSelf.editorVerificationStatus, QuickLookRepairResult.EditorVerificationStatus.preserved)

        // Split roles (viewer=Reader, editor=Writer) -> still preserved cleanly!
        didRegister = false
        writtenRoles.removeAll()
        let readerID = "com.example.Reader"
        let writerID = "com.example.Writer"
        var liveViewer: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, readerID) })
        var liveEditor: [String: String] = Dictionary(uniqueKeysWithValues: QuickLookRegistration.types.map { ($0, writerID) })
        var splitRoles: [String: [String: String]] = [:]
        var splitFlat: [String: String] = [:]
        for uti in QuickLookRegistration.types {
            splitRoles[uti] = ["all": writerID, "viewer": readerID, "editor": writerID]
            splitFlat[uti] = writerID
        }
        let resSplit = QuickLookRegistration.repair(
            appURL: appURL,
            explicitEditors: splitFlat,
            explicitEditorRoles: splitRoles,
            captureEditors: { liveEditor },
            currentEditorProvider: { liveEditor[$0] },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: { mockOrderSnapshot },
            runner: { cmd, args in
                if cmd.hasSuffix("lsregister") {
                    didRegister = true
                    for uti in QuickLookRegistration.types { liveViewer[uti] = selfID }
                }
                if cmd.hasSuffix("pluginkit"), args.contains("-m") {
                    return RegistrationCommandResult(status: 0, output: mockPluginKitOutput)
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            preserveConcurrentExplicitEditors: true,
            roleHandlersProvider: { uti in
                QuickLookRegistration.EditorRoleHandlers(all: liveEditor[uti], viewer: liveViewer[uti], editor: liveEditor[uti])
            },
            setRoleHandlerProvider: { uti, mask, handler in
                writtenRoles.append((uti, mask, handler))
                if mask == .viewer { liveViewer[uti] = handler }
                if mask == .editor { liveEditor[uti] = handler }
                return noErr
            },
            ledgerURL: dir.appendingPathComponent("ledger-split.json")
        )
        XCTAssertTrue(resSplit.succeeded, "F-06 split repair errors: \(resSplit.errors)")
        for uti in QuickLookRegistration.types {
            XCTAssertEqual(liveViewer[uti], readerID)
            XCTAssertEqual(liveEditor[uti], writerID)
        }
    }

    // MARK: - F-07 (P1): Linking replacement Issue B after failed unlink of A persists B as sole primary with A excluded


    // MARK: - F-08 (P1): Restoring rotated Keep Both draft populates parent from owner A while keeping B active


    // MARK: - F-09 (P1): Same-file reload retains committed canonical path and disables sync symlink resolution on main

    @MainActor
    func testF09_SameFileReloadDoesNotPerformSynchronousMainThreadPathResolution() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09-reload", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("doc.md")
        try "# v1\n".write(to: file, atomically: true, encoding: .utf8)
        let canon = ReadingJourneyStore.path(file)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let view = MarkdownWebView(
            content: "# v1\n",
            isTruncated: false,
            fileURL: file,
            appearanceMode: .light,
            viewMode: .preview,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            defaultCopyFormat: .markdown,
            contentsSide: .right,
            nativeToolbarWidth: 200,
            starReminder: StarReminderSession()
        )
        let coord = view.makeCoordinator()
        coord.setCurrentCanonicalPathForTesting(canon)
        coord.bindForTesting(webView: webView, fileURL: file, rendererReady: true)
        let gen = coord.committedDOMGenerationForTesting ?? coord.currentScopeForTesting.uuidString

        var syncResolvesOnMain = 0
        ReadingJourneyStore.onSynchronousPathResolveForTesting = { _ in
            if Thread.isMainThread { syncResolvesOnMain += 1 }
        }

        // Simulate clearing lookup cache without dropping committed path, AND even when BOTH paths are nil!
        coord.setCurrentCanonicalPathForTesting(nil)
        let saveBody: [String: Any] = [
            "action": "save",
            "generation": gen,
            "documentId": ReadingJourneyStore.documentID(canonicalPath: canon),
            "state": ["scrollY": 80.0, "zoom": 1.0, "progress": 0.25]
        ]
        XCTAssertTrue(coord.routeReadingJourneyBody(saveBody, webView: webView))
        XCTAssertEqual(syncResolvesOnMain, 0, "F-09: Committed DOM canonical path must survive reload without sync main-thread resolution")

        // Even if committed path is also nil (e.g. cold slow TSV lookup), host bridge MUST NOT resolve synchronously!
        coord.clearCommittedCanonicalPathForTesting()
        XCTAssertTrue(coord.routeReadingJourneyBody(saveBody, webView: webView))
        XCTAssertEqual(syncResolvesOnMain, 0, "F-09: Host ReadingJourneyBridge must disable synchronous path resolution on main")
    }

    // MARK: - F-10 (P1): UI scene updates, PDF setup, block copy, and Feedback refresh use cached prefs without disk stall


    // MARK: - F-11 (P1): Pre-mutation obsolete unclaimed discard settles on confirming rescan; true failure still blocks quit


    // MARK: - F-12 (P2): --reconcile-editor-state rejects unescaped long options and accepts -- or ./--name

    func testF12_ReconcileEditorStateRejectsUnescapedLongOptionsAndAllowsEscapedPaths() {
        let modes = [
            "--default-md-state", "--default-md-roles", "--reconcile-editor-state",
            "--repair-quicklook", "--quicklook-diagnostics", "--quicklook-self-test",
            "--export-pdf", "--register-only", "--unknown-flag"
        ]
        for flag in modes {
            let parsed = CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", flag])
            if case .invalid(_, let mode) = parsed {
                XCTAssertEqual(mode, "--reconcile-editor-state", "F-12: Unescaped option \(flag) must fail usage validation")
            } else {
                XCTFail("F-12: Expected .invalid for --reconcile-editor-state \(flag), got \(parsed)")
            }
        }
        // Bare `--` terminator is also invalid.
        if case .invalid(_, let mode) = CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "--"]) {
            XCTAssertEqual(mode, "--reconcile-editor-state")
        } else {
            XCTFail("F-12: Bare `--` terminator must be rejected")
        }
        // Escaped literal paths work!
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "--", "--literal.json"]),
            .reconcileEditorState(baselinePath: "--literal.json")
        )
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "./--literal.json"]),
            .reconcileEditorState(baselinePath: "./--literal.json")
        )
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--reconcile-editor-state", "/tmp/baseline.json"]),
            .reconcileEditorState(baselinePath: "/tmp/baseline.json")
        )
    }

    // MARK: - F-13 (P2): Role snapshot errors reference --default-md-roles and describe both formats in all 6 locales

    func testF13_RoleSnapshotErrorsReferenceDefaultMDRolesAndDescribeBothFormatsInAllLocales() {
        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            let roleErr = CLIErrorGuidance.formatUnrepresentableEditorState(
                invalidTypes: ["net.daringfireball.markdown"],
                stage: "default-md-roles-capture",
                languagePreference: lang
            )
            XCTAssertTrue(roleErr.contains("--default-md-roles"), "F-13 (\(lang)): roles capture error must advise --default-md-roles")
            XCTAssertFalse(roleErr.contains("--default-md-state"), "F-13 (\(lang)): roles capture error must NOT direct to legacy --default-md-state")

            let invalidErr = CLIErrorGuidance.formatInvalidEditorState(languagePreference: lang)
            XCTAssertTrue(invalidErr.contains("role-handlers"), "F-13 (\(lang)): invalid editor-state error must describe role-handlers format")
            XCTAssertTrue(invalidErr.contains("--default-md-roles"), "F-13 (\(lang)): invalid editor-state error must recommend --default-md-roles")
            XCTAssertTrue(invalidErr.contains("--default-md-state"), "F-13 (\(lang)): invalid editor-state error must remain backward compatible")
        }
    }

    // MARK: - F-14 (P2): Scan failure vs unreadable data have distinct accurate copy with no unavailable discard claim


    // MARK: - F-15 (P2): Clear Settings History invalidates archived originating draft's untouched diagnostics while keeping edits


    // MARK: - F-16 (P2): Parent marks restored draft loading until bytes arrive and surfaces retry on failure


    // MARK: - F-17 (P2): Exact positive Int64 decoder rejects fractional 42.5, booleans, and overflow in boundary rechecks


    // MARK: - F-18 (P3): Batch-open failure summary names Markdown and TSV across all 6 locales with 32 MB limit

    func testF18_BatchOpenFailureSummaryIncludesTSVAnd32MBLimitAcrossAllSixLocales() {
        let tsvA = URL(fileURLWithPath: "/tmp/a.tsv")
        let tsvB = URL(fileURLWithPath: "/tmp/b.tsv")
        let err = CocoaError(.fileReadNoPermission)

        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            let summary = WelcomeView.summarizeBatchFailures([(err, tsvA), (err, tsvB)])
            XCTAssertNotNil(summary)
            let text = summary?.summaryGuidance ?? ""
            XCTAssertTrue(text.contains("TSV"), "F-18 (\(lang)): Batch failure guidance must mention TSV")
            XCTAssertTrue(text.contains("Markdown"), "F-18 (\(lang)): Batch failure guidance must mention Markdown")
            XCTAssertTrue(text.contains("32"), "F-18 (\(lang)): Batch failure guidance must preserve 32 MB limit")
        }
        LocalizationManager.apply(languageCode: "en")
    }

    // MARK: - Cross-Slice build_scripts_tests F-04: Verified single-owner global lock FD handoff

    func testCrossSliceF04_VerifiedInheritedGlobalLockFDAllowsOwnerAndBlocksUnrelatedHolder() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f04-lock", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockURL = dir.appendingPathComponent("QuickLookRepairGlobal.lock")
        let baselineURL = dir.appendingPathComponent("baseline.json")
        try Data("{}".utf8).write(to: baselineURL)

        QuickLookRegistration.globalRepairLockURLForTesting = lockURL
        QuickLookRegistration.lockAcquireTimeoutForTesting = 0.08

        let ownerFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(ownerFD, 0)
        defer {
            _ = flock(ownerFD, LOCK_UN)
            Darwin.close(ownerFD)
        }
        XCTAssertEqual(flock(ownerFD, LOCK_EX | LOCK_NB), 0)

        // 1) Without inherited FD -> fails busy against the held global lock!
        QuickLookRegistration.inheritedGlobalLockFDForTesting = nil
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineURL),
            .failed(stage: "reconcile-global-lock-busy", reason: .operationFailed)
        )

        // 2) With verified owning inherited FD -> succeeds AND keeps parent's lock held!
        QuickLookRegistration.inheritedGlobalLockFDForTesting = ownerFD
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineURL),
            .succeeded
        )
        // Confirm competing open file description STILL gets EWOULDBLOCK (parent lock was NOT unlocked!).
        let competitorFD = Darwin.open(lockURL.path, O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(competitorFD, 0)
        defer { Darwin.close(competitorFD) }
        XCTAssertEqual(flock(competitorFD, LOCK_EX | LOCK_NB), -1)
        XCTAssertEqual(errno, EWOULDBLOCK)

        // 3) Passing an UNLOCKED FD to the same file while `ownerFD` holds lock -> rejected (busy)!
        QuickLookRegistration.inheritedGlobalLockFDForTesting = competitorFD
        XCTAssertEqual(
            QuickLookRegistration.reconcileEditorBaselineDetailed(from: baselineURL),
            .failed(stage: "reconcile-global-lock-busy", reason: .operationFailed)
        )
    }
}
