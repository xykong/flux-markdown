import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 43 Wave R43-3 (Host App: F-01..F-14).
final class Round43HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r43-host")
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
        }
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.savePreservedConflictHookForTesting = nil
        PDFPrintOperationRunner.beforeMainDeliveryAfterFinishCommitHookForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = nil
        MarkdownWebView.Coordinator.preservedConflictRevealHandlerForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        ErrorFeedback.secondaryRecoveryObserverForTesting = nil
        ErrorFeedback.liveGeneralDraftSnapshotProvider = nil
        DocumentPathCommands.copyWriterForTesting = nil
        DocumentPathCommands.failurePresenterForTesting = nil
        DocumentPathCommands.failureDraftPresenterForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }


    // MARK: - F-01: Preserved displaced-file recovery across HTML, FeedbackView, FeedbackMaterialWindow, and CLI


    // MARK: - F-02: Switching saved materials preserves explicit global diagnostics opt-out


    // MARK: - F-03: Reopening an independent alternate restores its own custom diagnostics


    // MARK: - F-04: Rescan Saved Drafts recovers the missing draft that requested it while keeping local edits


    // MARK: - F-05: Keep Current Edits completes parent recovered-draft loading and preserves both disk copies


    // MARK: - F-06, F-07, F-08: PDF conflict/timeout coordination, rescue notice survival, and async non-blocking save

    @MainActor
    func testF06_F07_F08_PDFConflictTimeoutSurvivalAndNonBlockingSave() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06-08")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("doc.md")
        try "# Doc".write(to: mdURL, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coordinator.currentWebView = webView
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Doc",
            fileURL: mdURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        let exportScope = coordinator.errorRegistry.scope

        let hiddenSrc = dir.appendingPathComponent(".flux-pdf-hidden.pdf")
        let visibleSrc = dir.appendingPathComponent("out (preserved).pdf")
        try Data("hidden-pdf-bytes".utf8).write(to: hiddenSrc)
        try Data("visible-pdf-bytes".utf8).write(to: visibleSrc)

        let rescuedDest = dir.appendingPathComponent("rescued.pdf")
        var revealedVisible: [URL] = []
        MarkdownWebView.Coordinator.preservedConflictDestinationProviderForTesting = { rescuedDest }
        MarkdownWebView.Coordinator.preservedConflictRevealHandlerForTesting = { revealedVisible.append($0) }

        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "out.pdf",
            expectedFileURL: mdURL,
            exportScope: exportScope,
            frozenSettings: ["uiLanguage": "en"],
            frozenUILanguage: "en",
            attemptSequence: 1,
            coordinator: coordinator,
            preservedConflict: (url: hiddenSrc, isHidden: true)
        )
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "out2.pdf",
            expectedFileURL: mdURL,
            exportScope: exportScope,
            frozenSettings: ["uiLanguage": "en"],
            frozenUILanguage: "en",
            attemptSequence: 2,
            coordinator: coordinator,
            preservedConflict: (url: visibleSrc, isHidden: false)
        )

        let initialNotices = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(initialNotices.count, 2)
        XCTAssertTrue(initialNotices.allSatisfy { $0.noticeGroupKey?.hasPrefix("preserved-conflict-") == true })

        // Unrelated later PDF export succeeding MUST preserve both unresolved rescue notices!
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: true,
            destinationName: "other.pdf",
            expectedFileURL: mdURL,
            exportScope: exportScope,
            frozenSettings: ["uiLanguage": "en"],
            frozenUILanguage: "en",
            attemptSequence: 10,
            coordinator: coordinator
        )
        let survivingAfterSuccess = webView.subviews.compactMap { $0 as? IncidentNotice }
        XCTAssertEqual(survivingAfterSuccess.count, 2, "Unrelated PDF success must never retire unresolved preserved-copy notices")

        // F-07: Same-URL full render (new incident scope) must NOT relabel preserved-copy notices to "Export Again"!
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Doc Updated",
            fileURL: mdURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        let titlesAfterReload = Set(webView.subviews.compactMap { ($0 as? IncidentNotice)?.primaryRecoveryTitleForTesting })
        XCTAssertEqual(titlesAfterReload, Set(["Save Preserved Copy…", "Reveal Preserved Copy"]),
                       "Same-URL reload must not relabel preserved-copy notices to Export Again")

        let visibleNotice = try XCTUnwrap(survivingAfterSuccess.first { $0.primaryRecoveryTitleForTesting == "Reveal Preserved Copy" })
        visibleNotice.performRecoveryForTesting()
        XCTAssertEqual(revealedVisible.map(\.standardizedFileURL), [visibleSrc.standardizedFileURL])

        // F-08: Verify hidden rescue runs off-main (heartbeat continues), blocks overlapping clicks, and retires ONLY that exact notice on success!
        let releaseSave = DispatchSemaphore(value: 0)
        defer { releaseSave.signal() }
        let saveLock = NSLock()
        var saveCallCount = 0
        PrivateFileWriter.savePreservedConflictHookForTesting = { src, dst in
            saveLock.withLock { saveCallCount += 1 }
            _ = releaseSave.wait(timeout: .now() + 5.0)
            try FileManager.default.moveItem(at: src, to: dst)
        }
        let hiddenNotice = try XCTUnwrap(survivingAfterSuccess.first { $0.primaryRecoveryTitleForTesting == "Save Preserved Copy…" })
        var heartbeatTicks = 0
        let heartbeat = Timer.scheduledTimer(withTimeInterval: 0.015, repeats: true) { _ in
            heartbeatTicks += 1
        }
        defer { heartbeat.invalidate() }

        hiddenNotice.performRecoveryForTesting()
        hiddenNotice.performRecoveryForTesting() // overlapping click ignored
        XCTAssertTrue(waitUntil(timeout: 3.0) { saveLock.withLock { saveCallCount == 1 } })
        _ = waitUntil(timeout: 0.08) { heartbeatTicks >= 3 }
        XCTAssertGreaterThanOrEqual(heartbeatTicks, 2, "Hidden PDF rescue must not block AppKit main thread")

        releaseSave.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { hiddenNotice.superview == nil })
        XCTAssertEqual(saveLock.withLock { saveCallCount }, 1, "Overlapping rescue click must not run a duplicate save")
        XCTAssertEqual(try Data(contentsOf: rescuedDest), Data("hidden-pdf-bytes".utf8))
        XCTAssertNotNil(visibleNotice.superview, "Retiring hidden rescue notice must keep unrelated visible rescue notice intact")
    }

    @MainActor
    func testF06_PDFTimeoutDuringCommitAndBeforeMainDeliveryRetiresWaitingNotice() throws {
        // Order 1: Timeout mounts `pdf-commit-…` waiting notice during slow commit;
        // preserved conflict settles through `settleOutcome`, retiring waiting notice cleanly.
        do {
            let dir = isolation.rootDirectory.appendingPathComponent("f06-order1")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let mdURL = dir.appendingPathComponent("doc.md")
            let destPDF = dir.appendingPathComponent("out.pdf")
            try "# Doc\n".write(to: mdURL, atomically: true, encoding: .utf8)
            try Data("orig-pdf".utf8).write(to: destPDF)

            let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            let hostWin = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hostWin.isReleasedWhenClosed = false
            hostWin.contentView = webView
            openedWindows.append(hostWin)
            webView.loadHTMLString("<html><body><h1>PDF Order 1</h1></body></html>", baseURL: nil)
            XCTAssertTrue(waitUntil(timeout: 5.0) { !webView.isLoading })

            let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
            coordinator.bindForTesting(webView: webView, fileURL: mdURL, rendererReady: true)
            coordinator.pdfPrepareEvaluatorForTesting = { $0(.success(["status": "ready"])) }
            coordinator.pdfReplaceConfirmationProviderForTesting = { _, _ in true }
            coordinator.pdfPrintTimeoutForTesting = 1.5

            let enteredExchange = DispatchSemaphore(value: 0)
            let releaseExchange = DispatchSemaphore(value: 0)
            defer { releaseExchange.signal() }
            PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
                enteredExchange.signal()
                _ = releaseExchange.wait(timeout: .now() + 8.0)
                let tmp = dir.appendingPathComponent("comp-\(UUID().uuidString).tmp")
                try? Data("competing-pdf-order1".utf8).write(to: tmp)
                _ = Darwin.rename(tmp.path, target.path)
            }
            PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in EIO }
            PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }

            coordinator.exportPDF(webView: webView, to: destPDF)
            XCTAssertTrue(waitUntil(timeout: 5.0) { enteredExchange.wait(timeout: .now()) == .success },
                          "Order 1: Print operation must reach commit exchange before timeout")
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                webView.subviews.compactMap { $0 as? IncidentNotice }.contains {
                    $0.noticeGroupKey?.hasPrefix("pdf-commit-") == true
                }
            }, "Order 1: Timeout during commit must mount pdf-commit waiting notice")

            releaseExchange.signal()
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                let notices = webView.subviews.compactMap { $0 as? IncidentNotice }
                return notices.count == 1 && notices[0].noticeGroupKey?.hasPrefix("preserved-conflict-") == true
            }, "Order 1: Preserved conflict must retire pdf-commit waiting notice and show exactly one rescue notice")
            let notices1 = webView.subviews.compactMap { $0 as? IncidentNotice }
            XCTAssertEqual(notices1.count, 1)
            XCTAssertEqual(notices1[0].primaryRecoveryTitleForTesting, "Save Preserved Copy…")
            notices1[0].removeFromSuperview()
            XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty,
                          "Order 1: Dismissing conflict notice must not reveal a lingering waiting notice")
        }

        // Order 2: Timeout fires AFTER arbiter.finishCommit(false, preservedConflict) and BEFORE
        // main-queue delivery; timeout must deliver preserved-copy notice (not generic failure)
        // and late main callback must not duplicate it.
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PDFPrintOperationRunner.beforeMainDeliveryAfterFinishCommitHookForTesting = nil
        do {
            let dir = isolation.rootDirectory.appendingPathComponent("f06-order2")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let mdURL = dir.appendingPathComponent("doc2.md")
            let destPDF = dir.appendingPathComponent("out2.pdf")
            try "# Doc 2\n".write(to: mdURL, atomically: true, encoding: .utf8)
            try Data("orig-pdf-2".utf8).write(to: destPDF)

            let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            let hostWin = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hostWin.isReleasedWhenClosed = false
            hostWin.contentView = webView
            openedWindows.append(hostWin)
            webView.loadHTMLString("<html><body><h1>PDF Order 2</h1></body></html>", baseURL: nil)
            XCTAssertTrue(waitUntil(timeout: 5.0) { !webView.isLoading })

            let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
            coordinator.bindForTesting(webView: webView, fileURL: mdURL, rendererReady: true)
            coordinator.pdfPrepareEvaluatorForTesting = { $0(.success(["status": "ready"])) }
            coordinator.pdfReplaceConfirmationProviderForTesting = { _, _ in true }
            coordinator.pdfPrintTimeoutForTesting = 1.5

            let pausedBeforeMain = DispatchSemaphore(value: 0)
            let releaseMainDelivery = DispatchSemaphore(value: 0)
            defer { releaseMainDelivery.signal() }
            PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
                let tmp = dir.appendingPathComponent("comp2-\(UUID().uuidString).tmp")
                try? Data("competing-pdf-order2".utf8).write(to: tmp)
                _ = Darwin.rename(tmp.path, target.path)
            }
            PrivateFileWriter.rollbackSwapHookForTesting = { _, _ in EIO }
            PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }
            PDFPrintOperationRunner.beforeMainDeliveryAfterFinishCommitHookForTesting = {
                pausedBeforeMain.signal()
                _ = releaseMainDelivery.wait(timeout: .now() + 8.0)
            }

            coordinator.exportPDF(webView: webView, to: destPDF)
            XCTAssertTrue(waitUntil(timeout: 5.0) { pausedBeforeMain.wait(timeout: .now()) == .success },
                          "Order 2: Print commit must finish and pause before main delivery")
            // While main delivery is paused, the 1.5s timeout fires and inspects arbiter.resolveExternalInterruptWithResult()!
            XCTAssertTrue(waitUntil(timeout: 5.0) {
                let notices = webView.subviews.compactMap { $0 as? IncidentNotice }
                return notices.count == 1 && notices[0].noticeGroupKey?.hasPrefix("preserved-conflict-") == true
            }, "Order 2: Timeout firing between finishCommit and main delivery must present preserved-copy action")
            XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.first?.primaryRecoveryTitleForTesting,
                           "Save Preserved Copy…")

            releaseMainDelivery.signal()
            _ = waitUntil(timeout: 0.2) { false }
            let finalNotices = webView.subviews.compactMap { $0 as? IncidentNotice }
            XCTAssertEqual(finalNotices.count, 1, "Order 2: Late main delivery must not duplicate preserved-copy notice")
        }
    }

    // MARK: - F-09: Stalled origin canonical lookup bounds wait and opens healthy absolute target

    @MainActor
    func testF09_StalledOriginCanonicalLookupBoundsWaitAndOpensHealthyAbsoluteTarget() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f09-links")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let originURL = dir.appendingPathComponent("origin.md")
        let targetURL = dir.appendingPathComponent("target.md")
        try "# Origin\n".write(to: originURL, atomically: true, encoding: .utf8)
        try "# Target\n".write(to: targetURL, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coordinator = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coordinator.currentWebView = webView
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Origin\n",
            fileURL: originURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        coordinator.setCurrentCanonicalPathForTesting(nil)
        coordinator.linkOriginCanonicalTimeoutForTesting = 0.08

        let releaseStalledOrigin = DispatchSemaphore(value: 0)
        defer { releaseStalledOrigin.signal() }
        coordinator.canonicalPathResolverForTesting = { url in
            if url.standardizedFileURL == originURL.standardizedFileURL {
                _ = releaseStalledOrigin.wait(timeout: .now() + 5.0)
            }
            return url.standardizedFileURL.resolvingSymlinksInPath().path
        }

        var openedURLs: [URL] = []
        coordinator.documentOpenerForTesting = { url, done in
            openedURLs.append(url)
            done(nil)
        }

        coordinator.handleLinkClickForTesting(href: targetURL.absoluteString)
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            openedURLs.count == 1 && coordinator.retainedLinkClickTargetCountForTesting == 0
        }, "Healthy absolute target must open promptly and release click tracking when origin canonical lookup times out")
        XCTAssertEqual(openedURLs.first?.standardizedFileURL.resolvingSymlinksInPath(),
                       targetURL.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(coordinator.retainedLinkClickTargetCountForTesting, 0,
                       "Completed click must release click tracking cleanly")

        releaseStalledOrigin.signal()
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(openedURLs.count, 1)
    }

    // MARK: - F-10: Follow-up layout & recovery callbacks perform zero synchronous preference disk I/O


    // MARK: - F-11: Export feedback captures consistent frozen language & settings across mid-export language switches

    @MainActor
    func testF11_ExportFeedbackCapturesConsistentFrozenLanguageAndSettingsPair() throws {
        isolation.preference.uiLanguage = "en"
        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { self.isolation.preference }
        defer { ErrorFeedback.preferenceProvider = prevProvider }

        let dir = isolation.rootDirectory.appendingPathComponent("f11-lang")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("out.html")

        var capturedIncidents: [ErrorIncident] = []
        ErrorFeedback.alertPresenterForTesting = { inc, _, _, _ in
            capturedIncidents.append(inc)
        }

        let frozenSettings = isolation.preference.cachedDiagnosticSettings
        let frozenLang = isolation.preference.cachedUILanguage
        XCTAssertEqual(frozenLang, "en")

        MarkdownWebView.Coordinator.writeDetachedFrozenHTMLSnapshot(
            htmlString: "<html>hi</html>",
            to: dest,
            defaultFilename: "out.html",
            frozenScope: UUID(),
            frozenSettings: frozenSettings,
            frozenUILanguage: frozenLang,
            fileWriter: { _, _, done in
                DispatchQueue.main.async {
                    self.isolation.preference.uiLanguage = "fr"
                    done(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
                }
            }
        )

        XCTAssertTrue(waitUntil(timeout: 5.0) { capturedIncidents.count == 1 })
        XCTAssertEqual(capturedIncidents[0].environment["languagePreference"], "en")
        XCTAssertEqual(capturedIncidents[0].settings["uiLanguage"], "en")

        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "out.pdf",
            expectedFileURL: nil,
            exportScope: UUID(),
            frozenSettings: frozenSettings,
            frozenUILanguage: frozenLang,
            attemptSequence: 1,
            coordinator: nil
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { capturedIncidents.count == 2 })
        XCTAssertEqual(capturedIncidents[1].environment["languagePreference"], "en")
        XCTAssertEqual(capturedIncidents[1].settings["uiLanguage"], "en")

        let freshSettings = isolation.preference.cachedDiagnosticSettings
        let freshLang = isolation.preference.cachedUILanguage
        MarkdownWebView.Coordinator.deliverTerminalPDFOutcome(
            succeeded: false,
            destinationName: "out2.pdf",
            expectedFileURL: nil,
            exportScope: UUID(),
            frozenSettings: freshSettings,
            frozenUILanguage: freshLang,
            attemptSequence: 2,
            coordinator: nil
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) { capturedIncidents.count == 3 })
        XCTAssertEqual(capturedIncidents[2].environment["languagePreference"], "fr")
        XCTAssertEqual(capturedIncidents[2].settings["uiLanguage"], "fr")
    }

    // MARK: - F-12: Retrying a deduplicated A -> B -> A failed report save clears parent failure status


    // MARK: - F-13: Quick Look self-test freezes query failure status across async cleanup and subsequent runs

    @MainActor
    func testF13_QuickLookSelfTestFreezesQueryFailureStatusAcrossCleanupAndNextRun() throws {
        let selfTest = QuickLookSelfTest()
        selfTest.defaultsStoreForTesting = isolation.defaults
        selfTest.pollDelayForTesting = 0.01
        selfTest.cleanupTimeoutForTesting = 5.0
        selfTest.extensionInfoProviderForTesting = {
            (URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"), "1.0", "1")
        }

        let lock = NSLock()
        var currentQueryStatus: Int32 = -15
        var removeCount = 0
        var runACleanupEntered = false
        let releaseRunACleanup = DispatchSemaphore(value: 0)
        defer { releaseRunACleanup.signal() }

        selfTest.logQueryRunnerForTesting = { _ in
            let code = lock.withLock { currentQueryStatus }
            return RegistrationCommandResult(status: code, output: "")
        }
        selfTest.removeDirectoryForTesting = { url in
            let n = lock.withLock { () -> Int in
                removeCount += 1
                if removeCount == 1 { runACleanupEntered = true }
                return removeCount
            }
            if n == 1 {
                _ = releaseRunACleanup.wait(timeout: .now() + 5.0)
            }
            try? FileManager.default.removeItem(at: url)
        }

        var runAIncidents: [ErrorIncident] = []
        var runBIncidents: [ErrorIncident] = []

        // Verify `startWithResult` delivers exactly one completion per caller with frozen incident
        // codes even when Run B starts and completes before Run A's delayed cleanup finishes
        // (while `show` suppresses obsolete UI presentation after a newer run already presented, R45 F-13).
        selfTest.startWithResult { res in
            if let inc = res.capturedIncident { runAIncidents.append(inc) }
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runACleanupEntered } })

        lock.withLock { currentQueryStatus = -1 }
        selfTest.startWithResult { res in
            if let inc = res.capturedIncident { runBIncidents.append(inc) }
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { runBIncidents.count == 1 })

        releaseRunACleanup.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { runAIncidents.count == 1 })

        XCTAssertEqual(runAIncidents.count, 1)
        XCTAssertEqual(runBIncidents.count, 1)
        XCTAssertTrue(runAIncidents[0].codes.contains { $0.code == Int(ETIMEDOUT) },
                      "Run A must retain its frozen ETIMEDOUT code even after Run B ran during cleanup; got \(runAIncidents[0].codes)")
        XCTAssertTrue(runBIncidents[0].codes.contains { $0.code == Int(ENOENT) },
                      "Run B must report its own ENOENT code; got \(runBIncidents[0].codes)")

        // Part 2: When Run A's cleanup completes WHILE Run B is actively polling, Run A's
        // alert must wait until Run B finishes (no interruption while B runs), then deliver once!
        let selfTest2 = QuickLookSelfTest()
        selfTest2.defaultsStoreForTesting = isolation.defaults
        selfTest2.pollDelayForTesting = 0.01
        selfTest2.cleanupTimeoutForTesting = 5.0
        selfTest2.extensionInfoProviderForTesting = selfTest.extensionInfoProviderForTesting

        var phase2Status: Int32 = -15
        var phase2RemoveCount = 0
        var phase2RunACleanupEntered = false
        let releasePhase2Cleanup = DispatchSemaphore(value: 0)
        let holdRunBPoll = DispatchSemaphore(value: 0)
        var runBPollCount = 0
        defer {
            releasePhase2Cleanup.signal()
            holdRunBPoll.signal()
        }
        selfTest2.logQueryRunnerForTesting = { _ in
            let (code, shouldWait) = lock.withLock { () -> (Int32, Bool) in
                if phase2Status == -1 {
                    runBPollCount += 1
                    return (-1, runBPollCount == 1)
                }
                return (phase2Status, false)
            }
            if shouldWait {
                _ = holdRunBPoll.wait(timeout: .now() + 5.0)
            }
            return RegistrationCommandResult(status: code, output: "")
        }
        selfTest2.removeDirectoryForTesting = { url in
            let n = lock.withLock { () -> Int in
                phase2RemoveCount += 1
                if phase2RemoveCount == 1 { phase2RunACleanupEntered = true }
                return phase2RemoveCount
            }
            if n == 1 {
                _ = releasePhase2Cleanup.wait(timeout: .now() + 5.0)
            }
            try? FileManager.default.removeItem(at: url)
        }
        var p2A: [ErrorIncident] = []
        var p2B: [ErrorIncident] = []
        selfTest2.show { p2A.append($0) }
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { phase2RunACleanupEntered } })
        lock.withLock { phase2Status = -1 }
        selfTest2.show { p2B.append($0) }
        XCTAssertTrue(waitUntil(timeout: 5.0) { lock.withLock { runBPollCount >= 1 } && selfTest2.isRunning })

        // Release Run A's cleanup while Run B is STILL running -> Run A must NOT interrupt Run B!
        releasePhase2Cleanup.signal()
        _ = waitUntil(timeout: 0.15) { false }
        XCTAssertTrue(selfTest2.isRunning)
        XCTAssertTrue(p2A.isEmpty, "Run A alert must be deferred while Run B is actively running")

        // Finish Run B -> BOTH Run B and deferred Run A deliver once with their own frozen codes!
        holdRunBPoll.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { p2A.count == 1 && p2B.count == 1 })
        XCTAssertTrue(p2A[0].codes.contains { $0.code == Int(ETIMEDOUT) })
        XCTAssertTrue(p2B[0].codes.contains { $0.code == Int(ENOENT) })
    }

    // MARK: - F-14: Older unsaved reports button count matches exact revealed page size across 6 locales

}
