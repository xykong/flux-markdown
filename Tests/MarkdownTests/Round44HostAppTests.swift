import AppKit
import Darwin
import Foundation
import UserNotifications
import WebKit
import XCTest

/// Isolated regression tests for Round 44 Wave R44-3 (Host App: F-01..F-16).
final class Round44HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r44-host")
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
        MainActor.assumeIsolated {
            MarkdownWebView.Coordinator.resetDetachedPreservedConflictsForTesting()
            MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = nil
            MarkdownWebView.Coordinator.preservedConflictRevealHandlerForTesting = nil
        }
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.savePreservedConflictHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        DocumentPositionStore.shared.onBlockingSymlinkResolveForTesting = nil
        DocumentPositionStore.searchRequests.onBlockingSymlinkResolveForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.secondaryRecoveryObserverForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }


    // MARK: - F-01 (P0): Queued ZIP save must not replace an unrelated external file X after A's mismatch


    // MARK: - F-02 (P0): Inconclusive destination verification must not evict oldest draft or retire failed-save snapshot


    // MARK: - F-03 (P1): Quit must not accept a stale material save after parent edited an inactive draft


    // MARK: - F-04 (P1): Archiving via New Report during recovery retry must preserve newly typed notes and warnings


    // MARK: - F-05 (P1): Rescan while close spill save is in flight must not strand parent in permanent loading state


    // MARK: - F-06 (P1): Material displaced-file recovery survives edits, second conflicts, and late close failures


    // MARK: - F-07 (P1): Document URL change and 4+ newer notices must not drop PDF/HTML preserved-file recovery

    @MainActor
    func testF07_URLChangeAndFourNewerNoticesPreservePDFAndHTMLConflictRecovery() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f07-export", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc1 = dir.appendingPathComponent("doc1.md")
        let doc2 = dir.appendingPathComponent("doc2.md")
        let hiddenHTML = dir.appendingPathComponent(".flux-hidden-html.html")
        let rescuedHTML = dir.appendingPathComponent("rescued.html")
        let hiddenBytes = Data("<html>PRESERVED-HTML-F07</html>".utf8)
        try "# Doc 1".write(to: doc1, atomically: true, encoding: .utf8)
        try "# Doc 2".write(to: doc2, atomically: true, encoding: .utf8)
        try hiddenBytes.write(to: hiddenHTML)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: doc1, rendererReady: true)

        var detachedPromoted: [MarkdownWebView.Coordinator.PendingExportPreservedConflict] = []
        MarkdownWebView.Coordinator.detachedPreservedConflictPresenterForTesting = { detachedPromoted.append($0) }
        MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = { rescuedHTML }

        coord.htmlFileWriterForTesting = { _, _, done in
            done(.failure(DestinationPublicationError.destinationChangedPreservingFile(hiddenHTML, isHiddenStaging: true)))
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html>new</html>",
            to: dir.appendingPathComponent("target.html"),
            defaultFilename: "target.html",
            frozenScope: coord.errorRegistry.scope,
            frozenFileURL: doc1,
            frozenSettings: [:],
            frozenUILanguage: "en",
            attemptSequence: 1,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { coord.pendingPreservedConflictsForTesting.count == 1 })

        // Mount 4 distinct newer standard notices -> MUST NOT evict the preserved-conflict notice!
        for i in 1...4 {
            let inc = ErrorFeedback.capture(.link, stage: "extra-\(i)", useCachedPreferences: true)
            IncidentNotice.attach(to: webView, incident: inc, noticeGroupKey: "extra-group-\(i)")
        }
        XCTAssertTrue(
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains {
                $0.noticeGroupKey?.hasPrefix("preserved-conflict-") == true
            },
            "F-07: Four distinct newer notices must NOT evict an unresolved preserved-conflict notice"
        )

        // Transition coordinator to doc2 -> inline notice removed from doc2's view, recovery transferred to detached store!
        coord.transitionDocumentURLForTesting(to: doc2, in: webView)
        XCTAssertFalse(
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains {
                $0.noticeGroupKey?.hasPrefix("preserved-conflict-") == true
            },
            "F-07: Old document's conflict notice must not appear as a failure of doc2"
        )
        XCTAssertEqual(detachedPromoted.count, 1, "F-07: URL change must transfer pending recovery to detached store")
        detachedPromoted[0].recoveryAction()
        XCTAssertTrue(waitUntil(timeout: 3.0) { FileManager.default.fileExists(atPath: rescuedHTML.path) })
        XCTAssertEqual(try Data(contentsOf: rescuedHTML), hiddenBytes)
    }

    // MARK: - F-08 (P1): Cold host bootstrap does not block main queue and lets intervening edits win

    @MainActor
    func testF08_HostBootstrapRunsOffMainAndPreservesInterveningEdits() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f08-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("preferences.plist")
        let savedDict: [String: Any] = [
            "uiLanguage": "de",
            "preferredAppearanceMode": AppearanceMode.dark.rawValue,
            "_migratedFromAppGroup": true,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: savedDict, format: .binary, options: 0)
        try plistData.write(to: plistURL, options: .atomic)

        let readerEntered = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false, deferInitialDiskLoad: true)
        store.diskDataReaderForTesting = { url in
            readerEntered.signal()
            _ = releaseReader.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }

        let pref = AppearancePreference(
            sharedStore: store,
            localStore: isolation.defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false
        )

        var bootstrapDone = false
        pref.startAsyncHostBootstrap(migrateFromAppGroup: false) {
            bootstrapDone = true
        }
        XCTAssertEqual(readerEntered.wait(timeout: .now() + 3.0), .success)

        // Main queue remains completely responsive while disk loader is held!
        var heartbeatRan = false
        let hbExp = expectation(description: "main heartbeat")
        DispatchQueue.main.async {
            heartbeatRan = true
            hbExp.fulfill()
        }
        wait(for: [hbExp], timeout: 1.0)
        XCTAssertTrue(heartbeatRan, "F-08: Main queue must stay responsive while preference bootstrap waits on disk")
        XCTAssertFalse(bootstrapDone)

        // Release disk loader -> saved German language and Dark mode take effect once!
        releaseReader.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { bootstrapDone })
        XCTAssertEqual(pref.cachedUILanguage, "de")
        XCTAssertEqual(pref.currentMode, .dark)

        // Scenario B: Intervening user edit before bootstrap finishes MUST win!
        let reader2Entered = DispatchSemaphore(value: 0)
        let releaseReader2 = DispatchSemaphore(value: 0)
        let store2 = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false, deferInitialDiskLoad: true)
        store2.diskDataReaderForTesting = { url in
            reader2Entered.signal()
            _ = releaseReader2.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        let pref2 = AppearancePreference(
            sharedStore: store2,
            localStore: isolation.defaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false,
            useCachedInitialRead: true,
            deferHostBootstrap: false
        )
        var bootstrap2Done = false
        pref2.startAsyncHostBootstrap(migrateFromAppGroup: false) { bootstrap2Done = true }
        XCTAssertEqual(reader2Entered.wait(timeout: .now() + 3.0), .success)

        pref2.uiLanguage = "fr"
        pref2.setAppearance(.light, source: .toolbar)
        releaseReader2.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { bootstrap2Done })
        XCTAssertEqual(pref2.cachedUILanguage, "fr", "F-08: Intervening user language edit must win over delayed bootstrap")
        XCTAssertEqual(pref2.currentMode, .light, "F-08: Intervening user appearance edit must win over delayed bootstrap")
    }

    // MARK: - F-09 (P1): UI failure presentation must never trigger synchronous disk preference reloads


    // MARK: - F-10 (P2): ZIP panel fails completion and disables reveal when readback detects replacement


    // MARK: - F-11 (P2): Cancelling alternate HTML destination preserves frozen export retry notice

    @MainActor
    func testF11_CancellingAlternateHTMLDestinationRetainsFrozenRetryNotice() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f11-html", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc = dir.appendingPathComponent("doc.md")
        try "# Original".write(to: doc, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: doc, rendererReady: true)

        let frozenHTML = "<html><body>FROZEN-SNAPSHOT-V1</body></html>"
        var writeAttempts = 0
        var writtenPayloads: [(URL, String)] = []
        coord.htmlFileWriterForTesting = { html, dest, done in
            writeAttempts += 1
            if writeAttempts == 1 {
                done(.failure(CocoaError(.fileWriteNoPermission)))
            } else {
                writtenPayloads.append((dest, html))
                done(.success(()))
            }
        }

        let retryDest = dir.appendingPathComponent("retry-out.html")
        var panelCalls = 0
        coord.htmlSavePanelProviderForTesting = { _, cb in
            panelCalls += 1
            if panelCalls == 1 {
                cb(nil) // User cancels save panel!
            } else {
                cb(retryDest)
            }
        }

        coord.writeFrozenHTMLSnapshot(
            htmlString: frozenHTML,
            to: dir.appendingPathComponent("first-out.html"),
            defaultFilename: "doc.html",
            frozenScope: coord.errorRegistry.scope,
            frozenFileURL: doc,
            frozenSettings: [:],
            frozenUILanguage: "en",
            attemptSequence: 1,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            webView.subviews.compactMap({ $0 as? IncidentNotice }).contains { $0.failureKind == .exportHTML }
        })
        let notice = try XCTUnwrap(webView.subviews.compactMap({ $0 as? IncidentNotice }).first { $0.failureKind == .exportHTML })

        // First click -> save panel cancelled -> notice MUST stay mounted!
        notice.performPrimaryRecoveryForTesting()
        XCTAssertEqual(panelCalls, 1)
        XCTAssertTrue(notice.superview === webView, "F-11: Cancelling save panel must keep frozen export retry notice mounted")

        // Change live document on disk, click retry a second time -> writes ORIGINAL frozen bytes and retires notice!
        try "# Modified After Export".write(to: doc, atomically: true, encoding: .utf8)
        notice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { writtenPayloads.count == 1 })
        XCTAssertEqual(writtenPayloads.first?.0, retryDest)
        XCTAssertEqual(writtenPayloads.first?.1, frozenHTML, "F-11: Second retry must write exact original frozen HTML")
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            !webView.subviews.compactMap({ $0 as? IncidentNotice }).contains { $0.failureKind == .exportHTML }
        }, "F-11: Notice must retire after retry write succeeds")
    }

    // MARK: - F-12 (P2): Back/Forward commands queue while canonical path is pending and replay on bind

    @MainActor
    func testF12_NativeReadingNavigationQueuesUntilCanonicalBindAndClearsOnDocumentSwitch() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f12-nav", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        try "# A".write(to: docA, atomically: true, encoding: .utf8)
        try "# B".write(to: docB, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: docA, rendererReady: true)

        var replayedDirections: [Int] = []
        coord.readingHistoryNavigatorForTesting = { replayedDirections.append($0) }

        // While canonical path is still unresolved (`nil`), Back (-1) and Forward (+1) queue instead of being dropped!
        coord.triggerReadingNavigationForTesting(direction: -1)
        XCTAssertTrue(replayedDirections.isEmpty, "F-12: Navigation must queue until canonical path binds")

        let genA = coord.errorRegistry.scope.uuidString
        coord.triggerPendingReadingNavigationReplayForTesting(in: webView, for: docA, canonicalPath: docA.path, generation: genA)
        XCTAssertEqual(replayedDirections, [-1], "F-12: Queued Back navigation must replay once canonical path binds")

        // Repeat for Forward (+1) on docB, then switch to docA before binding -> MUST clear and NOT fire!
        coord.transitionDocumentURLForTesting(to: docB, in: webView)
        coord.triggerReadingNavigationForTesting(direction: 1)
        XCTAssertEqual(replayedDirections, [-1])
        let genB = coord.errorRegistry.scope.uuidString
        coord.triggerPendingReadingNavigationReplayForTesting(in: webView, for: docB, canonicalPath: docB.path, generation: genB)
        XCTAssertEqual(replayedDirections, [-1, 1], "F-12: Queued Forward navigation must replay once canonical path binds")

        // Superseding document switch before bind drops the stale queued command.
        coord.transitionDocumentURLForTesting(to: docA, in: webView)
        coord.triggerReadingNavigationForTesting(direction: -1)
        coord.transitionDocumentURLForTesting(to: docB, in: webView)
        coord.triggerPendingReadingNavigationReplayForTesting(in: webView, for: docB, canonicalPath: docB.path, generation: coord.errorRegistry.scope.uuidString)
        XCTAssertEqual(replayedDirections, [-1, 1], "F-12: Queued navigation must NOT replay on a superseding document")
    }

    // MARK: - F-13 (P2): Superseded Find completion must not resolve symlinks synchronously on main thread

    @MainActor
    func testF13_SupersededFindCompletionPerformsZeroBlockingSymlinkResolutionAndPreservesOtherSearch() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f13-find", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc1 = dir.appendingPathComponent("doc1.md")
        let doc2 = dir.appendingPathComponent("doc2.md")
        try "# Doc 1".write(to: doc1, atomically: true, encoding: .utf8)
        try "# Doc 2".write(to: doc2, atomically: true, encoding: .utf8)

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        coord.bindForTesting(webView: webView, fileURL: doc1, rendererReady: true)

        // Register search requests for BOTH doc1 and doc2.
        let req1 = try XCTUnwrap(DocumentPositionStore.searchRequests.setIfNewer(.search, for: doc1, canonicalPath: doc1.path, arrivalSequence: nil))
        let req2 = try XCTUnwrap(DocumentPositionStore.searchRequests.setIfNewer(.search, for: doc2, canonicalPath: doc2.path, arrivalSequence: nil))
        defer {
            DocumentPositionStore.searchRequests.discard(for: doc1, id: req1, allowBlockingResolve: false)
            DocumentPositionStore.searchRequests.discard(for: doc2, id: req2, allowBlockingResolve: false)
        }

        // Exercise both success AND error completions after a newer non-search arrival removes doc1's mapping!
        for isErrorCase in [false, true] {
            let activeReq = try XCTUnwrap(DocumentPositionStore.searchRequests.setIfNewer(.search, for: doc1, canonicalPath: doc1.path, arrivalSequence: nil))
            var capturedEvalCallback: ((Any?, Error?) -> Void)?
            coord.attemptPendingSearch(
                in: webView,
                for: doc1,
                requestID: activeReq,
                canonicalPath: nil,
                evaluator: { _, cb in capturedEvalCallback = cb }
            )
            // Newer non-search arrival removes doc1's mapping while doc2 remains pending.
            DocumentPositionStore.searchRequests.discard(for: doc1, id: activeReq, canonicalPath: doc1.path, allowBlockingResolve: false)

            var blockingResolveCount = 0
            DocumentPositionStore.searchRequests.onBlockingSymlinkResolveForTesting = { _ in blockingResolveCount += 1 }
            if isErrorCase {
                capturedEvalCallback?(nil, NSError(domain: "TestFind", code: 1))
            } else {
                capturedEvalCallback?(true, nil)
            }
            XCTAssertEqual(blockingResolveCount, 0, "F-13: Superseded Find callback (isError=\(isErrorCase)) must NOT invoke blocking symlink resolution")
            XCTAssertEqual(
                DocumentPositionStore.searchRequests.peek(for: doc2, canonicalPath: doc2.path, allowBlockingResolve: false)?.id,
                req2,
                "F-13: Unrelated second document's search request must survive"
            )
        }
    }

    // MARK: - F-14 (P2): Deferred Quick Look self-test preserves original settings/probe and delivers in order

    @MainActor
    func testF14_DeferredQuickLookSelfTestDeliversInChronologicalOrderWithOriginalIncidentContext() throws {
        let prevPref = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { self.isolation.preference }
        defer { ErrorFeedback.preferenceProvider = prevPref }

        let selfTest = QuickLookSelfTest()
        selfTest.defaultsStoreForTesting = isolation.defaults
        selfTest.pollDelayForTesting = 0.01
        selfTest.cleanupTimeoutForTesting = 5.0
        selfTest.extensionInfoProviderForTesting = {
            (URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"), "1.0", "1")
        }

        isolation.preference.baseFontSize = 15
        let lock = NSLock()
        var currentStatus: Int32 = -15
        var removeCount = 0
        var runACleanupEntered = false
        let releaseRunACleanup = DispatchSemaphore(value: 0)
        let holdRunBPoll = DispatchSemaphore(value: 0)
        var runBPollCount = 0
        defer {
            releaseRunACleanup.signal()
            holdRunBPoll.signal()
        }

        selfTest.logQueryRunnerForTesting = { _ in
            let (code, waitB) = lock.withLock { () -> (Int32, Bool) in
                if currentStatus == -1 {
                    runBPollCount += 1
                    return (-1, runBPollCount == 1)
                }
                return (currentStatus, false)
            }
            if waitB { _ = holdRunBPoll.wait(timeout: .now() + 5.0) }
            return RegistrationCommandResult(status: code, output: "")
        }
        selfTest.removeDirectoryForTesting = { url in
            let n = lock.withLock { () -> Int in
                removeCount += 1
                if removeCount == 1 { runACleanupEntered = true }
                return removeCount
            }
            if n == 1 { _ = releaseRunACleanup.wait(timeout: .now() + 5.0) }
            try? FileManager.default.removeItem(at: url)
        }

        var deliveryOrder: [String] = []
        var incidentA: ErrorIncident?
        var incidentB: ErrorIncident?

        // Start Run A (fails with ETIMEDOUT at baseFontSize=15); delay A's cleanup.
        selfTest.show(presentFailure: { inc in
            deliveryOrder.append("A")
            incidentA = inc
        })
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runACleanupEntered } })

        // Start Run B (fails with ENOENT), release A's cleanup while B is running, change baseFontSize=22!
        lock.withLock { currentStatus = -1 }
        isolation.preference.baseFontSize = 22
        selfTest.show(presentFailure: { inc in
            deliveryOrder.append("B")
            incidentB = inc
        })
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runBPollCount >= 1 } && selfTest.isRunning })

        releaseRunACleanup.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.08))
        XCTAssertTrue(deliveryOrder.isEmpty, "Run A must wait while Run B is active")

        // Finish Run B -> Run A MUST present BEFORE Run B with A's ORIGINAL baseFontSize=15 and ETIMEDOUT!
        holdRunBPoll.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { deliveryOrder.count == 2 })
        XCTAssertEqual(deliveryOrder, ["A", "B"], "F-14: Deferred Run A must present in chronological order before Run B")
        let incA = try XCTUnwrap(incidentA)
        let incB = try XCTUnwrap(incidentB)
        XCTAssertEqual(incA.settings["baseFontSize"], "15", "F-14: Run A must retain its original setting at finalize time")
        XCTAssertEqual(incB.settings["baseFontSize"], "22", "F-14: Run B must reflect the later setting")
        XCTAssertTrue(incA.codes.contains { $0.code == Int(ETIMEDOUT) })
        XCTAssertTrue(incB.codes.contains { $0.code == Int(ENOENT) })
    }

    // MARK: - F-15 (P2): Unlinking or resolving issue B restores issue A's failed notification incident on banner


    // MARK: - F-16 (P3): CLI PDF preserved-conflict stderr recovery instructions are localized across all 6 languages

    @MainActor
    func testF16_CLIPreservedConflictStderrMessageIsLocalizedAcrossAllSixLanguagesAndRoutes() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f16-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inURL = dir.appendingPathComponent("doc.md")
        let outURL = dir.appendingPathComponent("out.pdf")
        let hiddenPreserved = dir.appendingPathComponent(".flux-hidden-f16.pdf")
        let visiblePreserved = dir.appendingPathComponent("out-conflict.pdf")
        try "# hi".write(to: inURL, atomically: true, encoding: .utf8)
        try Data("hidden".utf8).write(to: hiddenPreserved)
        try Data("visible".utf8).write(to: visiblePreserved)

        let expectedPrefixByLocale: [String: String] = [
            "en": "Error: Another save changed",
            "zh-Hans": "错误：PDF 导出期间另一项保存修改了",
            "de": "Fehler: Ein anderer Speichervorgang hat",
            "es": "Error: Otro guardado modificó",
            "fr": "Erreur : Un autre enregistrement a modifié",
            "ar": "خطأ: غيّرت عملية حفظ أخرى",
        ]

        for (lang, expectedPrefix) in expectedPrefixByLocale {
            for isHidden in [true, false] {
                for useTimeoutRoute in [true, false] {
                    let preserved = isHidden ? hiddenPreserved : visiblePreserved
                    var cliExit: Int32?
                    var cliMsg: String?
                    var cliReport: String?
                    let exporter = CLIExporter(
                        rawInputPath: inURL.path,
                        rawOutputPath: outURL.path,
                        timeoutSeconds: 2.0,
                        exitHandler: { cliExit = $0 }
                    )
                    exporter.messageOutputHandlerForTesting = { cliMsg = $0 }
                    exporter.reportOutputHandlerForTesting = { cliReport = $0 }
                    exporter.precomputeLocalizationForTesting(languagePreference: lang)

                    let conflict = PDFPublicationArbiter.PreservedConflict(url: preserved, isHidden: isHidden)
                    if useTimeoutRoute {
                        let arbiter = PDFPublicationArbiter()
                        XCTAssertTrue(arbiter.tryBeginCommit())
                        XCTAssertTrue(arbiter.finishCommit(succeeded: false, preservedConflict: conflict))
                        exporter.installActivePrintForTesting(arbiter: arbiter, cancelPrint: {})
                        exporter.triggerTimeoutForTesting()
                    } else {
                        exporter.triggerNormalPreservedConflictCompletionForTesting(conflict)
                    }

                    XCTAssertTrue(waitUntil(timeout: 5.0) { cliExit != nil })
                    XCTAssertEqual(cliExit, 1)
                    let stderrMsg = try XCTUnwrap(cliMsg)
                    XCTAssertTrue(
                        stderrMsg.contains(expectedPrefix),
                        "F-16: Expected localized prefix '\(expectedPrefix)' for lang=\(lang) hidden=\(isHidden) timeout=\(useTimeoutRoute); got: \(stderrMsg)"
                    )
                    XCTAssertTrue(stderrMsg.contains(outURL.path), "Exact destination path must appear on local stderr")
                    XCTAssertTrue(stderrMsg.contains(preserved.path), "Exact preserved path must appear on local stderr")
                    if lang != "en" {
                        XCTAssertFalse(
                            stderrMsg.contains("Error: Another save changed"),
                            "F-16: Non-English locale '\(lang)' must not fall back to literal English instructions"
                        )
                    }
                    if let report = cliReport {
                        XCTAssertFalse(report.contains(outURL.path), "Sanitized report must never leak destination path")
                        XCTAssertFalse(report.contains(preserved.path), "Sanitized report must never leak preserved path")
                    }
                }
            }
        }
    }
}
