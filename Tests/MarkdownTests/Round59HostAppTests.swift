import AppKit
import Foundation
import WebKit
import XCTest

private final class Round59HostMockURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var requestCount = 0
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requestCount += 1
        let fn = Self.handler
        Self.lock.unlock()
        guard let fn else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
            return
        }
        do {
            let (resp, data) = try fn(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class Round59HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r59-host-app")
    }

    override func tearDown() {
        QuickLookRegistration.monotonicClockForTesting = nil
        LocalizationManager.appleLanguagesReaderForTesting = nil
        RecentDocumentOpenSequencer.shared.resetForTesting()
        Round59HostMockURLProtocol.lock.lock()
        Round59HostMockURLProtocol.requestCount = 0
        Round59HostMockURLProtocol.handler = nil
        Round59HostMockURLProtocol.lock.unlock()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        super.tearDown()
    }

    private func makeIsolatedDefaults(_ tag: String) throws -> UserDefaults {
        let suite = "Round59Host.\(tag).\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            throw TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable(suite)
        }
        isolatedDefaultSuites.append(suite)
        return d
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    private func writeFailedSaveIndex(
        to dir: URL,
        entries: [[String: Any]]
    ) throws {
        let payload: [String: Any] = ["version": 1, "entries": entries]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try data.write(to: dir.appendingPathComponent("failed-saves-index.json"), options: .atomic)
    }

    private func makeIndexEntryDict(
        id: UUID,
        originIncidentID: UUID,
        text: String,
        filename: String,
        generation: UInt64
    ) -> [String: Any] {
        let bytes = Data(text.utf8)
        let digest = FeedbackAttachmentClient.digest(bytes)
        return [
            "id": id.uuidString,
            "originIncidentID": originIncidentID.uuidString,
            "originNotesRevision": 1,
            "originDiagnosticsRevision": 1,
            "originDiagnosticsContentRevision": 1,
            "originSaveRequestID": 1,
            "snapshotDigestSHA256": digest,
            "snapshotByteSize": bytes.count,
            "spilledFilename": filename,
            "storageGeneration": generation,
            "metadataRevision": 1,
            "defaultFilename": "FluxMarkdown-report.md",
            "isArchivedOldestDraft": false,
            "needsMaterialReassembly": false,
            "unverifiableMaterialBaseline": false,
            "materialsDriftDetected": false,
            "materialReadFailed": false,
            "includeFailureDiagnostics": true,
            "isOverflow": false,
        ]
    }

    // MARK: - H-F01 (P1): Damaged indexed target & damaged pending marker never sweep intact sibling


    // MARK: - H-F02 (P1): Retry spill cleanup revalidates under lock and never deletes restored active file


    // MARK: - H-F03 (P1): Deferred follow-up pauses polling & registration until opt-out read settles


    // MARK: - H-F04 (P1): Large Source render builds payload off-main and passes prevContent once via structured args

    @MainActor
    func testH59_04_SourceRenderBuildsPayloadOffMainAndPassesStructuredArgumentsWithSinglePrevContent() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("h04-large.md")
        let rev1 = String(repeating: "Line A 0123456789abcdef\n", count: 8000)
        let rev2 = rev1 + "Added final line\n"
        try rev1.write(to: docURL, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coord = MarkdownWebView.Coordinator()
        coord.currentWebView = webView
        coord.isWebViewLoaded = true
        defer { coord.teardown(webView: webView) }

        var prepareThreads: [Bool] = []
        let threadLock = NSLock()
        coord.onPrepareRenderContentThreadForTesting = { isMain in
            threadLock.lock()
            prepareThreads.append(isMain)
            threadLock.unlock()
        }

        var capturedCalls: [(script: String, args: [String: Any])] = []
        coord.renderStructuredCallForTesting = { script, args, cb in
            capturedCalls.append((script, args))
            cb(.success(["status": "completed"]))
        }

        // First render (rev1) commits baseline (fileURL: nil avoids background HostFileMonitor disk-reload race).
        coord.render(
            webView: webView,
            content: rev1,
            fileURL: nil,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedCalls.count == 1 && coord.lastCommittedContentForTesting?.content == rev1 })

        // Second render (rev2) changes 1 line in Source view!
        coord.render(
            webView: webView,
            content: rev2,
            fileURL: nil,
            viewMode: .source,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 0
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { capturedCalls.count == 2 && coord.lastCommittedContentForTesting?.content == rev2 })

        let second = capturedCalls[1]
        XCTAssertLessThan(second.script.utf8.count, 1024,
                          "Structured callAsyncJavaScript template must stay tiny instead of interpolating document strings")
        XCTAssertEqual(second.args["content"] as? String, rev2)
        XCTAssertEqual(second.args["prev"] as? String, rev1)
        let opts = try XCTUnwrap(second.args["options"] as? [String: Any])
        XCTAssertNil(opts["prevContent"],
                     "Source mode must NOT duplicate prevContent inside options when passed as dedicated `prev` argument")
        threadLock.lock()
        let mains = prepareThreads
        threadLock.unlock()
        XCTAssertEqual(mains.count, 2)
        XCTAssertTrue(mains.allSatisfy { !$0 }, "prepareRenderContent must execute off MainActor")
    }

    // MARK: - H-F05 (P2): Slow notified-log read holds duplicate notification and preserves history


    // MARK: - H-F06 (P2) & H-F16 (P3): Accepted notification writes tracked in quit flush & timed-out waiters removed


    // MARK: - H-F07 (P2): Slow Star reminder read preserves persisted opt-out across reading after timeout

    @MainActor
    func testH59_07_SlowStarReminderReadTimeoutPreservesPersistedOptOutAcrossReading() throws {
        let defaults = try makeIsolatedDefaults("h07")
        var optedOut = StarReminderState(firstSeen: Date(timeIntervalSince1970: 1_700_000_000))
        optedOut.stopReason = .optedOut
        let seededData = try JSONEncoder().encode(optedOut)

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }

        let writesLock = NSLock()
        var writtenStates: [StarReminderState] = []

        let store = StarReminderStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return seededData
            },
            initialLoadTimeoutForTesting: 0.06
        )
        store.writerForTesting = { data in
            if let decoded = try? JSONDecoder().decode(StarReminderState.self, from: data) {
                writesLock.lock()
                writtenStates.append(decoded)
                writesLock.unlock()
            }
        }
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 1.0) { store.isBaselineUnknownAfterTimeoutForTesting })

        // Reading 35s AFTER watchdog timeout while baseline is still unknown MUST NOT overwrite disk!
        store.recordReading(seconds: 35, now: Date())
        XCTAssertFalse(store.claim(UUID(), now: Date()), "Invitations must remain suppressed while baseline is unknown")
        writesLock.lock()
        let writesWhileUnknown = writtenStates.count
        writesLock.unlock()
        XCTAssertEqual(writesWhileUnknown, 0, "Automatic reading while baseline is unknown must NOT persist provisional nil stopReason")

        // Release delayed loader returning `.optedOut`: must preserve `.optedOut`!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { store.isBaselineLoadedForTesting })
        XCTAssertEqual(store.state.stopReason, .optedOut)
        XCTAssertFalse(store.enabled)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.hasPendingPersistence })
        writesLock.lock()
        let finalWritten = writtenStates.last
        writesLock.unlock()
        XCTAssertEqual(finalWritten?.stopReason, .optedOut, "Persisted state after late merge MUST retain .optedOut")
    }

    // MARK: - H-F08 (P2): Late hydrated host window frame never overrides explicit search placement

    @MainActor
    func testH59_08_ExplicitSearchPlacementBlocksLateHydratedHostWindowFrame() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("h08-search.md")
        try "# Search Target\n".write(to: docURL, atomically: true, encoding: .utf8)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let defaults = try makeIsolatedDefaults("h08")
        let plistURL = rootDir.appendingPathComponent("h08-shared.plist")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: plistURL),
            localStore: defaults,
            migrateFromAppGroup: false,
            deferLocalStoreIO: false
        )
        let savedFrame = NSRect(x: 50, y: 60, width: 720, height: 540)
        prefs.hostWindowFrame = savedFrame

        let coord = WindowAccessor.Coordinator()
        coord.currentFileURL = docURL
        coord.monitor(
            window: window,
            startupPhase: .applyingDefault,
            awaitingLocalFrameHydration: true,
            preferences: prefs
        )

        // Apply an explicit search placement while awaiting local frame hydration!
        let store = DocumentWindowPlacementStore()
        let searchFrame = NSRect(x: 240, y: 180, width: 920, height: 680)
        let placement = try XCTUnwrap(SearchWindowPlacement(frame: searchFrame, displayID: 1))
        store.set(placement, for: docURL)
        let applied = WindowAccessor.applyPendingSearchPlacement(
            to: window,
            for: docURL,
            store: store,
            screensProvider: { [SearchWindowPlacement.Screen(id: 1, visibleFrame: NSRect(x: 0, y: 0, width: 1920, height: 1080))] }
        )
        XCTAssertNotNil(applied)

        // Late local-preference hydration arrives with a different savedFrame: MUST NOT override search placement!
        let appliedHydrated = coord.applyHydratedHostWindowFrameIfEligible(
            preferences: prefs,
            visibleFramesProvider: { [NSRect(x: 0, y: 0, width: 1920, height: 1080)] }
        )
        XCTAssertFalse(appliedHydrated, "Late hydrated host frame must NOT override an explicit search placement")
        XCTAssertEqual(window.frame.origin.x, searchFrame.origin.x, accuracy: 2.0)
        XCTAssertEqual(window.frame.size.width, searchFrame.size.width, accuracy: 2.0)
        coord.stopMonitoring()
    }

    // MARK: - H-F09 (P2): Monotonic CLI budget halts unverified repair mutation and cleans up self-test fixture

    @MainActor
    func testH59_09_CLIBudgetSkipsUnverifiedRepairMutationAndCleansSelfTestFixtureBeforeOuterDeadline() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let fakeApp = rootDir.appendingPathComponent("FakeFlux.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)
        let ledgerURL = rootDir.appendingPathComponent("h09-ledger.json")

        var fakeNow: TimeInterval = 100.0
        QuickLookRegistration.monotonicClockForTesting = { fakeNow }
        var invokedArgs: [[String]] = []
        let repairDeadline = fakeNow + 52.0

        let result = QuickLookRegistration.repair(
            appURL: fakeApp,
            captureEditors: { [:] },
            currentEditorProvider: { _ in nil },
            setEditorProvider: { _, _ in noErr },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .absent,
                    userHasOrdered: .absent
                )
            },
            ledgerURL: ledgerURL,
            deadlineUptime: repairDeadline,
            timedRunner: { exe, args, _ in
                invokedArgs.append([exe] + args)
                // Each early step takes 13s (52s total across 4 steps -> <3s left before pluginkit -e use!).
                fakeNow += 13.0
                if exe.hasSuffix("pluginkit") && args.contains("-m") {
                    return RegistrationCommandResult(
                        status: 0,
                        output: "    com.xykong.Markdown.QuickLook(1.0)\tPath = \(fakeExt.path)\n"
                    )
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.errors.contains("extension-enable:-15"),
                      "Repair must refuse to start `pluginkit -e use` when remaining budget cannot verify it; errors=\(result.errors)")
        XCTAssertFalse(invokedArgs.contains(where: { $0.contains("-e") && $0.contains("use") }),
                       "Must NOT invoke mutating `pluginkit -e use` when budget is nearly exhausted")

        // Self-test part: monotonic budget expires during slow log queries -> finishes & deletes fixture dir!
        let selfTestDefaults = try makeIsolatedDefaults("h09-st")
        let st = QuickLookSelfTest()
        st.defaultsStoreForTesting = selfTestDefaults
        var stNow: TimeInterval = 200.0
        st.monotonicClockForTesting = { stNow }
        st.pollDelayForTesting = 0.01
        st.extensionInfoProviderForTesting = { (fakeExt.appendingPathComponent("Contents/MacOS/MarkdownPreview"), "1.0", "1") }
        var createdFixtureDir: URL?
        st.createDirectoryForTesting = { dir in
            createdFixtureDir = dir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var queryCount = 0
        st.logQueryTimedRunnerForTesting = { _, _ in
            queryCount += 1
            stNow += 8.0
            return RegistrationCommandResult(status: 0, output: "[]")
        }

        let stDone = expectation(description: "self-test finishes cleanly under budget")
        var stResult: QuickLookSelfTest.RunResult?
        st.startWithResult(deadlineUptime: stNow + 20.0) { res in
            stResult = res
            stDone.fulfill()
        }
        wait(for: [stDone], timeout: 3.0)
        XCTAssertEqual(stResult?.outcome, .unconfirmed)
        XCTAssertLessThan(queryCount, 8, "Self-test must stop before all 8 queries when monotonic budget expires")
        let dir = try XCTUnwrap(createdFixtureDir)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !FileManager.default.fileExists(atPath: dir.path) },
                      "Self-test must clean up its temporary fixture directory before returning")
    }

    // MARK: - H-F10 (P2): Coalesced Show ZIP bounds hung reads and prevents stale error from undoing reveal


    // MARK: - H-F11 (P2): Retry Loading Saved Reports rebinds existing unmodified row to repaired sibling


    // MARK: - H-F12 (P2): Discard transaction pre-sizing batches 4000 files under 1 MiB and recovers legacy oversized tx


    // MARK: - H-F13 (P2): Superseded Open Recent never displays, closes unused doc, suppresses scene history, keeps already-open doc

    @MainActor
    func testH59_13_SupersededOpenRecentDoesNotDisplayOrOverrideHistoryAndPreservesAlreadyOpenDoc() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urlA = rootDir.appendingPathComponent("h13-A.md")
        let urlB = rootDir.appendingPathComponent("h13-B.md")
        try "# A\n".write(to: urlA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: urlB, atomically: true, encoding: .utf8)

        let defaults = try makeIsolatedDefaults("h13")
        let history = RecentDocumentHistory(defaults: defaults, deferDefaultsIO: false)
        let sequencer = RecentDocumentOpenSequencer()

        let docA = NSDocument()
        let winA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: true)
        winA.isReleasedWhenClosed = false
        let wcA = NSWindowController(window: winA)
        docA.addWindowController(wcA)
        let docB = NSDocument()
        var presented: [NSDocument] = []
        var closed: [NSDocument] = []
        var finishOpenA: ((NSDocument?, Bool, Error?) -> Void)?

        // Select A (resolves fast, document read stays pending).
        RecentDocumentCommands.openURL(
            urlA,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in finishOpenA = cb },
            presentDocument: { doc, _ in presented.append(doc) },
            closeSupersededDocument: { doc in closed.append(doc) }
        )
        XCTAssertNotNil(finishOpenA)

        // Select B and let B complete first!
        let bDone = expectation(description: "B opens and records")
        RecentDocumentCommands.openURL(
            urlB,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in cb(docB, false, nil) },
            presentDocument: { doc, _ in presented.append(doc) },
            closeSupersededDocument: { doc in closed.append(doc) },
            recordHistory: { u, r in
                history.record(u, replacing: r)
                bDone.fulfill()
            }
        )
        wait(for: [bDone], timeout: 2.0)

        // Now superseded A finishes with `alreadyOpen: false`: must NOT present, MUST close docA,
        // and MUST suppress SwiftUI scene `onAppear` from prepending A over B!
        let aSuperseded = expectation(description: "A finishes superseded")
        finishOpenA?(docA, false, nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) { closed.contains(where: { $0 === docA }) })
        aSuperseded.fulfill()
        wait(for: [aSuperseded], timeout: 1.0)

        XCTAssertEqual(presented.count, 1)
        XCTAssertTrue(presented.first === docB, "Only winning request B may present")
        XCTAssertEqual(history.urls.first?.lastPathComponent, "h13-B.md")
        XCTAssertFalse(sequencer.shouldRecordSceneAppearance(for: urlA),
                       "Superseded A's scene appearance must be suppressed so it cannot displace B")

        // Second check: if superseded request matched an ALREADY-OPEN document, do NOT close it!
        let docAlreadyOpen = NSDocument()
        var finishOpenAlready: ((NSDocument?, Bool, Error?) -> Void)?
        RecentDocumentCommands.openURL(
            urlA,
            history: history,
            sequencer: sequencer,
            resolve: { u, cb in cb(.success(u)) },
            openDocument: { _, cb in finishOpenAlready = cb },
            presentDocument: { doc, _ in presented.append(doc) },
            closeSupersededDocument: { doc in closed.append(doc) }
        )
        _ = sequencer.nextActivationSequence() // Supersede immediately.
        finishOpenAlready?(docAlreadyOpen, true, nil)
        _ = waitUntil(timeout: 0.15) { false }
        XCTAssertFalse(closed.contains(where: { $0 === docAlreadyOpen }),
                       "Superseded open must NEVER close a document that was already open")
    }

    // MARK: - H-F14 (P2): Spill locks enforce monotonic deadlines independent of wall-clock shifts


    // MARK: - H-F15 (P3): Pre-bootstrap AppleLanguages diagnostic preserves pre-write value and unknown on timeout

    func testH59_15_PreBootstrapApplicationLanguagesPreservesPreWriteValueAndUnknownOnTimeout() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let plistURL = rootDir.appendingPathComponent("h15-shared.plist")
        try (["uiLanguage": "fr"] as NSDictionary).write(to: plistURL)

        // Case 1: Persisted "de" + authoritative shared "fr" -> pre-bootstrap records "de" BEFORE bootstrap writes "fr"!
        let defaults1 = try makeIsolatedDefaults("h15-1")
        defaults1.set(["de"], forKey: "AppleLanguages")
        LocalizationManager.resetForTesting(defaults: defaults1)
        LocalizationManager.appleLanguagesReaderForTesting = { _ in ["de"] }
        let pref1 = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: plistURL),
            localStore: defaults1,
            migrateFromAppGroup: false,
            deferLocalStoreIO: false
        )
        let resolved1 = LocalizationManager.resolveColdLaunchBootstrapLanguage(preference: pref1, defaults: defaults1, timeout: 0.5)
        let preBootstrap1 = LocalizationManager.preBootstrapApplicationLanguagesDiagnosticValue(defaults: defaults1)
        LocalizationManager.bootstrap(initialPreference: resolved1, preservePersistedOverride: false)
        XCTAssertEqual(resolved1, "fr")
        XCTAssertEqual(preBootstrap1, "de", "H-F15: Pre-bootstrap diagnostic must record original 'de' before bootstrap writes 'fr'")

        // Case 2: Slow reader times out -> pre-bootstrap stays "unknown" instead of copying post-bootstrap "fr"!
        let defaults2 = try makeIsolatedDefaults("h15-2")
        LocalizationManager.resetForTesting(defaults: defaults2)
        let slowRelease = DispatchSemaphore(value: 0)
        defer { slowRelease.signal() }
        LocalizationManager.appleLanguagesReaderForTesting = { _ in
            _ = slowRelease.wait(timeout: .now() + 2.0)
            return ["de"]
        }
        let pref2 = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: plistURL),
            localStore: defaults2,
            migrateFromAppGroup: false,
            deferLocalStoreIO: false
        )
        _ = LocalizationManager.resolveColdLaunchBootstrapLanguage(preference: pref2, defaults: defaults2, timeout: 0.05)
        let preBootstrap2 = LocalizationManager.preBootstrapApplicationLanguagesDiagnosticValue(defaults: defaults2)
        XCTAssertEqual(preBootstrap2, "unknown", "H-F15: Timed-out pre-bootstrap read must record 'unknown'")
        slowRelease.signal()
    }
}
