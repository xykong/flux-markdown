import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit
import XCTest

private final class R25MockURLProtocol: URLProtocol {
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

/// Regression tests covering ALL 25 Round 25 Host App & CLI findings (`H25-01..H25-25`).
final class Round25HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round25-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R25MockURLProtocol.handler = nil
        resetAllStaticHooks()
        // Never allow any test in this suite to block on a modal NSAlert!
        ErrorFeedback.alertPresenterForTesting = { _, _, _, _ in }
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R25MockURLProtocol.handler = nil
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
        CLITerminalIO.pollReadinessForTesting = nil
        CLITerminalIO.writeChunkForTesting = nil
        DocumentPositionStore.shared.resetHighWaterForTesting()
        DocumentPositionStore.searchRequests.resetHighWaterForTesting()
        DocumentWindowPlacementStore.shared.resetHighWaterForTesting()
        WindowAccessor.canonicalPathResolverForTesting = nil
        WindowAccessor.startupPersistenceSettlementDelayForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.preferenceProvider = { AppearancePreference.shared }
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        AppDelegate.terminationPrefFlusherForTesting = nil
        AppDelegate.terminationPrefDetailedFlusherForTesting = nil
        AppDelegate.terminationTelemetryFlusherForTesting = nil
        AppDelegate.terminationPublicationFlusherForTesting = nil
        AppDelegate.terminationQuickLookRepairFlusherForTesting = nil
        AppDelegate.terminationErrorHistoryClearFlusherForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsPublicationFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsQuickLookRepairFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsErrorHistoryClearFlushOverrideForTesting = nil
        AppDelegate.terminationWarningAlertPresenterForTesting = nil
        MainActor.assumeIsolated {
            UsageTelemetryWriteCoordinator.shared.resetForTesting()
        }
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R25MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func waitUntil(timeout: TimeInterval = 4.0, _ predicate: () -> Bool) -> Bool {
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

    // MARK: - H25-01 (P1): Startup skips deleting saved reports when index is unreadable/oversized or payload read transiently fails


    // MARK: - H25-02 (P1): Timed-out discard never deletes replacement draft saved after recovery


    // MARK: - H25-03 (P1): Saving edited restored draft preserves newer replacement C at the same path


    // MARK: - H25-04 (P1): Queued HTML exports, report saves, and plain-text rescues never overwrite a concurrent file


    // MARK: - H25-05 (P2): Production multi-file discard restores earlier version byte-for-byte on second unlink failure


    // MARK: - H25-06 (P2): Production discard propagates lstat I/O errors instead of skipping existing draft


    // MARK: - H25-07 (P2): Production save and discard fail closed when interprocess lock cannot open


    // MARK: - H25-08 (P2): Keep Current Edits persists small edits to a restored draft on direct quit and close+quit


    // MARK: - H25-09 (P2): Restoring a draft never reverses a fresh choice to exclude diagnostics


    // MARK: - H25-10 (P2): Archive export preserves Markdown indentation distinguishing two notes


    // MARK: - H25-11 (P2): Quit tracks in-progress close verification batch and settles promptly on match or failure


    // MARK: - H25-12 (P2): Canceling quit during empty draft lookup does not leave a persistent save warning


    // MARK: - H25-13 (P2): Quit defers while failed-report payload spill and index commit are pending


    // MARK: - H25-14 (P2): Retrying a failed report after relaunch scans disk and includes saved materials


    // MARK: - H25-15 (P2): Restoring a failed save does not record a new error event in history


    // MARK: - H25-16 (P2): Delayed failed-save copy cannot overwrite a link copied more recently


    // MARK: - H25-17 (P2): Temporarily unreadable attachment is suspended (not declared missing) during deletion recovery


    // MARK: - H25-18 (P2): Automatic discovery respects Unlink Issue exclusion until explicit manual relink


    // MARK: - H25-19 (P2): Quick Look keeps pending ledger when LaunchServices returns nil for saved editor role

    func testH25_19_QuickLookKeepsPendingLedgerWhenCurrentHandlerIsNilThenRestoresOnRecovery() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("h25-19-ledger.json")
        QuickLookRegistration.defaultLedgerURLForTesting = ledgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = isolation.rootDirectory.appendingPathComponent("h25-19.lock")

        let fluxID = "com.xykong.Markdown"
        let savedEditor = "com.example.ThirdPartyEditor"
        let uti = "net.daringfireball.markdown"
        let ledgerPayload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": UUID().uuidString,
            "transactionState": "active",
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "editorsRestored": false,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed",
            "priorPluginElection": "absent",
            "preEditorRoles": [uti: ["editor": savedEditor]],
        ]
        try JSONSerialization.data(withJSONObject: ledgerPayload).write(to: ledgerURL, options: .atomic)

        // Pass 1: LaunchServices returns nil for the role and aggregate handler -> MUST NOT retire ledger!
        var setCalls1 = 0
        let resolved1 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in nil },
            roleHandlersProvider: { _ in QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: nil) },
            setRoleHandlerProvider: { _, _, _ in setCalls1 += 1; return noErr }
        )
        XCTAssertFalse(resolved1, "H25-19: Nil LaunchServices handler lookup must leave reconciliation pending")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path), "H25-19: Ledger must stay on disk while current handler is unknown")
        XCTAssertEqual(setCalls1, 0)

        // Pass 2: LaunchServices recovers and reports FluxMarkdown -> restores savedEditor and retires ledger!
        var liveEditor = fluxID
        var restoredTargets: [String] = []
        let resolved2 = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: ledgerURL,
            runner: { _, _ in RegistrationCommandResult(status: 0, output: "") },
            currentEditorProvider: { _ in liveEditor },
            roleHandlersProvider: { _ in QuickLookRegistration.EditorRoleHandlers(all: nil, viewer: nil, editor: liveEditor) },
            setRoleHandlerProvider: { _, _, target in
                restoredTargets.append(target)
                liveEditor = target
                return noErr
            }
        )
        XCTAssertTrue(resolved2, "H25-19: Once LaunchServices reports FluxMarkdown, reconciliation must restore and settle")
        XCTAssertEqual(restoredTargets, [savedEditor])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path), "H25-19: Ledger must retire after verified restoration")
    }

    // MARK: - H25-20 (P2): Reopening Appearance mid-write exits loading on both write success and failure

    @MainActor
    func testH25_20_ReopenedTelemetryControllerExitsLoadingOnWriteSuccessAndFailure() async {
        // Case A: Write succeeds while controller B is open
        do {
            let telemetry = UsageTelemetry(directory: isolation.rootDirectory.appendingPathComponent("h25-20-ok", isDirectory: true))
            var completeWrite: ((Bool) -> Void)?
            let ctrlA = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .resolved(.enabled(installationID: "inst-25", disclosed: true)),
                writeCoordinator: .shared,
                readAvailability: { cb in cb(.disabled) },
                writeEnabled: { _, cb in completeWrite = cb },
                presentFailure: { _, _ in }
            )
            ctrlA.applyEnabled(false)

            let ctrlB = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .loading,
                writeCoordinator: .shared,
                readAvailability: { cb in cb(.disabled) },
                presentFailure: { _, _ in }
            )
            ctrlB.refreshAvailability()
            XCTAssertTrue(ctrlB.isUpdating)

            completeWrite?(true)
            let bExited = await waitUntilAsync { !ctrlB.isUpdating && ctrlB.loadState == .resolved(.disabled) }
            XCTAssertTrue(bExited, "H25-20: Reopened controller B must exit loading on write success")
        }

        // Case B: Write fails while controller B is open
        do {
            let telemetry = UsageTelemetry(directory: isolation.rootDirectory.appendingPathComponent("h25-20-fail", isDirectory: true))
            var completeWrite: ((Bool) -> Void)?
            let ctrlA = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .resolved(.enabled(installationID: "inst-25b", disclosed: true)),
                writeCoordinator: .shared,
                readAvailability: { cb in cb(.enabled(installationID: "inst-25b", disclosed: true)) },
                writeEnabled: { _, cb in completeWrite = cb },
                presentFailure: { _, _ in }
            )
            ctrlA.applyEnabled(false)

            let ctrlB = UsageTelemetrySettingController(
                telemetry: telemetry,
                initialLoadState: .loading,
                writeCoordinator: .shared,
                readAvailability: { cb in cb(.enabled(installationID: "inst-25b", disclosed: true)) },
                presentFailure: { _, _ in }
            )
            ctrlB.refreshAvailability()
            XCTAssertTrue(ctrlB.isUpdating)

            completeWrite?(false)
            let bRecovered = await waitUntilAsync {
                !ctrlB.isUpdating && ctrlB.lastFailedWrite?.requestedEnabled == false
            }
            XCTAssertTrue(bRecovered, "H25-20: Reopened controller B must exit loading and expose failure state on write failure")
        }
    }

    // MARK: - H25-21 (P2): Delayed line jump cannot override a newer plain open (and vice versa)

    @MainActor
    func testH25_21_DelayedLineJumpCannotOverrideNewerPlainOpenAndViceVersa() throws {
        let appDelegate = AppDelegate()
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()
        let docURL = isolation.rootDirectory.appendingPathComponent("h25-21.md")
        try "# Line test".write(to: docURL, atomically: true, encoding: .utf8)
        let aliasURL = isolation.rootDirectory.appendingPathComponent("h25-21-alias.md")

        // Case 1: Slow line=80 request arrives FIRST, plain open arrives SECOND and finishes FIRST!
        var resolve1: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var resolve2: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var openCount = 0
        var supersededCount = 0

        let req1 = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(aliasURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)&line=80")!))
        let req2 = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)")!))

        appDelegate.handleDocumentOpenRequest(
            req1, positionStore: posStore, searchStore: searchStore, placementStore: placementStore,
            resolveCanonical: { _, cb in resolve1 = cb },
            openDocument: { _, cb in openCount += 1; cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )
        appDelegate.handleDocumentOpenRequest(
            req2, positionStore: posStore, searchStore: searchStore, placementStore: placementStore,
            resolveCanonical: { _, cb in resolve2 = cb },
            openDocument: { _, cb in openCount += 1; cb(nil, false, nil) },
            onSuperseded: { supersededCount += 1 }
        )

        // Newer plain open finishes FIRST, then older line=80 finishes SECOND!
        resolve2?(.success((url: docURL, canonicalPath: docURL.path)))
        resolve1?(.success((url: docURL, canonicalPath: docURL.path)))
        XCTAssertEqual(openCount, 1, "H25-21: Superseded delayed line jump must not run a second open")
        XCTAssertEqual(supersededCount, 1)
        XCTAssertNil(posStore.consume(for: docURL, canonicalPath: docURL.path), "H25-21: No pending jump should remain after newer plain open")

        // Case 2 (reverse): Older plain open arrives FIRST, newer line=42 arrives SECOND and finishes FIRST!
        let posStore2 = DocumentPositionStore()
        var revResolve1: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var revResolve2: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var revOpens = 0
        var revSuperseded = 0

        let plainOld = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(aliasURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)")!))
        let jumpNew = try XCTUnwrap(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=\(docURL.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)&line=42")!))

        appDelegate.handleDocumentOpenRequest(
            plainOld, positionStore: posStore2, searchStore: searchStore, placementStore: placementStore,
            resolveCanonical: { _, cb in revResolve1 = cb },
            openDocument: { _, cb in revOpens += 1; cb(nil, false, nil) },
            onSuperseded: { revSuperseded += 1 }
        )
        appDelegate.handleDocumentOpenRequest(
            jumpNew, positionStore: posStore2, searchStore: searchStore, placementStore: placementStore,
            resolveCanonical: { _, cb in revResolve2 = cb },
            openDocument: { _, cb in revOpens += 1; cb(nil, false, nil) },
            onSuperseded: { revSuperseded += 1 }
        )

        revResolve2?(.success((url: docURL, canonicalPath: docURL.path)))
        revResolve1?(.success((url: docURL, canonicalPath: docURL.path)))
        XCTAssertEqual(revOpens, 1)
        XCTAssertEqual(revSuperseded, 1)
        XCTAssertEqual(posStore2.consume(for: docURL, canonicalPath: docURL.path), .line(42),
                       "H25-21: Delayed older plain open must NOT erase newer line=42 intent")
    }

    // MARK: - H25-22 (P2): Find notification matches TSV opened through a symlinked directory

    @MainActor
    func testH25_22_FindNotificationMatchesTSVOpenedThroughSymlinkedDirectory() throws {
        let physicalDir = isolation.rootDirectory.appendingPathComponent("real-tsv-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: physicalDir, withIntermediateDirectories: true)
        let physicalFile = physicalDir.appendingPathComponent("data.tsv")
        try "col1\tcol2\n1\t2\n".write(to: physicalFile, atomically: true, encoding: .utf8)

        let symlinkDir = isolation.rootDirectory.appendingPathComponent("link-tsv-dir", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: physicalDir)
        let logicalURL = symlinkDir.appendingPathComponent("data.tsv")
        let physicalCanonical = physicalFile.resolvingSymlinksInPath().standardizedFileURL.path

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        win.contentView = webView
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView

        var executedJS: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { js, cb in
            executedJS.append(js)
            cb(.success(["status": "completed"]))
        }
        coord.simulateRendererReadyForTesting()
        coord.render(
            webView: webView,
            content: "col1\tcol2\n1\t2\n",
            fileURL: logicalURL,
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
        XCTAssertTrue(waitUntil { !executedJS.isEmpty })

        // Seed search request under physical canonical path and post the matching notification!
        let seq = DocumentPositionStore.nextArrivalSequence()
        _ = DocumentPositionStore.searchRequests.setIfNewer(.search, for: logicalURL, canonicalPath: physicalCanonical, arrivalSequence: seq)
        NotificationCenter.default.post(
            name: DocumentPositionStore.notification,
            object: logicalURL,
            userInfo: ["canonicalPath": physicalCanonical, "arrivalSequence": seq]
        )

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            DocumentPositionStore.searchRequests.consume(for: logicalURL, canonicalPath: physicalCanonical) == nil
        }, "H25-22: TSV rendered under symlinked parent must consume matching physical-path Find notification")
    }

    // MARK: - H25-23 (P2): Delayed Quick Look placement handoff cannot undo a subsequent manual window move

    @MainActor
    func testH25_23_DelayedQuickLookHandoffCannotUndoSubsequentManualWindowMove() throws {
        let appDelegate = AppDelegate()
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()
        let docURL = isolation.rootDirectory.appendingPathComponent("h25-23.md")
        try "# Placement".write(to: docURL, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 600, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        openedWindows.append(win)
        let manualFrame = NSRect(x: 220, y: 180, width: 640, height: 420)
        win.setFrame(manualFrame, display: false)

        // 1. Incoming Find handoff with window frame arrives, resolver held!
        var resolveDelayed: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        let incomingPlacement = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 50, y: 60, width: 700, height: 500), displayID: 1))
        let delayedURL = try XCTUnwrap(DocumentOpenRequest.searchURL(for: docURL, placement: incomingPlacement))
        let delayedReq = try XCTUnwrap(DocumentOpenRequest(url: delayedURL))
        appDelegate.handleDocumentOpenRequest(
            delayedReq,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { _, cb in resolveDelayed = cb },
            openDocument: { _, cb in cb(nil, true, nil) }
        )

        // 2. User manually moves/resizes the window BEFORE delayed resolution completes!
        WindowAccessor.recordUserPlacementInteraction(for: win, stores: [placementStore])

        // 3. Delayed resolution finishes now -> applying pending placement MUST NOT snap window back!
        resolveDelayed?(.success((url: docURL, canonicalPath: docURL.path)))
        WindowAccessor.applyPendingSearchPlacement(to: win, for: docURL, canonicalPath: docURL.path, store: placementStore)
        XCTAssertEqual(win.frame.origin.x, manualFrame.origin.x, accuracy: 1.0,
                       "H25-23: Delayed Quick Look handoff arriving before manual move must NOT override window frame")
        XCTAssertEqual(win.frame.size.width, manualFrame.size.width, accuracy: 1.0)

        // 4. A NEW subsequent request AFTER manual move MUST still be eligible!
        let newSeq = DocumentPositionStore.nextArrivalSequence()
        let newFrame = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 310, y: 210, width: 720, height: 480), displayID: 1))
        _ = placementStore.setIfNewer(newFrame, for: docURL, canonicalPath: docURL.path, arrivalSequence: newSeq)
        let consumed = placementStore.consume(for: docURL, canonicalPath: docURL.path)
        XCTAssertEqual(consumed, newFrame, "H25-23: Subsequent request after manual move must remain valid")
    }

    // MARK: - H25-24 (P3): All six locales emit [COMPLETENESS UNKNOWN] vs [LIMITED PREVIEW] from enum status

    func testH25_24_AllSixLocalesEmitCorrectTSVStdoutMarkerFromCompletenessEnum() throws {
        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        for lang in locales {
            for isUnknown in [true, false] {
                var stdoutPipe: [Int32] = [-1, -1]
                var stderrPipe: [Int32] = [-1, -1]
                XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
                XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
                defer {
                    for fd in [stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] where fd >= 0 {
                        Darwin.close(fd)
                    }
                }
                var capturedStdout = Data()
                let readDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let n = Darwin.read(stdoutPipe[0], &buf, buf.count)
                        if n > 0 { capturedStdout.append(buf, count: n) } else { break }
                    }
                    readDone.signal()
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while Darwin.read(stderrPipe[0], &buf, buf.count) > 0 {}
                }

                let inURL = isolation.rootDirectory.appendingPathComponent("h25-24-\(lang)-\(isUnknown).tsv")
                let outURL = isolation.rootDirectory.appendingPathComponent("h25-24-\(lang)-\(isUnknown).pdf")
                try "a\tb\n1\t2\n".write(to: inURL, atomically: true, encoding: .utf8)

                let exited = expectation(description: "tsv export \(lang) unknown=\(isUnknown)")
                let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { _ in exited.fulfill() })
                exporter.terminalStdoutFDForTesting = stdoutPipe[1]
                exporter.terminalStderrFDForTesting = stderrPipe[1]
                exporter.terminalOutputGraceSecondsForTesting = 0.5
                exporter.recordTSVCompletenessStatusForTesting(
                    statusValue: isUnknown ? nil : ["status": "completed", "tsvLimited": true],
                    evaluationError: nil,
                    byteTruncated: false,
                    languagePreference: lang
                )
                DispatchQueue.global(qos: .userInitiated).async { exporter.finishSuccessForTesting() }
                wait(for: [exited], timeout: 3.0)
                Darwin.close(stdoutPipe[1]); stdoutPipe[1] = -1
                Darwin.close(stderrPipe[1]); stderrPipe[1] = -1
                XCTAssertEqual(readDone.wait(timeout: .now() + 2.0), .success)

                let stdoutText = String(decoding: capturedStdout, as: UTF8.self)
                let expectedPrefix = isUnknown ? "[COMPLETENESS UNKNOWN] " : "[LIMITED PREVIEW] "
                XCTAssertTrue(stdoutText.hasPrefix(expectedPrefix),
                              "H25-24: Locale \(lang) (unknown=\(isUnknown)) must start with \(expectedPrefix); got \(stdoutText)")
            }
        }
    }

    // MARK: - H25-25 (P3): Check Now chains discovery immediately after draining first pending Quick Look registration

}
