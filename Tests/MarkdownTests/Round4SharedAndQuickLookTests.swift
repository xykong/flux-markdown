import AppKit
import WebKit
import XCTest

// MARK: - Isolated Test Doubles

private final class R4AttachmentProtocol: URLProtocol {
    static let lock = NSLock()
    static var events: [String] = []
    static var postCount = 0
    static var lookupStatus = 404
    static var lookupReceipt: FeedbackAttachmentReceipt?
    static var onLookup: (() -> Void)?

    static func reset() {
        lock.lock()
        events = []
        postCount = 0
        lookupStatus = 404
        lookupReceipt = nil
        onLookup = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self.events.append("\(method) \(path)")
        if method == "POST" { Self.postCount += 1 }
        let lStatus = Self.lookupStatus
        let receipt = Self.lookupReceipt
        let lookupHook = Self.onLookup
        Self.lock.unlock()

        if method == "GET" {
            lookupHook?()
        }

        var status = 200
        var body = Data()
        if method == "GET" {
            if let receipt, lStatus == 200 {
                body = (try? JSONEncoder().encode(receipt)) ?? Data()
            } else {
                status = lStatus
            }
        } else if method == "DELETE" {
            status = 204
        } else {
            status = 500
        }

        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class R4MockSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var events: [String] = []
    var receivedData = Data()
    var failedError: Error?
    var onResponse: ((R4MockSchemeTask) -> Void)?
    var onFail: ((R4MockSchemeTask, Error) -> Void)?
    var onFinish: ((R4MockSchemeTask) -> Void)?

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    func didReceive(_ response: URLResponse) {
        events.append("response")
        onResponse?(self)
    }

    func didReceive(_ data: Data) {
        events.append("data")
        receivedData.append(data)
    }

    func didFinish() {
        events.append("finish")
        onFinish?(self)
    }

    func didFailWithError(_ error: Error) {
        events.append("fail")
        failedError = error
        onFail?(self, error)
    }
}

private final class R4RecordingWebView: InteractiveWebView {
    var evaluatedScripts: [String] = []

    override func evaluateJavaScript(_ javaScriptString: String, completionHandler: ((Any?, Error?) -> Void)? = nil) {
        evaluatedScripts.append(javaScriptString)
        completionHandler?(nil, nil)
    }
}

final class Round4SharedAndQuickLookTests: XCTestCase {
    private var iso: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Isolate all global preference, update-diagnostics, Quick Look, and attachment providers (B9-05).
        iso = try TestEnvironmentIsolationGuard(label: "r4-s2")
    }

    override func tearDownWithError() throws {
        iso?.tearDown()
        iso = nil
        try super.tearDownWithError()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("r4-s2-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeIsolatedClient() -> FeedbackAttachmentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R4AttachmentProtocol.self]
        return FeedbackAttachmentClient(configuration: config)
    }

    private func makeStagedJob(in dir: URL, document: String = "# Hello\n") throws -> (IncidentDraft, FeedbackAttachmentJob) {
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("jobs", isDirectory: true)
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(
            document: document,
            sample: nil,
            originalURL: dir.appendingPathComponent("doc.md"),
            provenance: "test",
            displayName: "doc.md"
        )
        draft.notes = "note"
        let zip = try draft.prepareDocumentAttachment()
        let sha = try XCTUnwrap(draft.attachmentZipSHA256)
        let job = try FeedbackAttachmentJob.prepare(draft, zip: zip, expectedZipSHA256: sha)
        return (draft, job)
    }

    private func makeSnapshot(from analysis: MarkdownImageDataCollector.AnalysisResult) -> LocalSchemeHandler.AuthorizedResourcesSnapshot {
        let handler = LocalSchemeHandler()
        _ = handler.setAuthorizedResources(
            analysis.authorizedResources,
            baseDirectory: analysis.canonicalBaseDirectory,
            prefixAliases: analysis.prefixAliases
        )
        return handler.currentAuthorizedResourcesSnapshot()
    }

    // MARK: - S2-01: Cross-process Delete paused on .staged must not discard an upload claimed by Process B

    func testS2_01CrossProcessDeletePausedAtStagedDoesNotDiscardUploadingJournal() async throws {
        let dir = try makeTempDir("s2-01-staged-race")
        R4AttachmentProtocol.reset()
        defer {
            FeedbackAttachmentJob.directoryOverride = nil
            R4AttachmentProtocol.reset()
        }

        let (_, stagedJob) = try makeStagedJob(in: dir)
        let incidentID = stagedJob.incident.id
        XCTAssertEqual(stagedJob.effectiveUploadState, .staged)
        XCTAssertEqual(stagedJob.effectiveRevision, 1)

        // Two independent coordinators simulate two processes sharing the same job directory.
        let coordinatorA = FeedbackAttachmentCoordinator()
        await coordinatorA.setBeforeStagedRemoveHookForTesting {
            // While Process A is paused between reading rev 1 (.staged) and removing the folder,
            // Process B claims rev 2 as `.uploading`.
            _ = try? FeedbackAttachmentJob.updateMetadataCAS(
                incident: incidentID,
                expectedKey: stagedJob.key,
                expectedRevision: 1
            ) { current in
                current.uploadState = .uploading
                current.lastAttemptAt = Date()
                return true
            }
        }

        let outcome = try await coordinatorA.revoke(incident: incidentID, client: makeIsolatedClient())
        // Must NOT discard Process B's uploading folder as `.localDiscarded`!
        XCTAssertEqual(outcome, .pendingConfirmation, "Stale staged Delete must reconcile instead of removing an active uploading journal")

        // Process B's journal folder and key MUST remain intact so B can still save its receipt!
        let surviving = try FeedbackAttachmentJob.loadMetadata(incidentID)
        XCTAssertEqual(surviving.key, stagedJob.key)
        XCTAssertNotNil(surviving.uncertainDeletionRequestedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: surviving.zip.path))
    }

    func testS2_01Stale404DoesNotRetireNewerUploadAttempt() async throws {
        let dir = try makeTempDir("s2-01-stale-404")
        R4AttachmentProtocol.reset()
        defer {
            FeedbackAttachmentJob.directoryOverride = nil
            R4AttachmentProtocol.reset()
        }

        let (_, stagedJob) = try makeStagedJob(in: dir)
        let incidentID = stagedJob.incident.id
        let oldDate = Date(timeIntervalSinceNow: -300)
        _ = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: incidentID,
            expectedKey: stagedJob.key,
            expectedRevision: 1
        ) { current in
            current.uploadState = .uncertain
            current.lastAttemptAt = oldDate
            current.uncertainDeletionRequestedAt = oldDate
            return true
        }

        var bumpedOnce = false
        R4AttachmentProtocol.onLookup = {
            guard !bumpedOnce else { return }
            bumpedOnce = true
            _ = try? FeedbackAttachmentJob.updateMetadataCAS(
                incident: incidentID,
                expectedKey: stagedJob.key,
                expectedRevision: 2
            ) { current in
                current.uploadState = .uploading
                current.lastAttemptAt = Date()
                current.uncertainDeletionRequestedAt = nil
                return true
            }
        }

        let coordinator = FeedbackAttachmentCoordinator()
        let outcome = try await coordinator.revoke(incident: incidentID, client: makeIsolatedClient())
        XCTAssertEqual(outcome, .pendingConfirmation)
        let reloaded = try FeedbackAttachmentJob.loadMetadata(incidentID)
        XCTAssertEqual(reloaded.key, stagedJob.key)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reloaded.zip.path))
    }

    // MARK: - S2-02: Pending deletion rejects upload under lock and disables upload in live window

    @MainActor
    func testS2_02PendingDeletionRejectsUploadUnderLockAndInLiveWindow() async throws {
        let dir = try makeTempDir("s2-02-pending-del")
        R4AttachmentProtocol.reset()
        defer {
            FeedbackAttachmentJob.directoryOverride = nil
            R4AttachmentProtocol.reset()
        }

        let (_, stagedJob) = try makeStagedJob(in: dir)
        let incidentID = stagedJob.incident.id
        let sha = try XCTUnwrap(stagedJob.zipSHA256)
        _ = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: incidentID,
            expectedKey: stagedJob.key,
            expectedRevision: 1
        ) { current in
            current.uploadState = .uncertain
            current.lastAttemptAt = Date()
            return true
        }

        let restoredDraft = try FeedbackAttachmentJob.load(incidentID).draft()
        let controller = IncidentReportWindow(draft: restoredDraft)
        defer { controller.window?.close() }
        controller.attachmentClient = { self.makeIsolatedClient() }

        // 1. Trigger Delete in the live window -> first 404 persists uncertainDeletionRequestedAt (.pendingConfirmation).
        controller.clickDeleteForTesting()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if let meta = try? FeedbackAttachmentJob.loadMetadataIfPresent(incidentID),
               meta.uncertainDeletionRequestedAt != nil,
               !controller.isSubmitEnabledForTesting {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let persisted = try FeedbackAttachmentJob.loadMetadata(incidentID)
        XCTAssertNotNil(persisted.uncertainDeletionRequestedAt, "First 404 must persist pending deletion timestamp")
        XCTAssertFalse(controller.isSubmitEnabledForTesting, "Live window must keep upload Submit disabled after pending Delete")

        // 2. Clicking Continue in the same window must make ZERO POSTs.
        controller.clickSubmitForTesting()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(R4AttachmentProtocol.postCount, 0)

        // 3. Direct coordinator upload MUST also reject under the journal lock with ZERO POSTs.
        do {
            _ = try await FeedbackAttachmentCoordinator.shared.upload(
                incident: incidentID,
                expectedKey: stagedJob.key,
                expectedSHA256: sha,
                sharePublic: false,
                client: makeIsolatedClient()
            )
            XCTFail("Coordinator must reject upload while deletion is pending")
        } catch FeedbackAttachmentError.busy {
            // expected
        }
        XCTAssertEqual(R4AttachmentProtocol.postCount, 0)

        // 4. Excluding the attachment preserves Continue Without Attachment.
        controller.setIncludeDocumentForTesting(false)
        XCTAssertTrue(controller.isSubmitEnabledForTesting, "Unchecking document must re-enable Continue Without Attachment")
    }

    // MARK: - S2-03: Nonterminal metadata rewrite preserves legacy inline document; confirmed revoke tolerates unreadable document

    func testS2_03LegacyInlineDocumentSurvivesFirst404AndConfirmedRevokeIgnoresUnreadableSidecar() async throws {
        let dir = try makeTempDir("s2-03-legacy-inline")
        R4AttachmentProtocol.reset()
        defer {
            FeedbackAttachmentJob.directoryOverride = nil
            R4AttachmentProtocol.reset()
        }

        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("jobs", isDirectory: true)
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let jobDir = FeedbackAttachmentJob.root.appendingPathComponent(incident.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: jobDir, withIntermediateDirectories: true)
        let zipBytes = Data("legacy-zip-payload".utf8)
        try zipBytes.write(to: jobDir.appendingPathComponent("attachment.zip"))
        let sha = FeedbackAttachmentClient.digest(zipBytes)

        let legacyJSON: [String: Any] = [
            "incident": try JSONSerialization.jsonObject(with: JSONEncoder().encode(incident)),
            "document": "keep me",
            "displayName": "legacy.md",
            "notes": "legacy notes",
            "includeDiagnostics": false,
            "fingerprint": "fp-legacy",
            "key": String(repeating: "a", count: 64),
            "created": Date().timeIntervalSinceReferenceDate,
            "opened": false,
            "linked": false,
            "zipSHA256": sha,
            "zipSize": zipBytes.count,
            "revision": 1,
            "uploadState": "uncertain",
            "lastAttemptAt": Date().timeIntervalSinceReferenceDate,
        ]
        let metaData = try JSONSerialization.data(withJSONObject: legacyJSON)
        try metaData.write(to: jobDir.appendingPathComponent("job.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: jobDir.appendingPathComponent("document.txt").path))

        let outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: incident.id,
            client: makeIsolatedClient()
        )
        XCTAssertEqual(outcome, .pendingConfirmation)

        let reloaded = try FeedbackAttachmentJob.load(incident.id)
        XCTAssertEqual(reloaded.document, "keep me", "Nonterminal metadata rewrite must preserve legacy inline document")
        XCTAssertEqual(reloaded.draft().materialContext?.document, "keep me")

        let outside = dir.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: jobDir.appendingPathComponent("document.txt"), withDestinationURL: outside)

        let secondOutcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: incident.id,
            client: makeIsolatedClient(),
            now: { Date().addingTimeInterval(3600) }
        )
        XCTAssertEqual(secondOutcome, .absentOnServerDiscarded, "Grace-elapsed 404 retirement must succeed independent of document.txt readability without claiming confirmed server deletion")
        XCTAssertNil(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
    }

    // MARK: - S2-04: Restored window keeps diagnostics review warning & checks both Continue paths

    @MainActor
    func testS2_04RestoredWindowKeepsDiagnosticsWarningForMissingUnreadableAndEmptySidecars() throws {
        let dir = try makeTempDir("s2-04-diag-warning")
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("jobs", isDirectory: true)
        defer { FeedbackAttachmentJob.directoryOverride = nil }

        // Case 1: Missing diagnostics.txt when hasCustomDiagnosticsSidecar == true
        let (_, jobMissing) = try makeStagedJob(in: dir)
        try? FileManager.default.removeItem(at: jobMissing.diagnosticsFile)
        _ = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: jobMissing.incident.id,
            expectedKey: jobMissing.key
        ) { current in
            current.hasCustomDiagnosticsSidecar = true
            return true
        }
        let missingDraft = try FeedbackAttachmentJob.load(jobMissing.incident.id).draft()
        XCTAssertFalse(missingDraft.includeDiagnostics, "Missing edited diagnostics must default to exclusion")
        XCTAssertTrue(missingDraft.requiresDiagnosticsReview)

        ErrorFeedback.showDraft(missingDraft, bringForward: false)
        let registered = try XCTUnwrap(ErrorFeedback.windowForTesting(incidentID: missingDraft.incident.id))
        defer { registered.window?.close() }
        var openedCount = 0
        registered.openFeedback = { _ in openedCount += 1 }

        XCTAssertTrue(registered.statusTextForTesting.contains(ErrorFeedback.text("Legacy restored report: review diagnostic text before continuing.")),
                      "showDraft must not overwrite the diagnostics review warning")
        XCTAssertTrue(registered.isTechnicalHiddenForTesting)

        // Continue WITHOUT attachment must be blocked on first click and reveal the diagnostic section!
        registered.setIncludeDocumentForTesting(false)
        registered.clickSubmitForTesting()
        XCTAssertEqual(openedCount, 0, "No-attachment Continue must stop for diagnostics review first")
        XCTAssertFalse(registered.isTechnicalHiddenForTesting, "Blocked Continue must reveal the collapsed diagnostic pane")
        XCTAssertTrue(missingDraft.requiresDiagnosticsReview)

        // Explicitly toggling diagnostics clears the warning and allows Continue.
        registered.setIncludeDiagnosticsForTesting(false)
        XCTAssertFalse(missingDraft.requiresDiagnosticsReview)
        registered.clickSubmitForTesting()
        XCTAssertEqual(openedCount, 1)

        // Case 2: Unreadable diagnostics.txt (symlink)
        let (_, jobUnreadable) = try makeStagedJob(in: dir, document: "# Unreadable\n")
        try? FileManager.default.removeItem(at: jobUnreadable.diagnosticsFile)
        let decoy = dir.appendingPathComponent("decoy.txt")
        try Data("decoy".utf8).write(to: decoy)
        try FileManager.default.createSymbolicLink(at: jobUnreadable.diagnosticsFile, withDestinationURL: decoy)
        _ = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: jobUnreadable.incident.id,
            expectedKey: jobUnreadable.key
        ) { current in
            current.hasCustomDiagnosticsSidecar = true
            return true
        }
        let unreadableDraft = try FeedbackAttachmentJob.load(jobUnreadable.incident.id).draft()
        XCTAssertFalse(unreadableDraft.includeDiagnostics)
        XCTAssertTrue(unreadableDraft.requiresDiagnosticsReview)

        // Case 3: Intentionally empty diagnostics.txt ("") -> NO warning, preserves customDiagnostics == ""
        let (_, jobEmpty) = try makeStagedJob(in: dir, document: "# Empty\n")
        try Data().write(to: jobEmpty.diagnosticsFile)
        _ = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: jobEmpty.incident.id,
            expectedKey: jobEmpty.key
        ) { current in
            current.hasCustomDiagnosticsSidecar = true
            return true
        }
        let emptyDraft = try FeedbackAttachmentJob.load(jobEmpty.incident.id).draft()
        XCTAssertTrue(emptyDraft.includeDiagnostics)
        XCTAssertEqual(emptyDraft.customDiagnostics, "")
        XCTAssertFalse(emptyDraft.requiresDiagnosticsReview)
    }

    // MARK: - S2-05, S2-06, S2-22, S2-23: SharedPreferenceStore hardening

    func testS2_05TransientIOReadFailurePreservesExternalWriterAndDirtyEdits() throws {
        let dir = try makeTempDir("s2-05-io-fail")
        let plist = dir.appendingPathComponent("prefs.plist")
        let storeA = SharedPreferenceStore(fileURL: plist)
        storeA.set("v1", forKey: "keyA")
        XCTAssertTrue(storeA.synchronize())

        let storeB = SharedPreferenceStore(fileURL: plist)
        storeB.set("fromB", forKey: "keyB")
        XCTAssertTrue(storeB.synchronize())

        var injected = false
        storeA.diskDataReaderForTesting = { url in
            if !injected {
                injected = true
                throw CocoaError(.fileReadUnknown)
            }
            return try Data(contentsOf: url)
        }
        storeA.set("v2", forKey: "keyA")
        XCTAssertFalse(storeA.synchronize(), "Transient I/O read failure must abort save and return false")

        let verify1 = SharedPreferenceStore(fileURL: plist)
        XCTAssertEqual(verify1.string(forKey: "keyB"), "fromB")
        XCTAssertEqual(verify1.string(forKey: "keyA"), "v1")

        XCTAssertTrue(storeA.synchronize())
        let verify2 = SharedPreferenceStore(fileURL: plist)
        XCTAssertEqual(verify2.string(forKey: "keyA"), "v2")
        XCTAssertEqual(verify2.string(forKey: "keyB"), "fromB")
    }

    func testS2_06MigrationRechecksUnderLockAndDoesNotOverrideConcurrentWriter() throws {
        let dir = try makeTempDir("s2-06-migration-race")
        let plist = dir.appendingPathComponent("prefs.plist")
        let legacySuite = "com.fluxmarkdown.test.r4.s206.\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set("dark", forKey: "preferredAppearanceMode")

        let storeA = SharedPreferenceStore(fileURL: plist)
        let storeB = SharedPreferenceStore(fileURL: plist)
        var migratedReported: [String] = []
        var bWrote = false

        storeA.beforeMigrationLockForTesting = {
            guard !bWrote else { return }
            bWrote = true
            storeB.set("light", forKey: "preferredAppearanceMode")
            storeB.set(true, forKey: "_didMigrateFromAppGroup")
            XCTAssertTrue(storeB.synchronize())
        }

        storeA.migrateFromAppGroupIfNeeded(
            legacyDefaults: legacyDefaults,
            onMigration: { key, _ in migratedReported.append(key) }
        )

        let fresh = SharedPreferenceStore(fileURL: plist)
        XCTAssertEqual(fresh.string(forKey: "preferredAppearanceMode"), "light", "Concurrent newer preference must not be reverted by migration")
        XCTAssertTrue(migratedReported.isEmpty, "onMigration must only report keys actually committed")
    }

    func testS2_22WritableStoreRecoversWhenParentDirectoryDisappears() throws {
        let dir = try makeTempDir("s2-22-parent-gone")
        let sub = dir.appendingPathComponent("nested", isDirectory: true)
        let plist = sub.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plist)
        store.set("first", forKey: "k")
        XCTAssertTrue(store.synchronize())

        try FileManager.default.removeItem(at: sub)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sub.path))

        store.set("second", forKey: "k")
        XCTAssertTrue(store.synchronize(), "Store must recreate disappeared parent directory and retry once")

        let reader = SharedPreferenceStore(fileURL: plist)
        XCTAssertEqual(reader.string(forKey: "k"), "second")
    }

    func testS2_23ValidThenMalformedThenAbsentClearsCachedCleanKeys() throws {
        let dir = try makeTempDir("s2-23-absent-clear")
        let plist = dir.appendingPathComponent("prefs.plist")
        let writer = SharedPreferenceStore(fileURL: plist)
        writer.set("cachedValue", forKey: "theme")
        XCTAssertTrue(writer.synchronize())

        let reader = SharedPreferenceStore(fileURL: plist)
        XCTAssertEqual(reader.string(forKey: "theme"), "cachedValue")

        try Data("not a valid plist <<<".utf8).write(to: plist)
        XCTAssertEqual(reader.string(forKey: "theme"), "cachedValue")

        try FileManager.default.removeItem(at: plist)
        XCTAssertNil(reader.string(forKey: "theme"), "Deleting malformed plist must clear previously cached clean keys")
    }

    // MARK: - S2-07, S2-08, S2-09, S2-20, S2-21, S2-28: PreviewViewController lifecycle, identity, preferences & find

    @MainActor
    private func makePreviewController(
        prefs: AppearancePreference? = nil
    ) -> (PreviewViewController, R4RecordingWebView) {
        // B5-36: Inject BOTH isolated defaultAppearancePreferencesProvider AND no-op localizationBootstrapper
        // BEFORE constructing PreviewViewController so AppearancePreference.shared and UserDefaults.standard["AppleLanguages"]
        // are NEVER touched during construction!
        let prevProvider = PreviewViewController.defaultAppearancePreferencesProvider
        let prevBoot = PreviewViewController.localizationBootstrapper
        let resolvedPrefs: AppearancePreference
        if let prefs {
            resolvedPrefs = prefs
        } else {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r4-ql-pref-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let suite = "com.fluxmarkdown.test.r4.makevc.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            let isolated = AppearancePreference(
                sharedStore: SharedPreferenceStore(fileURL: dir.appendingPathComponent("prefs.plist")),
                localStore: defaults,
                migrateFromAppGroup: false,
                history: nil
            )
            isolated.applyLocalLanguage = { _ in }
            isolated.applyObservedLanguage = { _ in }
            addTeardownBlock {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: dir)
            }
            resolvedPrefs = isolated
        }
        PreviewViewController.defaultAppearancePreferencesProvider = { resolvedPrefs }
        PreviewViewController.localizationBootstrapper = { _ in }
        defer {
            PreviewViewController.defaultAppearancePreferencesProvider = prevProvider
            PreviewViewController.localizationBootstrapper = prevBoot
        }

        let controller = PreviewViewController(nibName: nil, bundle: nil)
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let webView = R4RecordingWebView(frame: controller.view.bounds, configuration: WKWebViewConfiguration())
        controller.webView = webView
        controller.view.addSubview(webView)
        controller.isWebViewLoaded = true
        return (controller, webView)
    }

    @MainActor
    func testS2_07WebContentTerminationAdvancesReadAndRenderVersions() throws {
        let (controller, webView) = makePreviewController()
        controller.currentURL = URL(fileURLWithPath: "/tmp/r4-s207.md")
        let readBefore = controller.currentFileReadVersionForTesting
        let renderBefore = controller.currentRenderVersionForTesting

        controller.webViewWebContentProcessDidTerminate(webView)

        XCTAssertGreaterThan(controller.currentFileReadVersionForTesting, readBefore, "Process loss must retire active fileReadVersion")
        XCTAssertGreaterThan(controller.currentRenderVersionForTesting, renderBefore, "Process loss must retire active renderVersion")
        XCTAssertFalse(controller.isWebViewLoaded)
    }

    @MainActor
    func testS2_08TruncationLimitNoticeStillOpensAppAfterChangedPreviewAndSourceReload() throws {
        let dir = try makeTempDir("s2-08-limit-recovery")
        let docURL = dir.appendingPathComponent("large.md")
        try Data("# Part 1\n".utf8).write(to: docURL)

        let (controller, _) = makePreviewController()
        controller.currentURL = docURL
        controller.setPreviewModeForTesting(.compact)
        controller.asyncScriptRunnerForTesting = { _, done in
            done(.success(["result": [:], "status": ["status": "completed"]]))
        }
        var openedURLs: [URL] = []
        controller.readingDocumentOpener = { url, done in
            openedURLs.append(url)
            done(true)
        }

        controller.setPendingMarkdownForTesting("# Part 1\n", truncated: true, fileSize: 3 * 1024 * 1024)
        let firstRenderDone = expectation(description: "first preview render")
        controller.triggerPreviewRenderForTesting { _ in firstRenderDone.fulfill() }
        wait(for: [firstRenderDone], timeout: 5)

        controller.setPendingMarkdownForTesting("# Part 1 edited\n", truncated: true, fileSize: 3 * 1024 * 1024)
        let secondRenderDone = expectation(description: "changed preview render")
        controller.triggerPreviewRenderForTesting { _ in secondRenderDone.fulfill() }
        wait(for: [secondRenderDone], timeout: 5)

        let limitNotice = try XCTUnwrap(controller.currentLimitNoticesForTesting().last)
        let recoverBtn = try XCTUnwrap(findButton(in: limitNotice, titled: ErrorFeedback.text("Open in FluxMarkdown")))
        recoverBtn.performClick(nil)
        XCTAssertEqual(openedURLs, [docURL], "Limit notice must still open app after scope rotation on changed preview reload")

        openedURLs.removeAll()
        controller.setPendingMarkdownForTesting("# Source edited\n", truncated: true, fileSize: 3 * 1024 * 1024)
        let sourceDone = expectation(description: "source render")
        controller.triggerSourceRenderForTesting { _ in sourceDone.fulfill() }
        wait(for: [sourceDone], timeout: 5)

        let sourceNotice = try XCTUnwrap(controller.currentLimitNoticesForTesting().last)
        let sourceRecoverBtn = try XCTUnwrap(findButton(in: sourceNotice, titled: ErrorFeedback.text("Open in FluxMarkdown")))
        sourceRecoverBtn.performClick(nil)
        XCTAssertEqual(openedURLs, [docURL], "Limit notice must still open app after source reload")
    }

    @MainActor
    func testS2_09SameFileEditSendsStableDocumentIdWithDistinctGeneration() throws {
        let dir = try makeTempDir("s2-09-doc-id")
        let docA = dir.appendingPathComponent("same.md")
        try Data("# V1\n".utf8).write(to: docA)

        let (controller, _) = makePreviewController()
        controller.currentURL = docA
        var capturedScripts: [String] = []
        controller.asyncScriptRunnerForTesting = { script, done in
            capturedScripts.append(script)
            done(.success(["result": [:], "status": ["status": "completed"]]))
        }

        controller.setPendingMarkdownForTesting("# V1\n")
        let e1 = expectation(description: "render 1")
        controller.triggerPreviewRenderForTesting { _ in e1.fulfill() }
        wait(for: [e1], timeout: 5)

        controller.setPendingMarkdownForTesting("# V2\n")
        let e2 = expectation(description: "render 2")
        controller.triggerPreviewRenderForTesting { _ in e2.fulfill() }
        wait(for: [e2], timeout: 5)

        XCTAssertEqual(capturedScripts.count, 2)
        let opts1 = try extractJSONOptions(from: capturedScripts[0])
        let opts2 = try extractJSONOptions(from: capturedScripts[1])
        let id1 = try XCTUnwrap(opts1["documentId"] as? String)
        let id2 = try XCTUnwrap(opts2["documentId"] as? String)
        let gen1 = try XCTUnwrap(opts1["documentGeneration"] as? String)
        let gen2 = try XCTUnwrap(opts2["documentGeneration"] as? String)

        XCTAssertEqual(id1, id2, "Same-file reloads must pass a stable documentId so renderer preserves selection protection")
        XCTAssertNotEqual(gen1, gen2, "Same-file content edits must still rotate feedback documentGeneration")
    }

    @MainActor
    func testS2_20QuickLookLocalThemeToggleDoesNotMaskHostPreferenceChanges() throws {
        let dir = try makeTempDir("s2-20-theme-override")
        let plist = dir.appendingPathComponent("prefs.plist")
        let hostStore = SharedPreferenceStore(fileURL: plist)
        hostStore.set("light", forKey: "preferredAppearanceMode")
        XCTAssertTrue(hostStore.synchronize())

        let qlStore = SharedPreferenceStore(fileURL: plist, alwaysReload: true)
        let suite = "com.fluxmarkdown.test.r4.s220.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let qlPrefs = AppearancePreference(sharedStore: qlStore, localStore: defaults, migrateFromAppGroup: false)
        qlPrefs.applyLocalLanguage = { _ in }

        let (controller, _) = makePreviewController(prefs: qlPrefs)
        XCTAssertEqual(controller.effectiveAppearanceModeForTesting, AppearanceMode.light)

        controller.toggleThemeForTesting()
        XCTAssertEqual(controller.effectiveAppearanceModeForTesting, AppearanceMode.dark)
        XCTAssertEqual(qlPrefs.currentMode, AppearanceMode.light, "Toolbar toggle must not mutate shared AppearancePreference")

        hostStore.set("system", forKey: "preferredAppearanceMode")
        XCTAssertTrue(hostStore.synchronize())

        let doc = dir.appendingPathComponent("next.md")
        try Data("# Next\n".utf8).write(to: doc)
        let prepared = expectation(description: "preparePreviewOfFile")
        controller.preparePreviewOfFile(at: doc) { _ in prepared.fulfill() }
        wait(for: [prepared], timeout: 5)

        // preparePreviewOfFile refreshes shared preferences asynchronously off-main (Q22-15),
        // so allow the async refresh callback to settle on the main RunLoop after file read completes.
        let deadline = Date().addingTimeInterval(2.0)
        while controller.effectiveAppearanceModeForTesting != .system && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(controller.effectiveAppearanceModeForTesting, AppearanceMode.system, "Reuse must reflect host preference update")
    }

    @MainActor
    func testS2_21QuickLookSourceModeAppliesFullPreferencesAndCompactContext() throws {
        let dir = try makeTempDir("s2-21-source-prefs")
        let plist = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plist)
        let suite = "com.fluxmarkdown.test.r4.s221.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)
        prefs.applyLocalLanguage = { _ in }
        prefs.baseFontSize = 18
        prefs.finderPaneFontSize = 13
        prefs.showLineNumbers = true

        let (controller, webView) = makePreviewController(prefs: prefs)
        controller.currentURL = dir.appendingPathComponent("code.md")
        controller.setPendingMarkdownForTesting("# Source\n")

        controller.setPreviewModeForTesting(.compact)
        let eCompact = expectation(description: "compact source render")
        controller.triggerSourceRenderForTesting { _ in eCompact.fulfill() }
        wait(for: [eCompact], timeout: 5)

        controller.setPreviewModeForTesting(.expanded)
        let eExpanded = expectation(description: "expanded source render")
        controller.triggerSourceRenderForTesting { _ in eExpanded.fulfill() }
        wait(for: [eExpanded], timeout: 5)

        let compactCall = try XCTUnwrap(webView.evaluatedScripts.first { $0.contains("renderSource(") })
        let expandedCall = try XCTUnwrap(webView.evaluatedScripts.last { $0.contains("renderSource(") })
        let compactOpts = try extractRenderSourceOptions(from: compactCall)
        let expandedOpts = try extractRenderSourceOptions(from: expandedCall)

        XCTAssertEqual(compactOpts["context"] as? String, "finder")
        XCTAssertEqual(compactOpts["fontSize"] as? Double, 13)
        XCTAssertEqual(compactOpts["showLineNumbers"] as? Bool, true)

        XCTAssertEqual(expandedOpts["context"] as? String, "quicklook")
        XCTAssertEqual(expandedOpts["fontSize"] as? Double, 18)
        XCTAssertEqual(expandedOpts["showLineNumbers"] as? Bool, true)
    }

    @MainActor
    func testS2_28EarlyUnboundFindSurvivesFirstPreparePreviewOfFile() throws {
        let dir = try makeTempDir("s2-28-early-find")
        let doc = dir.appendingPathComponent("first.md")
        try Data("# First\n".utf8).write(to: doc)

        let (controller, _) = makePreviewController()
        controller.currentURL = nil
        var opened: [URL] = []
        controller.searchDocumentOpener = { url, done in
            opened.append(url)
            done(true)
        }

        let cmdF = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "f", charactersIgnoringModifiers: "f",
            isARepeat: false, keyCode: 3
        )!
        XCTAssertTrue(controller.performKeyEquivalent(with: cmdF))
        XCTAssertTrue(opened.isEmpty)

        let prepExp = expectation(description: "prepare finishes")
        controller.preparePreviewOfFile(at: doc) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5)

        XCTAssertEqual(opened.count, 1, "Unbound early Cmd-F must survive into first preparePreviewOfFile and open search once")
        let req = try XCTUnwrap(opened.first.flatMap { DocumentOpenRequest(url: $0) })
        XCTAssertEqual(req.fileURL.standardizedFileURL, doc.standardizedFileURL)
        XCTAssertTrue(req.wantsSearch)
    }

    // MARK: - S2-10 & S2-25: LocalSchemeHandler synchronous payload release & reentrant stop safety

    func testS2_10StoppingQueuedDeliverySynchronouslyFreesDataWithinByteCap() throws {
        let dir = try makeTempDir("s2-10-byte-cap")
        let img = dir.appendingPathComponent("pic.png")
        try Data(repeating: 0x33, count: 600).write(to: img)

        let handler = LocalSchemeHandler()
        handler.limits = .init(maxImageCount: 4, maxImageBytes: 1000, maxTotalBytes: 1000)
        handler.baseDirectory = dir
        handler.allowedFileURLs = [img]

        let bytesLock = NSLock()
        var liveBytes = 0
        var peakBytes = 0
        let firstReadFinished = DispatchSemaphore(value: 0)
        let secondReadStarted = DispatchSemaphore(value: 0)
        var readIndex = 0

        handler.readResourceOverride = { _, _, _ in
            bytesLock.lock()
            readIndex += 1
            let idx = readIndex
            liveBytes += 600
            peakBytes = max(peakBytes, liveBytes)
            bytesLock.unlock()
            let ptr = UnsafeMutableRawPointer.allocate(byteCount: 600, alignment: 1)
            memset(ptr, 0x42, 600)
            let data = Data(bytesNoCopy: ptr, count: 600, deallocator: .custom { raw, size in
                raw.deallocate()
                bytesLock.lock()
                liveBytes -= size
                bytesLock.unlock()
            })
            if idx == 1 {
                firstReadFinished.signal()
            } else {
                secondReadStarted.signal()
            }
            return data
        }

        let webView = WKWebView(frame: .zero)
        let url = URL(string: "local-md://\(img.path)")!
        let task1 = R4MockSchemeTask(url: url)
        handler.webView(webView, start: task1)
        XCTAssertEqual(firstReadFinished.wait(timeout: .now() + 5), .success)
        handler.waitForResourceQueueForTesting()

        handler.webView(webView, stop: task1)

        bytesLock.lock()
        let liveAfterStop = liveBytes
        bytesLock.unlock()
        XCTAssertEqual(liveAfterStop, 0, "Stopping the last waiter must synchronously release queued payload Data")

        let task2 = R4MockSchemeTask(url: url)
        let task2Done = expectation(description: "task2 finishes")
        task2.onFinish = { _ in task2Done.fulfill() }
        handler.webView(webView, start: task2)
        XCTAssertEqual(secondReadStarted.wait(timeout: .now() + 5), .success)
        wait(for: [task2Done], timeout: 5)

        bytesLock.lock()
        let peak = peakBytes
        bytesLock.unlock()
        XCTAssertLessThanOrEqual(peak, 1000, "Retained bytes across stop+restart must never exceed 1000-byte aggregate cap")
        XCTAssertTrue(task1.events.isEmpty, "Stopped task1 must receive zero callbacks")
        XCTAssertEqual(task2.receivedData.count, 600)
    }

    func testS2_25ReentrantStopDuringResponseAndSiblingCancelBlocksFurtherCallbacks() throws {
        let dir = try makeTempDir("s2-25-reentrant-stop")
        let img = dir.appendingPathComponent("pic.png")
        try Data([1, 2, 3, 4]).write(to: img)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = dir
        handler.allowedFileURLs = [img]
        let webView = WKWebView(frame: .zero)
        let url = URL(string: "local-md://\(img.path)")!

        let selfStopTask = R4MockSchemeTask(url: url)
        let sawResponse = expectation(description: "saw response")
        selfStopTask.onResponse = { task in
            handler.webView(webView, stop: task)
            sawResponse.fulfill()
        }
        handler.webView(webView, start: selfStopTask)
        wait(for: [sawResponse], timeout: 5)

        let drained1 = expectation(description: "drain 1")
        DispatchQueue.main.async { drained1.fulfill() }
        wait(for: [drained1], timeout: 5)
        XCTAssertEqual(selfStopTask.events, ["response"], "Reentrant stop in didReceive(response) must suppress data and finish")

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        handler.readResourceOverride = { _, _, _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
            throw CocoaError(.fileReadCorruptFile)
        }
        let taskA = R4MockSchemeTask(url: url)
        let taskB = R4MockSchemeTask(url: url)
        let aFailed = expectation(description: "taskA failed")
        taskA.onFail = { _, _ in
            handler.webView(webView, stop: taskB)
            aFailed.fulfill()
        }
        handler.webView(webView, start: taskA)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        handler.webView(webView, start: taskB)
        release.signal()
        wait(for: [aFailed], timeout: 5)

        let drained2 = expectation(description: "drain 2")
        DispatchQueue.main.async { drained2.fulfill() }
        wait(for: [drained2], timeout: 5)
        XCTAssertTrue(taskB.events.isEmpty, "Sibling stopped during waiter A's failure callback must receive zero callbacks")
    }

    // MARK: - S2-11, S2-12, S2-26: HTMLExportAssembler budget preflight, exact filename lookup & tag/attr validation

    func testS2_11HTMLExportAssemblerPreflightsOversizedSrcsetBeforeReadingExcessCandidates() throws {
        let dir = try makeTempDir("s2-11-srcset-budget")
        let files = try (1...3).map { idx -> URL in
            let u = dir.appendingPathComponent("img\(idx).png")
            try Data(repeating: UInt8(idx), count: 400).write(to: u)
            return u
        }
        let doc = dir.appendingPathComponent("doc.md")
        let analysis = MarkdownImageDataCollector.analyze(
            from: doc,
            content: "<img srcset=\"img1.png 1x, img2.png 2x, img3.png 3x\">",
            includeInlinePayload: false
        )
        let snapshot = makeSnapshot(from: analysis)
        let token = "__FLUX_IMG_testtok_0__"
        let pkg = HTMLExportPackage(
            html: "<img srcset=\"\(token)\">",
            slots: [
                ExportImageSlot(
                    token: token,
                    attribute: "srcset",
                    required: true,
                    candidates: files.enumerated().map { idx, u in
                        ExportImageCandidate(url: "local-md://\(u.path)", descriptor: "\(idx + 1)x", isLocal: true, fragment: nil)
                    }
                )
            ]
        )

        var readCalls = 0
        let result = HTMLExportAssembler.assemble(
            package: pkg,
            snapshot: snapshot,
            maxTotalOutputBytes: 900,
            readResource: { resource, maxBytes, cancel in
                readCalls += 1
                return try resource.readBounded(maxBytes: maxBytes, verifyRevision: true, shouldCancel: cancel)
            }
        )
        if case .failure(.budgetExceeded) = result {
            // expected
        } else {
            XCTFail("Expected .budgetExceeded, got \(result)")
        }
        XCTAssertLessThan(readCalls, 3, "Output budget preflight must abort before reading candidates whose expansion already exceeds cap")
    }

    func testS2_12HTMLExportResolvesLiteralAmpersandEntityFilenamesWithoutSubstitution() throws {
        let dir = try makeTempDir("s2-12-amp-names")
        let literalAmpEntity = dir.appendingPathComponent("a&amp;b.png")
        let plainAmp = dir.appendingPathComponent("a&b.png")
        let bytes1 = Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x01])
        let bytes2 = Data([0x89, 0x50, 0x4E, 0x47, 0x02, 0x02])
        try bytes1.write(to: literalAmpEntity)
        try bytes2.write(to: plainAmp)

        let doc = dir.appendingPathComponent("doc.md")
        let md = "![first](a&amp;amp;b.png)\n![second](a&amp;b.png)\n"
        let analysis = MarkdownImageDataCollector.analyze(from: doc, content: md, includeInlinePayload: false)
        XCTAssertEqual(analysis.authorizedResources.count, 2)

        let snapshot = makeSnapshot(from: analysis)
        let t0 = "__FLUX_IMG_amp_0__"
        let t1 = "__FLUX_IMG_amp_1__"
        let pkg = HTMLExportPackage(
            html: "<img src=\"\(t0)\"><img src=\"\(t1)\">",
            slots: [
                ExportImageSlot(token: t0, attribute: "src", required: true, candidates: [.init(url: "local-md://\(literalAmpEntity.path)?v=4", descriptor: nil, isLocal: true, fragment: nil)]),
                ExportImageSlot(token: t1, attribute: "src", required: true, candidates: [.init(url: "local-md://\(plainAmp.path)?v=4", descriptor: nil, isLocal: true, fragment: nil)]),
            ]
        )

        let assembled = try HTMLExportAssembler.assemble(package: pkg, snapshot: snapshot).get()
        XCTAssertTrue(assembled.contains("base64,\(bytes1.base64EncodedString())"), "Slot 0 must embed literal a&amp;b.png bytes")
        XCTAssertTrue(assembled.contains("base64,\(bytes2.base64EncodedString())"), "Slot 1 must embed plain a&b.png bytes")
        XCTAssertNotEqual(bytes1.base64EncodedString(), bytes2.base64EncodedString())
    }

    func testS2_26HTMLExportRejectsQuotedProseAndWrongAttributes() throws {
        let dir = try makeTempDir("s2-26-slot-tag")
        let img = dir.appendingPathComponent("pic.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)
        let doc = dir.appendingPathComponent("doc.md")
        let analysis = MarkdownImageDataCollector.analyze(from: doc, content: "![p](pic.png)", includeInlinePayload: false)
        let snapshot = makeSnapshot(from: analysis)
        let token = "__FLUX_IMG_strict_0__"
        let slot = ExportImageSlot(
            token: token,
            attribute: "src",
            required: true,
            candidates: [.init(url: "local-md://\(img.path)", descriptor: nil, isLocal: true, fragment: nil)]
        )

        // 1. Quoted prose inside <code> must be rejected!
        if case .failure(.renderFailed) = HTMLExportAssembler.assemble(
            package: HTMLExportPackage(html: "<code>src=\"\(token)\"</code>", slots: [slot]),
            snapshot: snapshot
        ) {
            // expected
        } else {
            XCTFail("Expected .renderFailed for quoted prose token inside <code>")
        }

        // 2. Wrong element & attribute (<p title="TOKEN">) must be rejected!
        if case .failure(.renderFailed) = HTMLExportAssembler.assemble(
            package: HTMLExportPackage(html: "<p title=\"\(token)\">Hi</p>", slots: [slot]),
            snapshot: snapshot
        ) {
            // expected
        } else {
            XCTFail("Expected .renderFailed for wrong tag/attribute <p title>")
        }

        // 3. Valid <img src="TOKEN"> succeeds!
        let valid = try HTMLExportAssembler.assemble(
            package: HTMLExportPackage(html: "<img src=\"\(token)\">", slots: [slot]),
            snapshot: snapshot
        ).get()
        XCTAssertTrue(valid.contains("data:image/png;base64,"))
    }

    // MARK: - S2-13, S2-14, S2-15, S2-18, S2-19: All 19 markdown-it 14.3.3 parity fixtures + FeedbackReproduction

    func testS2_13_14_15_18_19All19CommonMarkMarkdownItParityRows() {
        let nfdE = "e\u{0301}"
        let nfcE = "\u{00E9}"
        let rows: [(name: String, input: String, expected: [String])] = [
            ("control", "> ![cat][STRASSE]\n>\n> [Straße]: <cat photo.png>", ["cat photo.png"]),
            ("list-fence", "- ```md\n  ![sample](sample.png)\n  ```\n\n![real](real.png)", ["real.png"]),
            ("quoted-inline", "> ![cat](\n>   <cat photo.png>\n> )", ["cat photo.png"]),
            ("quoted-short", "> ![red\n> cat][]\n\n[red cat]: a.png", ["a.png"]),
            ("invalid-title", "![x][id]\n\n[id]: old.png trailing junk\n\n[id]: new.png", ["new.png"]),
            ("paragraph-shadow", "![x][id]\n\nA paragraph\n[id]: old.png\n\n[id]: new.png", ["new.png"]),
            ("entity", "![x][id]\n\n[id]: a&amp;amp;b.png", ["a&amp;b.png"]),
            ("escaped-entity", "![x][id]\n\n[id]: a\\&amp;b.png", ["a&amp;b.png"]),
            ("multiline-alt", "![red\ncat](cat.png)", ["cat.png"]),
            ("escaped-backtick", "\\`![cat](cat.png)\\`", ["cat.png"]),
            ("nonbasic-entity", "![cat](caf&eacute;.png)", ["café.png"]),
            ("html-entity", "<img src=\"a&amp;b.png\">", ["a&b.png"]),
            ("nested-label", "![ab][x]\n\n> [x]:\n>   <cat(1).png>", ["cat(1).png"]),
            ("shortcut", "![x](bad path)\n\n[x]: cat.png", []),
            ("nested-list", "- item\n\n  - item\n\n    - [pic]: cat.png\n\n![x][pic]", ["cat.png"]),
            ("unicode", "![x][\(nfcE)]\n\n[\(nfdE)]: nfd.png\n[\(nfcE)]: nfc.png", ["nfc.png"]),
            ("block-code", "```\n[id]: fake.png\n```\n\n![x][id]\n\n[id]: real.png", ["real.png"]),
            ("label-punct", "![`x`][`foo`]\n\n[`foo`]: cat.png", ["cat.png"]),
            ("escaped-space", "![x](foo\\ bar.png)", []),
        ]

        for row in rows {
            let collectorPaths = MarkdownImageDataCollector.scanImagePathMatchesForTesting(in: row.input).matches.map(\.path)
            XCTAssertEqual(collectorPaths, row.expected, "Collector mismatch for case '\(row.name)'")
            let feedbackPaths = FeedbackReproduction.references(row.input)
            XCTAssertEqual(feedbackPaths, row.expected, "FeedbackReproduction mismatch for case '\(row.name)'")
        }
    }

    func testS2_15FeedbackReproductionPrepareAcceptsHtmlSrcsetAndSvgHref() throws {
        let dir = try makeTempDir("s2-15-repro-resources")
        let img1 = dir.appendingPathComponent("a&b.png")
        let img2 = dir.appendingPathComponent("hi.png")
        let img3 = dir.appendingPathComponent("svg1.png")
        let img4 = dir.appendingPathComponent("svg2.png")
        for u in [img1, img2, img3, img4] {
            try Data([0x89, 0x50, 0x4E, 0x47, 0x0D]).write(to: u)
        }
        let docURL = dir.appendingPathComponent("doc.md")
        let source = """
        ```
        [id]: fake.png
        ```
        ![multi
        alt][id]
        <img srcset="a&amp;b.png 1x, hi.png 2x">
        <svg><image href="svg1.png"/><image xlink:href="svg2.png"/></svg>

        [id]: hi.png
        """

        let pkg = try FeedbackReproduction.prepare(
            source: source,
            mode: "document",
            diagnostics: "",
            incident: UUID(),
            originalURL: docURL,
            resources: [img1, img2, img3, img4],
            provenance: "test"
        )
        let resourceNames = Set(pkg.entries.map(\.name))
        XCTAssertTrue(resourceNames.contains("a&b.png"))
        XCTAssertTrue(resourceNames.contains("hi.png"))
        XCTAssertTrue(resourceNames.contains("svg1.png"))
        XCTAssertTrue(resourceNames.contains("svg2.png"))
    }

    // MARK: - S2-16: Fixed-width UTF-16LE/BE & UTF-32LE/BE Follow tail respects code-fence boundaries

    func testS2_16FixedWidthUTFFollowTailRespectsCodeFenceBoundaries() throws {
        let dir = try makeTempDir("s2-16-fixed-utf-tail")
        let prefix = "intro\n\n```swift\n"
        let tailPart = "let a = 1\n```\n\n# Next\n"
        let full = prefix + tailPart

        let cases: [(name: String, encoding: String.Encoding, bom: [UInt8])] = [
            ("utf8", .utf8, []),
            ("utf16le", .utf16LittleEndian, [0xFF, 0xFE]),
            ("utf16be", .utf16BigEndian, [0xFE, 0xFF]),
            ("utf32le", .utf32LittleEndian, [0xFF, 0xFE, 0x00, 0x00]),
            ("utf32be", .utf32BigEndian, [0x00, 0x00, 0xFE, 0xFF]),
        ]

        for c in cases {
            let file = dir.appendingPathComponent("\(c.name).md")
            var data = Data(c.bom)
            data.append(try XCTUnwrap(full.data(using: c.encoding)))
            try data.write(to: file)
            let windowBytes = try XCTUnwrap(tailPart.data(using: c.encoding)).count

            let snapshot = try PreviewFileReader.readTail(file, window: windowBytes)
            XCTAssertEqual(snapshot.content, "# Next\n", "Encoding \(c.name) must advance past closing fence so heading isn't turned into code")
            XCTAssertEqual(snapshot.startLine, 6, "Encoding \(c.name) must match UTF-8 startLine == 6")
        }
    }

    // MARK: - S2-24: ReadingJourneyStore concurrent saves serialize persistence & history

    func testS2_24ReadingJourneyConcurrentSavesSerializePersistenceAndHistory() throws {
        let suite = "com.fluxmarkdown.test.r4.s224.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ReadingJourneyStore(defaults: defaults)
        let docA = URL(fileURLWithPath: "/tmp/r4-journey-a.md")
        let docB = URL(fileURLWithPath: "/tmp/r4-journey-b.md")

        let aPaused = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        let bAttemptingLock = DispatchSemaphore(value: 0)
        var hookCount = 0
        var acquireCount = 0
        var aInsideLock = false
        var overlapDetected = false
        var aWaitResult: DispatchTimeoutResult = .timedOut
        let hookLock = NSLock()

        store.beforeLockAcquireForTesting = {
            hookLock.lock()
            acquireCount += 1
            let n = acquireCount
            hookLock.unlock()
            if n == 2 {
                bAttemptingLock.signal()
            }
        }
        store.beforePersistForTesting = {
            hookLock.lock()
            hookCount += 1
            let n = hookCount
            if n == 1 {
                aInsideLock = true
            } else if aInsideLock {
                overlapDetected = true
            }
            hookLock.unlock()
            if n == 1 {
                aPaused.signal()
                aWaitResult = releaseA.wait(timeout: .now() + 5)
                hookLock.lock()
                aInsideLock = false
                hookLock.unlock()
            }
        }

        let doneA = expectation(description: "save A")
        let doneB = expectation(description: "save B")
        DispatchQueue.global(qos: .userInitiated).async {
            store.save(ReadingSnapshot(id: "h1", hash: "abc", index: 1, top: 10, scrollY: 120, zoom: 1.0), for: docA)
            doneA.fulfill()
        }
        XCTAssertEqual(aPaused.wait(timeout: .now() + 5), .success)

        DispatchQueue.global(qos: .userInitiated).async {
            store.save(ReadingSnapshot(id: "h2", hash: "def", index: 2, top: 20, scrollY: 240, zoom: 1.0), for: docB)
            doneB.fulfill()
        }
        // B12-52: Wait until B explicitly reaches recordsLock.lock(), observe A still inside, then release A!
        XCTAssertEqual(bAttemptingLock.wait(timeout: .now() + 5), .success)
        hookLock.lock()
        let aOccupiedAtBAttempt = aInsideLock
        let overlappedNow = overlapDetected
        hookLock.unlock()
        XCTAssertTrue(aOccupiedAtBAttempt, "Writer A must still occupy recordsLock when Writer B attempts acquisition")
        XCTAssertFalse(overlappedNow, "Writer B must not enter critical section while Writer A holds recordsLock")
        releaseA.signal()
        wait(for: [doneA, doneB], timeout: 5)
        XCTAssertEqual(aWaitResult, .success, "Writer A release barrier wait must succeed without timing out")
        XCTAssertFalse(overlapDetected)

        let reloaded = ReadingJourneyStore(defaults: defaults)
        XCTAssertEqual(reloaded.state(for: docA)?.scrollY, 120)
        XCTAssertEqual(reloaded.state(for: docB)?.scrollY, 240)
    }

    // MARK: - S2-27: DiagramExportBridge stale XPC open and stale non-cancellation raster failure reply "cancelled"

    func testS2_27DiagramExportBridgeStaleOpenAndRasterFailureReplyCancelled() throws {
        let service = DiagramExportService()
        let bridge = DiagramExportBridge(service: service)
        let webView = WKWebView(frame: .zero)
        var replies: [(id: String, gen: String, status: String)] = []
        bridge.replyObserver = { id, gen, status in
            replies.append((id, gen, status))
        }

        var currentGen = "gen-A"
        var capturedOpenDone: ((Bool) -> Void)?
        bridge.openForReading = { _, done in capturedOpenDone = done }
        let saveReq = try XCTUnwrap(DiagramExportRequest.decode([
            "id": "1", "generation": "gen-A", "action": "png", "svg": "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"100\"></svg>"
        ], generation: "gen-A"))
        bridge.handleRequest(saveReq, webView: webView, generation: "gen-A", fileURL: URL(fileURLWithPath: "/tmp/a.md"), quickLook: true, isCurrent: { currentGen == "gen-A" }, reload: {})
        currentGen = "gen-B"
        capturedOpenDone?(true)
        XCTAssertEqual(replies.last?.status, "cancelled", "Stale XPC open completion must emit 'cancelled'")

        replies.removeAll()
        currentGen = "gen-C"
        var capturedRasterDone: ((Result<Data, Error>) -> Void)?
        service.rasterizeOverride = { _, done in
            capturedRasterDone = done
            return nil
        }
        let copyReq = try XCTUnwrap(DiagramExportRequest.decode([
            "id": "1", "generation": "gen-C", "action": "copy", "svg": "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"100\"></svg>"
        ], generation: "gen-C"))
        bridge.handleRequest(copyReq, webView: webView, generation: "gen-C", fileURL: URL(fileURLWithPath: "/tmp/a.md"), quickLook: false, isCurrent: { currentGen == "gen-C" }, reload: {})
        let rasterDeadline = Date().addingTimeInterval(3.0)
        while capturedRasterDone == nil && Date() < rasterDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertNotNil(capturedRasterDone, "Off-main SVG validation must dispatch rasterization")
        currentGen = "gen-D"
        capturedRasterDone?(.failure(NSError(domain: "DiagramExport", code: 2, userInfo: nil)))
        XCTAssertEqual(replies.last?.status, "cancelled", "Stale non-cancellation raster failure must emit 'cancelled'")
    }

    // MARK: - S2-29: markOpened with expectedKey does not hide replacement draft

    func testS2_29MarkOpenedWithExpectedKeyDoesNotHideReplacementDraft() async throws {
        let dir = try makeTempDir("s2-29-mark-opened")
        FeedbackAttachmentJob.directoryOverride = dir.appendingPathComponent("jobs", isDirectory: true)
        defer { FeedbackAttachmentJob.directoryOverride = nil }

        let (draftA, jobA) = try makeStagedJob(in: dir, document: "# Draft A\n")
        let incidentID = jobA.incident.id
        XCTAssertEqual(jobA.draft().preparedAttachmentJobKey, jobA.key)

        try FileManager.default.removeItem(at: jobA.folder)
        let draftB = IncidentDraft(draftA.incident)
        draftB.materialContext = FeedbackMaterialContext(document: "# Draft B\n", sample: nil, originalURL: nil, provenance: "test", displayName: "b.md")
        let zipB = try draftB.prepareDocumentAttachment()
        let jobB = try FeedbackAttachmentJob.prepare(draftB, zip: zipB, expectedZipSHA256: try XCTUnwrap(draftB.attachmentZipSHA256))
        XCTAssertNotEqual(jobA.key, jobB.key)

        await FeedbackAttachmentCoordinator.shared.markOpened(incident: incidentID, expectedKey: jobA.key)
        let reloadedB = try FeedbackAttachmentJob.loadMetadata(incidentID)
        XCTAssertFalse(reloadedB.opened, "Delayed markOpened for replaced key A must leave replacement job B unopened")
    }

    // MARK: - S2-30: UsageTelemetrySession Turn Off failure + successful retry removes banner & persists Off

    @MainActor
    func testS2_30UsageTelemetryTurnOffFailureThenRetryRemovesBannerAndPersistsOff() throws {
        R4AttachmentProtocol.reset()
        let dir = try makeTempDir("s2-30-banner-retry")
        let telemetryDir = dir.appendingPathComponent("telemetry", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        // Intercept ALL telemetry requests so default XCTest never sends test views to t.xykong.cc (B9-04).
        config.protocolClasses = [R4AttachmentProtocol.self]
        let telemetry = UsageTelemetry(directory: telemetryDir, configuration: config)
        defer {
            telemetry.drainQueueForTesting()
            R4AttachmentProtocol.reset()
        }
        XCTAssertTrue(telemetry.setEnabled(true))

        let session = UsageTelemetrySession(source: "quicklook", telemetry: telemetry)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let doc = dir.appendingPathComponent("doc.md")
        session.attach(container, document: doc)
        session.setHostVisible(true)
        session.rendered()
        defer { session.stop() }

        let turnOffButton = try XCTUnwrap(findButton(in: container, titled: ErrorFeedback.text("Turn Off Usage Statistics")))
        let bannerView = try XCTUnwrap(turnOffButton.superview?.superview)
        XCTAssertTrue(bannerView.superview === container, "Disclosure banner should be mounted in container initially")

        let lockFile = telemetryDir.appendingPathComponent("state.lock")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: telemetryDir.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: lockFile.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: telemetryDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockFile.path)
        }

        var capturedRetry: (() -> Void)?
        var capturedIncident: ErrorIncident?
        UsageTelemetry.preferenceFailurePresenterForTesting = { incident, _, _, retry in
            capturedIncident = incident
            capturedRetry = retry
        }
        defer { UsageTelemetry.preferenceFailurePresenterForTesting = nil }

        turnOffButton.performClick(nil)
        let failDeadline = Date().addingTimeInterval(5)
        while Date() < failDeadline && capturedRetry == nil {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertNotNil(capturedRetry, "Failed Turn Off must invoke preference failure recovery")
        XCTAssertEqual(capturedIncident?.stage, "usage-disable")
        XCTAssertNotNil(bannerView.superview, "Banner remains mounted when Turn Off fails")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: telemetryDir.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockFile.path)
        capturedRetry?()

        let retryDeadline = Date().addingTimeInterval(5)
        while Date() < retryDeadline && (telemetry.enabled || bannerView.superview != nil) {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(telemetry.enabled, "Successful retry must persist opt-out")
        XCTAssertNil(bannerView.superview, "Successful retry of Turn Off must remove the enabled disclosure banner")
    }

    // MARK: - Helpers

    private func findButton(in root: NSView, titled title: String) -> NSButton? {
        if let btn = root as? NSButton, btn.title == title { return btn }
        for sub in root.subviews {
            if let found = findButton(in: sub, titled: title) { return found }
        }
        return nil
    }

    private func extractJSONOptions(from script: String) throws -> [String: Any] {
        let callRange = try XCTUnwrap(script.range(of: "window.renderMarkdown("), "Missing renderMarkdown call in script: \(script)")
        let commaRange = try XCTUnwrap(script.range(of: ", {", range: callRange.upperBound..<script.endIndex), "Missing options JSON start in script: \(script)")
        let endRange = try XCTUnwrap(script.range(of: "); const status", range: commaRange.upperBound..<script.endIndex), "Missing options JSON end in script: \(script)")
        let jsonStr = "{" + script[commaRange.upperBound..<endRange.lowerBound]
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any])
    }

    private func extractRenderSourceOptions(from script: String) throws -> [String: Any] {
        let start = try XCTUnwrap(script.range(of: ", {"), "Missing renderSource options JSON start in script: \(script)")
        let end = try XCTUnwrap(script.range(of: ");", range: start.upperBound..<script.endIndex), "Missing renderSource options JSON end in script: \(script)")
        let jsonStr = "{" + script[start.upperBound..<end.lowerBound]
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any])
    }
}
