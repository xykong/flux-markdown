import AppKit
import Foundation
import WebKit
import XCTest

final class Round51HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var createdWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r51-host")
        DiagnosticEnvironment.persistentDomainReaderForTesting = nil
        DiagnosticEnvironment.asyncRefreshTimeoutForTesting = nil
        DiagnosticEnvironment.resetCachedDomainsForTesting()
    }

    override func tearDown() {
        DiagnosticEnvironment.persistentDomainReaderForTesting = nil
        DiagnosticEnvironment.asyncRefreshTimeoutForTesting = nil
        DiagnosticEnvironment.resetCachedDomainsForTesting()
        ErrorFeedback.alertPresenterForTesting = nil
        for win in createdWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        createdWindows.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeOffscreenWindow() -> NSWindow {
        let win = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        win.isReleasedWhenClosed = false
        createdWindows.append(win)
        return win
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    // MARK: - F-01 (P1): Main-thread startup & feedback recovery avoid synchronous persistent-domain reads

    @MainActor
    func testF01_StartupAndFeedbackRecoveryAvoidMainThreadPersistentDomainReadsAndReportUnavailableOnTimeout() throws {
        let releaseStalledDomain = DispatchSemaphore(value: 0)
        defer {
            for _ in 0..<8 { releaseStalledDomain.signal() }
        }

        let lock = NSLock()
        var calledOnMainThread = false
        var shouldStall = true

        DiagnosticEnvironment.asyncRefreshTimeoutForTesting = 0.08
        DiagnosticEnvironment.persistentDomainReaderForTesting = { _ in
            if Thread.isMainThread {
                lock.lock()
                calledOnMainThread = true
                lock.unlock()
            }
            lock.lock()
            let stall = shouldStall
            lock.unlock()
            if stall {
                _ = releaseStalledDomain.wait(timeout: .now() + 5.0)
                return nil
            }
            return ["AppleLanguages": ["de"]]
        }

        // 1. Cold startup environment snapshot + GeneralFeedbackDraftStore init & reset must complete immediately with ZERO main-thread domain reads!
        let t0 = Date()
        let fastEnv = DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: "en")
        let draft = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        draft.reset()
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 0.2, "F-01: Startup snapshot and GeneralFeedbackDraftStore init/reset must not stall main thread")
        XCTAssertEqual(fastEnv["languagePreference"], "en")

        // 2. Startup diagnostic session merges bounded async refresh timeout ("unavailable") cleanly.
        let historyURL = isolation.rootDirectory.appendingPathComponent("r51-f01-history.json")
        let history = SettingsHistoryStore(fileURL: historyURL)
        let prefsURL = isolation.rootDirectory.appendingPathComponent("r51-f01-prefs.plist")
        let shared = SharedPreferenceStore(fileURL: prefsURL, alwaysReload: false, deferInitialDiskLoad: false)
        let suite = "FluxMarkdown.R51F01.\(UUID().uuidString)"
        let localDefaults = UserDefaults(suiteName: suite)!
        defer { localDefaults.removePersistentDomain(forName: suite) }
        let pref = AppearancePreference(sharedStore: shared, localStore: localDefaults, migrateFromAppGroup: false, history: history)

        var initEnv = fastEnv
        initEnv["applicationLanguagesBeforeBootstrap"] = "unknown"
        pref.startDiagnosticSession(environment: initEnv)

        var startupRefreshEnv: [String: String]?
        DiagnosticEnvironment.refreshAsync(languagePreference: "en") { refreshed in
            startupRefreshEnv = refreshed
            pref.mergeStartupDiagnosticEnvironment([
                "applicationLanguages": refreshed["applicationLanguages"] ?? "unavailable",
                "applicationLanguagesBeforeBootstrap": refreshed["applicationLanguages"] ?? "unavailable",
                "globalLanguages": refreshed["globalLanguages"] ?? "unavailable",
            ])
        }
        XCTAssertTrue(waitUntil(timeout: 2.0) { startupRefreshEnv != nil }, "F-01: Stalled refresh must settle on deadline")
        XCTAssertEqual(startupRefreshEnv?["applicationLanguages"], "unavailable")
        XCTAssertEqual(startupRefreshEnv?["globalLanguages"], "unavailable")

        history.flush()
        let startups = history.snapshot().startups
        XCTAssertEqual(startups.last?.environment["applicationLanguages"], "unavailable")
        XCTAssertEqual(startups.last?.environment["applicationLanguagesBeforeBootstrap"], "unavailable")

        // 3. FeedbackView.refreshDraftDiagnosticsNonBlocking must return immediately on main AND
        //    record explicit "unavailable" when persistent domains time out.
        let t1 = Date()
        FeedbackView.refreshDraftDiagnosticsNonBlocking(
            draft: draft,
            preference: pref,
            quickLookSummaryProvider: { _ in "\n## Quick Look\n- ok\n" }
        )
        XCTAssertLessThan(Date().timeIntervalSince(t1), 0.2, "F-01: refreshDraftDiagnosticsNonBlocking must not block main thread")
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            draft.diagnostics.contains("- applicationLanguages: unavailable")
                && draft.diagnostics.contains("- globalLanguages: unavailable")
        }, "F-01: Diagnostics must record explicit unavailable when domain refresh misses deadline; got: \(draft.diagnostics)")

        // 4. Wait past the 0.08s deadline so the initial stalled background refreshes move to
        //    bounded stalled quarantine, then verify a healthy refresh succeeds immediately!
        RunLoop.current.run(until: Date().addingTimeInterval(0.14))
        lock.lock()
        shouldStall = false
        lock.unlock()
        var recoveredEnv: [String: String]?
        DiagnosticEnvironment.refreshAsync(languagePreference: "de") { recoveredEnv = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { recoveredEnv != nil })
        XCTAssertEqual(recoveredEnv?["applicationLanguages"], "de")

        lock.lock()
        let sawMainRead = calledOnMainThread
        lock.unlock()
        XCTAssertFalse(sawMainRead, "F-01: persistentDomain must NEVER be called synchronously on the main thread")
    }

    func testF01_StarReminderDeferredStoreDoesNotBlockMainInitAndPreservesInterveningOptOut() throws {
        let suite = "FluxMarkdown.R51Star.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let nc = NotificationCenter()
        let now = Date(timeIntervalSince1970: 1_700_700_000)

        var persisted = StarReminderState(firstSeen: now.addingTimeInterval(-10 * 86400))
        for d in [-10.0, -9.0, 0.0] { persisted.recordReading(at: now.addingTimeInterval(d * 86400)) }
        let persistedData = try JSONEncoder().encode(persisted)

        let releaseLoader = DispatchSemaphore(value: 0)
        defer { releaseLoader.signal() }
        var loaderCalledOnMain = false

        let t0 = Date()
        let store = StarReminderStore(
            defaults: defaults,
            now: now,
            notificationCenter: nc,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                if Thread.isMainThread { loaderCalledOnMain = true }
                _ = releaseLoader.wait(timeout: .now() + 5.0)
                return persistedData
            },
            initialLoadTimeoutForTesting: 2.0
        )
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.1, "F-01: Deferred StarReminderStore init must not block main thread")
        XCTAssertTrue(store.isInitialLoadPendingForTesting)
        XCTAssertFalse(store.claim(UUID(), now: now), "F-01: Must not claim invitation before persisted state hydrates")

        // User opts out before async hydration completes -> hydration must preserve opt-out!
        store.setEnabled(false)
        releaseLoader.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isInitialLoadPendingForTesting })
        XCTAssertFalse(loaderCalledOnMain, "F-01: Deferred StarReminder loader must run off the main thread")
        XCTAssertFalse(store.enabled, "F-01: Intervening opt-out must survive deferred hydration")
        XCTAssertEqual(store.state.activeDays, 3, "F-01: Persisted reading history must still hydrate cleanly")
    }

    // MARK: - F-02 (P2): WebContent termination cancels active PDF prepare and print immediately

    @MainActor
    func testF02_WebContentTerminationCancelsInFlightPDFPrepareAndPrintAndAllowsImmediateExportAgain() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("f02-pdf.md")
        try "# PDF Test\n".write(to: docURL, atomically: true, encoding: .utf8)

        let win = makeOffscreenWindow()
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# PDF Test\n",
            fileURL: docURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )

        var presentedFailures: [ErrorIncident] = []
        ErrorFeedback.alertPresenterForTesting = { incident, _, _, _ in
            presentedFailures.append(incident)
        }

        // Phase A: WebContent terminates during held `prepareExport` (20s timeout never waited on!).
        var heldPrepareCB: ((Result<Any, Error>) -> Void)?
        coord.pdfPrepareTimeoutForTesting = 20.0
        coord.pdfPrepareEvaluatorForTesting = { cb in heldPrepareCB = cb }
        let destA = isolation.rootDirectory.appendingPathComponent("f02-a.pdf")
        coord.pdfSavePanelProviderForTesting = { _, fontSize, cb in cb(destA, fontSize) }

        coord.handleExportPDF()
        XCTAssertTrue(waitUntil { heldPrepareCB != nil })
        XCTAssertTrue(coord.isExportingPDFForTesting)
        XCTAssertTrue(coord.hasActivePDFPrepareCancelForTesting)

        // Terminate WebContent WITHOUT ever settling `heldPrepareCB`!
        coord.webViewWebContentProcessDidTerminate(webView)
        XCTAssertFalse(coord.isExportingPDFForTesting, "F-02: WebContent termination must immediately clear isExportingPDF during prepare")
        XCTAssertFalse(coord.hasActivePDFPrepareCancelForTesting, "F-02: WebContent termination must clear activePDFPrepareCancel")
        XCTAssertFalse(DestinationPublicationQueue.shared.hasPendingTicketsForTesting, "F-02: Destination ticket must settle immediately on WebContent termination")
        let exportNoticesA = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .exportPDF }
        XCTAssertEqual(exportNoticesA.count, 1, "F-02: Inline PDF export notice should be presented once without blocking on a modal alert")
        XCTAssertTrue(presentedFailures.isEmpty, "F-02: Same-window WebContent termination must not block UI with a modal alert")

        // A late callback from the dead WebView must be a no-op (no duplicate failure!).
        heldPrepareCB?(.failure(NSError(domain: "WKErrorDomain", code: 1)))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .exportPDF }.count, 1)

        // Recover renderer -> immediate Export Again MUST start (NOT ignored by stuck `isExportingPDF`)!
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in cb(.success(["status": "completed"])) }
        coord.simulateRendererReadyForTesting()
        XCTAssertTrue(waitUntil { coord.isRendererReadyForTesting && coord.isDOMMountedForCurrentURLForTesting })

        // Phase B: WebContent terminates during held pre-commit `print` (60s timeout never waited on!).
        coord.pdfPrepareEvaluatorForTesting = { cb in cb(.success(["status": "ready"])) }
        var printStarted = false
        var heldPrintDone: ((Bool) -> Void)?
        coord.pdfPrintTimeoutForTesting = 60.0
        coord.pdfPrintOperationRunnerForTesting = { _, _, done in
            printStarted = true
            heldPrintDone = done
        }
        let destB = isolation.rootDirectory.appendingPathComponent("f02-b.pdf")
        coord.pdfSavePanelProviderForTesting = { _, fontSize, cb in cb(destB, fontSize) }

        coord.handleExportPDF()
        XCTAssertTrue(waitUntil(timeout: 2.0) { printStarted }, "F-02: Immediate Export Again after recovery must start")
        XCTAssertTrue(coord.isExportingPDFForTesting)
        XCTAssertTrue(coord.hasActivePDFPrintCancelForTesting)

        // Terminate WebContent during pre-commit print WITHOUT settling `heldPrintDone`!
        coord.webViewWebContentProcessDidTerminate(webView)
        XCTAssertFalse(coord.isExportingPDFForTesting, "F-02: WebContent termination must immediately clear isExportingPDF during print")
        XCTAssertFalse(coord.hasActivePDFPrintCancelForTesting, "F-02: WebContent termination must clear activePDFPrintCancel")
        XCTAssertFalse(DestinationPublicationQueue.shared.hasPendingTicketsForTesting, "F-02: Destination ticket must settle immediately during print termination")
        let exportNoticesB = webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .exportPDF }
        XCTAssertGreaterThanOrEqual(exportNoticesB.count, 1)
        XCTAssertTrue(presentedFailures.isEmpty)

        // Late print completion after termination must be ignored (settled once).
        let countBeforeLateDone = exportNoticesB.count
        heldPrintDone?(false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(webView.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.failureKind == .exportPDF }.count, countBeforeLateDone)
    }

    // MARK: - F-03 (P2): First promotion URL never constructs client or takes telemetry lock on main

    func testF03_FirstPromotionURLDoesNotInitializeClientOrBlockMainThread() throws {
        let controller = PromotionAttributionController.makeIsolatedForTesting()
        XCTAssertFalse(controller.hasInitializedClientForTesting)

        var observedCode: String?
        controller.failurePresenterForTesting = { err, _ in
            XCTFail("Unexpected promotion failure: \(err)")
        }
        controller.availabilityLookupForTesting = { cb in
            cb(.enabled(installationID: UUID().uuidString.lowercased(), disclosed: true))
        }
        controller.confirmationHookForTesting = { request, _ in
            observedCode = request.code
        }

        let validCode = String(repeating: "a", count: 64)
        let url = try XCTUnwrap(URL(string: "markdownpreview://attribution?code=\(validCode)"))
        let t0 = Date()
        XCTAssertTrue(controller.receive(url))
        XCTAssertTrue(waitUntil(timeout: 2.0) { observedCode == validCode })
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.25)
        XCTAssertFalse(
            controller.hasInitializedClientForTesting,
            "F-03: Cancelling an uninitialized promotion client on the first URL must remain side-effect-free"
        )
    }
}
