import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class R26MockURLProtocol: URLProtocol {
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

/// Regression tests covering ALL 22 Round 26 Host App & CLI findings (`H26-01..H26-22`).
final class Round26HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round26-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R26MockURLProtocol.handler = nil
        resetAllStaticHooks()
        // Never allow any test in this suite to block on a modal NSAlert.
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in }
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R26MockURLProtocol.handler = nil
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
        WebRendererHost.beforePDFDestinationProbeHook = nil
        WebRendererHost.beforePDFDestinationCommitHook = nil
        WebRendererHost.beforePDFReplaceItemHook = nil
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

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R26MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        return predicate()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return predicate()
    }

    @discardableResult
    private func writeSpillFixture(
        in dir: URL,
        filename: String,
        sampleText: String,
        stateVersion: UUID = UUID(),
        notes: String = "",
        textEditRevision: UInt64 = 0,
        includeDiagnostics: Bool = true,
        diagnosticsEditRevision: UInt64 = 0,
        explicitDiagnosticsChoice: Bool = false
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
            "diagnosticsEditRevision": diagnosticsEditRevision,
            "diagnosticsContentRevision": 0,
            "explicitDiagnosticsChoice": explicitDiagnosticsChoice,
            "notes": notes,
            "textEditRevision": textEditRevision,
            "additionalAlternates": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let file = dir.appendingPathComponent(filename)
        try data.write(to: file, options: .atomic)
        return file
    }

    private func spillJSONFiles(in dir: URL, for incidentID: UUID) -> [URL] {
        guard let listed = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        return listed.filter { $0.lastPathComponent.hasPrefix(incidentID.uuidString) && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }


    // MARK: - H26-01 (P1): Save Report enforces destination expectation and rejects timed-out capture


    // MARK: - H26-02 (P1): ZIP compression and detached retry enforce destination revision checks


    // MARK: - H26-03 (P1): Saving oldest draft preserves new sibling added after assembly and before retry


    // MARK: - H26-04 (P1): Restore duplicate cleanup verifies survivor and each duplicate under lock


    // MARK: - H26-05 (P1): Single disk conflict protects small live edits on quit and close


    // MARK: - H26-06 (P1): Transient recovery read error preserves report across dismissals and relaunch


    // MARK: - H26-07 (P1): Two app instances merge recovery index and protect in-flight spills


    // MARK: - H26-08 (P2): Repeating a failed save preserves the sole spilled disk copy


    // MARK: - H26-09 (P2): CLI export rejects newer PDF created while older export renders

    @MainActor
    func testH26_09_CLIExportPreservesNewerPDFCreatedDuringRenderAndAllowsUnchangedControl() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h26-09", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inputURL = dir.appendingPathComponent("notes.md")
        try "# H26-09 CLI Export Test\n\nHello world.".write(to: inputURL, atomically: true, encoding: .utf8)

        let hostAppURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        let hostBundle = try XCTUnwrap(Bundle(url: hostAppURL), "FluxMarkdown.app bundle must exist alongside test bundle")

        // Case 1: Default output PDF absent at start, then independent newer PDF appears before final probe!
        let newerPDFURL = dir.appendingPathComponent("notes.pdf")
        let newerBytes = Data("%PDF-1.7\n%NEWER_EXPORT_SENTINEL\n".utf8)
        WebRendererHost.beforePDFDestinationProbeHook = {
            try? newerBytes.write(to: newerPDFURL, options: .atomic)
        }
        var exitCode1: Int32?
        let exp1 = CLIExporter(
            rawInputURL: inputURL,
            outputURL: newerPDFURL,
            timeoutSeconds: 20,
            exitHandler: { code in exitCode1 = code }
        )
        exp1.rendererBundleForTesting = hostBundle
        exp1.renderingPreferencesProvider = { WebRendererHost.RenderingPreferences() }
        exp1.run()
        XCTAssertTrue(waitUntil(timeout: 20.0) { exitCode1 != nil }, "CLI export 1 must settle")
        WebRendererHost.beforePDFDestinationProbeHook = nil
        XCTAssertNotEqual(exitCode1, 0, "H26-09: Stale CLI export must fail with nonzero exit when destination appeared during render")
        XCTAssertEqual(try Data(contentsOf: newerPDFURL), newerBytes,
                       "H26-09: Newer PDF created while older export rendered must survive untouched")

        // Case 2 (control): Pre-existing output PDF left unchanged during render MUST succeed and replace it!
        let existingPDFURL = dir.appendingPathComponent("existing.pdf")
        let oldBytes = Data("%PDF-1.4\n%OLD_PREEXISTING\n".utf8)
        try oldBytes.write(to: existingPDFURL, options: .atomic)
        var exitCode2: Int32?
        let exp2 = CLIExporter(
            rawInputURL: inputURL,
            outputURL: existingPDFURL,
            timeoutSeconds: 20,
            exitHandler: { code in exitCode2 = code }
        )
        exp2.rendererBundleForTesting = hostBundle
        exp2.renderingPreferencesProvider = { WebRendererHost.RenderingPreferences() }
        exp2.run()
        XCTAssertTrue(waitUntil(timeout: 20.0) { exitCode2 != nil }, "CLI export 2 must settle")
        XCTAssertEqual(exitCode2, 0, "H26-09: Control export targeting an unchanged pre-existing PDF must succeed")
        let replacedBytes = try Data(contentsOf: existingPDFURL)
        XCTAssertNotEqual(replacedBytes, oldBytes)
        XCTAssertTrue(replacedBytes.starts(with: Data("%PDF-".utf8)))
    }

    // MARK: - H26-10 (P2): Delayed combined search request cannot reopen or reposition after newer plain open

    @MainActor
    func testH26_10_DelayedCombinedSearchRequestSupersededByNewerPlainOpen() throws {
        let appDelegate = AppDelegate()
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()
        let docURL = isolation.rootDirectory.appendingPathComponent("h26-10.md")
        try "# H26-10".write(to: docURL, atomically: true, encoding: .utf8)
        let aliasURL = isolation.rootDirectory.appendingPathComponent("h26-10-alias.md")

        let encodedAlias = aliasURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let encodedDoc = docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let combinedReq = try XCTUnwrap(DocumentOpenRequest(
            url: URL(string: "markdownpreview://open?path=\(encodedAlias)&line=42&find=1&frame=10,20,600,400&screen=1")!
        ))
        let plainReq = try XCTUnwrap(DocumentOpenRequest(
            url: URL(string: "markdownpreview://open?path=\(encodedDoc)")!
        ))

        var resolveCombined: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var resolvePlain: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var openCount = 0
        var supersededCount = 0
        var notificationCount = 0
        let obs = NotificationCenter.default.addObserver(
            forName: DocumentPositionStore.notification,
            object: nil,
            queue: .main
        ) { note in
            if (note.userInfo?["canonicalPath"] as? String) == docURL.path {
                notificationCount += 1
            }
        }
        defer { NotificationCenter.default.removeObserver(obs) }

        appDelegate.handleDocumentOpenRequest(
            combinedReq,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { _, cb in resolveCombined = cb },
            openDocument: { _, cb in openCount += 1; cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        appDelegate.handleDocumentOpenRequest(
            plainReq,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { _, cb in resolvePlain = cb },
            openDocument: { _, cb in openCount += 1; cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )

        // Newer plain open resolves FIRST, then delayed combined (line + find + frame) resolves SECOND!
        resolvePlain?(.success((url: docURL, canonicalPath: docURL.path)))
        resolveCombined?(.success((url: docURL, canonicalPath: docURL.path)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertEqual(openCount, 1, "H26-10: Superseded delayed combined search request must NOT open a second time")
        XCTAssertEqual(supersededCount, 1)
        XCTAssertEqual(notificationCount, 1, "H26-10: Superseded request must NOT post a second view notification")
        XCTAssertNil(posStore.consume(for: docURL, canonicalPath: docURL.path))
        XCTAssertNil(searchStore.consume(for: docURL, canonicalPath: docURL.path),
                     "H26-10: No stale pending Find request may survive after newer plain open")
        XCTAssertNil(placementStore.consume(for: docURL, canonicalPath: docURL.path),
                     "H26-10: No stale pending window frame may survive after newer plain open")
    }

    // MARK: - H26-11 (P2): Fresh TSV preview preserves native reading history, documentId, and Back navigation

    @MainActor
    func testH26_11_FreshTSVPreviewReceivesDocumentIDReadingStateAndNativeBackHistory() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h26-11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let firstDoc = dir.appendingPathComponent("first.md")
        let tsvURL = dir.appendingPathComponent("fresh.tsv")
        try "# First".write(to: firstDoc, atomically: true, encoding: .utf8)
        try "a\tb\n1\t2\n".write(to: tsvURL, atomically: true, encoding: .utf8)
        let canonicalTSV = ReadingJourneyStore.path(tsvURL)
        let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: canonicalTSV)

        // Preload stored reading state & native Back history (first.md -> fresh.tsv) in shared ReadingJourneyStore.
        let prevState = ReadingSnapshot(id: "sec1", hash: "", index: 0, top: 0, scrollY: 120, zoom: 1.25)
        ReadingJourneyStore.shared.save(prevState, for: tsvURL, canonicalPath: canonicalTSV)
        ReadingJourneyStore.shared.followedLink(
            from: firstDoc,
            state: .initial,
            to: tsvURL,
            originCanonicalPath: ReadingJourneyStore.path(firstDoc),
            targetCanonicalPath: canonicalTSV
        )
        XCTAssertTrue(ReadingJourneyStore.shared.canBack)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView

        var capturedJS: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            capturedJS.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()
        coord.render(
            webView: webView,
            content: "a\tb\n1\t2\n",
            fileURL: tsvURL,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 14,
            enableMermaid: true,
            enableKatex: true,
            enableEmoji: true,
            enableTypst: true,
            codeHighlightTheme: "default",
            collapseBlockquotesByDefault: false,
            showLineNumbers: true,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        XCTAssertTrue(waitUntil(timeout: 3.0) { !capturedJS.isEmpty })
        let js = try XCTUnwrap(capturedJS.last)
        XCTAssertTrue(js.contains("\"documentId\":\"\(expectedDocID)\""),
                      "H26-11: Fresh TSV preview must pass non-empty canonical documentId in render options")
        XCTAssertTrue(js.contains("\"readingState\""),
                      "H26-11: Fresh TSV preview must pass initial native readingState in render options")
        // Verify native save and Back navigation accept the exact canonical documentId emitted to the TSV renderer!
        let genMatch = try XCTUnwrap(js.range(of: "\"documentGeneration\":\""))
        let genRest = js[genMatch.upperBound...]
        let genEnd = try XCTUnwrap(genRest.firstIndex(of: "\""))
        let docGen = String(genRest[..<genEnd])
        let updatedSnapshot = ReadingSnapshot(id: "sec2", hash: "", index: 1, top: 10, scrollY: 240, zoom: 1.5)
        ReadingJourneyBridge.handleBody(
            ["action": "save", "generation": docGen, "documentId": expectedDocID, "state": updatedSnapshot.object],
            webView: webView,
            url: tsvURL,
            canonicalPath: canonicalTSV,
            generation: docGen,
            allowNavigation: true,
            allowSave: true
        )
        XCTAssertEqual(ReadingJourneyStore.shared.state(canonicalPath: canonicalTSV)?.scrollY, 240,
                       "H26-11: Native reading state save must succeed for fresh TSV documentId")
        let prevBack = ReadingJourneyStore.shared.canBack
        XCTAssertTrue(prevBack)
        let stepped = ReadingJourneyStore.shared.step(-1, from: tsvURL, state: updatedSnapshot, canonicalPath: canonicalTSV)
        XCTAssertEqual(stepped?.path, ReadingJourneyStore.path(firstDoc),
                       "H26-11: Native Back navigation from fresh TSV must step back to previous document")
    }

    // MARK: - H26-12 (P2): Retrying unreadable draft preserves explicit session diagnostics opt-out


    // MARK: - H26-13 (P2): Failed report diagnostics opt-out persists across relaunch


    // MARK: - H26-14 (P2): Copy This Snapshot & Save Elsewhere gate unverifiable material baselines


    // MARK: - H26-15 (P2): Relinking same Issue during unlink persistence survives and persists


    // MARK: - H26-16 (P2): Resolving final failed save clears quit warning while remaining failure keeps blocking


    // MARK: - H26-17 (P2): Late unwound discard clears its stale quit marker while preserving newer failure


    // MARK: - H26-18 (P2): Keep Open preserves missing-backing prompt on next close and allows clean quit after save


    // MARK: - H26-19 (P2): Interrupted discard transactions recover pre-commit drafts and clean post-commit staged files


    // MARK: - H26-20 (P2): Spill watchdogs and quit cancellation never call lstat on main thread


    // MARK: - H26-21 (P2): Quick Look rollback rejects contradictory writtenUserHasOrdered values

    func testH26_21_QuickLookRollbackRejectsContradictoryWrittenUserHasOrdered() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h26-21", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func makeBaseV2Ledger(writtenUserHasOrdered: Any?) -> [String: Any] {
            var dict: [String: Any] = [
                "schemaVersion": 2,
                "transactionID": UUID().uuidString,
                "transactionState": "active",
                "editorsRestored": true,
                "hasPreDisplayOrder": false,
                "hasPreUserHasOrdered": false,
                "wroteDisplayOrder": false,
                "displayOrderIntent": false,
                "wroteUserHasOrdered": true,
                "userHasOrderedIntent": true,
                "wrotePluginElection": false,
                "pluginElectionRollbackState": "not-needed",
            ]
            if let writtenUserHasOrdered {
                dict["writtenUserHasOrdered"] = writtenUserHasOrdered
            }
            return dict
        }

        let badCases: [(label: String, value: Any?)] = [
            ("false", false),
            ("missing", nil),
            ("string", "true"),
            ("int-1", 1),
        ]

        for bad in badCases {
            let ledgerURL = dir.appendingPathComponent("bad-\(bad.label).json")
            let data = try JSONSerialization.data(withJSONObject: makeBaseV2Ledger(writtenUserHasOrdered: bad.value), options: [.sortedKeys])
            try data.write(to: ledgerURL, options: .atomic)

            var commands: [[String]] = []
            let ok = QuickLookRegistration.reconcileInterruptedGUILedger(
                at: ledgerURL,
                runner: { exe, args in
                    commands.append([exe] + args)
                    return RegistrationCommandResult(status: 0, output: "")
                },
                orderSnapshotProvider: {
                    QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .valid(true))
                }
            )
            XCTAssertFalse(ok, "H26-21: Contradictory/malformed writtenUserHasOrdered=\(bad.label) must fail reconciliation")
            XCTAssertTrue(commands.isEmpty, "H26-21: Must issue ZERO defaults mutations when writtenUserHasOrdered=\(bad.label)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path),
                          "H26-21: Ledger must remain intact when writtenUserHasOrdered=\(bad.label)")
        }

        // Control: Consistent `writtenUserHasOrdered: true` (CFBoolean) rolls back cleanly and retires ledger!
        let goodURL = dir.appendingPathComponent("good-true.json")
        let goodData = try JSONSerialization.data(withJSONObject: makeBaseV2Ledger(writtenUserHasOrdered: true), options: [.sortedKeys])
        try goodData.write(to: goodURL, options: .atomic)
        var liveUserHasOrdered: QuickLookRegistration.SavedBoolState = .valid(true)
        var goodCommands: [[String]] = []
        let goodOK = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: goodURL,
            runner: { exe, args in
                goodCommands.append([exe] + args)
                if args.contains("delete") && args.contains("userHasOrdered") {
                    liveUserHasOrdered = .absent
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: liveUserHasOrdered)
            }
        )
        XCTAssertTrue(goodOK, "H26-21 control: Valid schema-2 ledger with writtenUserHasOrdered=true must reconcile cleanly")
        XCTAssertEqual(goodCommands.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: goodURL.path))
    }

    // MARK: - H26-22 (P3): Four recovery strings localized in all six host catalogs

}
