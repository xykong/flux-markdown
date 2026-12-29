import AppKit
import CryptoKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class R11PromotionURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var statusCode = 200
    static var responseBody: ((URLRequest) -> Data)?
    static var requestCount = 0

    static func reset() {
        lock.lock()
        statusCode = 200
        responseBody = nil
        requestCount = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requestCount += 1
        let code = Self.statusCode
        let bodyBuilder = Self.responseBody
        Self.lock.unlock()
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body = bodyBuilder?(request) ?? Data("{}".utf8)
        let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round11SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var tempDirs: [URL] = []
    private var userDefaultsSuites: [(String, UserDefaults)] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r11-shared")
        R11PromotionURLProtocol.reset()
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.onMetadataInspectThreadForTesting = nil
    }

    override func tearDown() {
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        IncidentReportWindow.onMetadataInspectThreadForTesting = nil
        R11PromotionURLProtocol.reset()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        for (suite, defaults) in userDefaultsSuites {
            defaults.removePersistentDomain(forName: suite)
        }
        userDefaultsSuites.removeAll()
        for dir in tempDirs {
            if let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
                for case let item as URL in enumerator {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
                }
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeTempDir(label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r11-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func pumpMainRunLoop(timeout: TimeInterval = 3.0, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedPreferences(label: String, history: SettingsHistoryStore? = nil) throws -> (AppearancePreference, SharedPreferenceStore, UserDefaults, URL) {
        let dir = try makeTempDir(label: label)
        let suiteName = "com.xykong.flux.r11.\(label).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        userDefaultsSuites.append((suiteName, defaults))
        let storeURL = dir.appendingPathComponent("prefs.plist")
        let sharedStore = SharedPreferenceStore(fileURL: storeURL)
        let prefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: defaults,
            migrateFromAppGroup: false,
            history: history,
            reportSaveFailures: false
        )
        return (prefs, sharedStore, defaults, dir)
    }

    private func makeValidPNGBytes() -> Data {
        Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82,
        ])
    }

    private func makeOversizedReadableMarkdownFile(in dir: URL, name: String = "large.md", totalBytes: UInt64 = 33 * 1024 * 1024) throws -> URL {
        let file = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let line = Data("# Oversized Heading\nSome valid UTF-8 Markdown content line for Quick Look testing.\n".utf8)
        let headTarget = MarkdownPreviewPolicy.previewLimit + 64 * 1024
        var written = 0
        while written < headTarget {
            try handle.write(contentsOf: line)
            written += line.count
        }
        try handle.seek(toOffset: totalBytes - 5)
        try handle.write(contentsOf: Data("tail\n".utf8))
        return file
    }

    /// Creates a FeedbackFollowUpState where `incident` has primary `primary` and `conflictingIssue == conflict`.
    private func makeConflictingState(
        incident: UUID,
        date: Date,
        primary: FeedbackIssue,
        conflict: FeedbackIssue,
        scannedDate: Date? = nil,
        scannedID: Int64? = nil
    ) throws -> FeedbackFollowUpState {
        var diskState = FeedbackFollowUpState()
        diskState.register(incident: incident, date: date)
        try diskState.associate(incident: incident, candidates: [primary], manual: true, compact: false)
        if let scannedDate, let scannedID {
            diskState.advanceCommentScanWatermark(number: primary.number, maxDate: scannedDate, maxID: scannedID)
        }
        var localState = FeedbackFollowUpState()
        localState.register(incident: incident, date: date)
        try localState.associate(incident: incident, candidates: [conflict], manual: true, compact: false)
        localState.mergeRecoveredDiskHistory(diskState, compact: false)
        return localState
    }

    // MARK: - Q11-01: Automatic preference migration retry must not deadlock on ioQueue

    func testQ11_01_AutomaticMigrationRetryCompletesWithoutDeadlockAndBoundsRetries() throws {
        let dir = try makeTempDir(label: "q11-01")
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let lockURL = dir.appendingPathComponent(".prefs.plist.lock")
        let suiteName = "com.xykong.flux.r11.q11_01.\(UUID().uuidString)"
        let legacy = UserDefaults(suiteName: suiteName)!
        userDefaultsSuites.append((suiteName, legacy))
        legacy.set("dark", forKey: "preferredAppearanceMode")

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        store.migrationRetryDelayForTesting = 0.08

        let lockFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        XCTAssertEqual(flock(lockFD, LOCK_EX), 0)

        store.migrateFromAppGroupIfNeeded(legacyDefaults: legacy, lockTimeout: 0.08)
        XCTAssertNil(store.string(forKey: "preferredAppearanceMode"), "Initial migration should defer while cross-process lock is held")

        _ = flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)

        let migratedAutomatically = pumpMainRunLoop(timeout: 3.0) {
            store.string(forKey: "preferredAppearanceMode") == "dark"
                && store.bool(forKey: "_didMigrateFromAppGroup")
        }
        XCTAssertTrue(migratedAutomatically, "Automatic migration retry must complete without deadlocking ioQueue")

        store.set("light", forKey: "preferredAppearanceMode")
        XCTAssertTrue(store.synchronize())
        let fresh = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        XCTAssertEqual(fresh.string(forKey: "preferredAppearanceMode"), "light")
    }

    // MARK: - Q11-02: Early Follow failure renders saved head and unchanged poll does not clear reload while hidden

    func testQ11_02_EarlyFollowTailFailureSubmitsSavedHeadAndUnchangedPollRespectsVisibility() throws {
        let dir = try makeTempDir(label: "q11-02")
        let file = dir.appendingPathComponent("early-follow-nul.md")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        var head = Data([0xEF, 0xBB, 0xBF])
        head.append(Data("# Saved Head Title\n\nValid readable head content.\n".utf8))
        let filler = Data("Paragraph line for 3 MiB preview head.\n".utf8)
        while head.count < 3 * 1024 * 1024 {
            head.append(filler)
        }
        head.append(0x00)
        try handle.write(contentsOf: head)
        try handle.close()

        let controller = PreviewViewController()
        _ = controller.view
        defer { controller.viewWillDisappear() }

        controller.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        controller.isWebViewLoaded = true

        let prepDone = expectation(description: "initial prepare finishes")
        controller.preparePreviewOfFile(at: file) { err in
            XCTAssertNil(err)
            prepDone.fulfill()
        }
        controller.startFollowingForTesting()
        wait(for: [prepDone], timeout: 5.0)

        let handledFailure = pumpMainRunLoop(timeout: 5.0) {
            !controller.isFollowEnabledForTesting &&
            controller.view.subviews.contains { ($0 as? IncidentNotice)?.failureKind == .reload }
        }
        XCTAssertTrue(handledFailure, "Tail NUL failure must stop Follow and surface reload notice")

        if controller.isWebViewHiddenForTesting || !controller.hasCommittedPreviewForTesting {
            let pollDone = expectation(description: "unchanged poll finishes")
            controller.triggerPollUnchangedCheckForTesting { _ in pollDone.fulfill() }
            wait(for: [pollDone], timeout: 3.0)
            XCTAssertTrue(
                controller.view.subviews.contains { ($0 as? IncidentNotice)?.failureKind == .reload },
                "Unchanged poll must not remove reload notice while no render has committed/unhidden"
            )
        }

        XCTAssertGreaterThan(controller.currentRenderVersionForTesting, 0)
        XCTAssertNotNil(controller.pendingMarkdown)
        XCTAssertTrue(controller.pendingMarkdown?.contains("Saved Head Title") == true)
    }

    // MARK: - Q11-03: Early Command-F holds until file size is known and does not launch app for >32 MiB files

    func testQ11_03_EarlyFindHoldsUntilSizeKnownForOversizedAndSmallFiles() throws {
        let dir = try makeTempDir(label: "q11-03")
        let smallFile = dir.appendingPathComponent("small.md")
        try "# Small doc\nHello".write(to: smallFile, atomically: true, encoding: .utf8)
        let bigFile = try makeOversizedReadableMarkdownFile(in: dir, name: "huge.md")

        let oversizedController = PreviewViewController()
        _ = oversizedController.view
        defer { oversizedController.viewWillDisappear() }

        var oversizedLaunches = 0
        oversizedController.searchDocumentOpener = { _, completion in
            oversizedLaunches += 1
            completion(true)
        }
        oversizedController.triggerSearchRequestForTesting()
        XCTAssertEqual(oversizedLaunches, 0)

        let bigPrepDone = expectation(description: "oversized prepare completes")
        oversizedController.preparePreviewOfFile(at: bigFile) { _ in bigPrepDone.fulfill() }
        wait(for: [bigPrepDone], timeout: 5.0)
        _ = pumpMainRunLoop(timeout: 0.3) { false }

        XCTAssertEqual(oversizedLaunches, 0, "Early Cmd-F on >32 MiB file must stay in Quick Look with zero host launches")
        XCTAssertTrue(
            oversizedController.view.subviews.contains { ($0 as? IncidentNotice)?.failureKind == .search },
            "Oversized early Cmd-F should show .search notice with Reveal in Finder"
        )

        let smallController = PreviewViewController()
        _ = smallController.view
        defer { smallController.viewWillDisappear() }

        var smallLaunches = 0
        smallController.searchDocumentOpener = { _, completion in
            smallLaunches += 1
            completion(true)
        }
        smallController.triggerSearchRequestForTesting()
        XCTAssertEqual(smallLaunches, 0)

        let smallPrepDone = expectation(description: "small prepare completes")
        smallController.preparePreviewOfFile(at: smallFile) { _ in smallPrepDone.fulfill() }
        wait(for: [smallPrepDone], timeout: 5.0)

        XCTAssertEqual(smallLaunches, 1, "Early Cmd-F on small file should launch once after file size is verified")
    }

    // MARK: - Q11-04: BoundedFileReader treats missing final path revision as changed

    func testQ11_04_MissingFinalPathRevisionMarksReadChanged() throws {
        let dir = try makeTempDir(label: "q11-04")
        let original = dir.appendingPathComponent("note.md")
        let moved = dir.appendingPathComponent("note-renamed.md")
        try "# Hello\n".write(to: original, atomically: true, encoding: .utf8)

        let result = try BoundedFileReader.readWithRevision(
            original,
            maxBytes: 1024,
            rejectSymlink: true,
            beforeFinalStat: {
                try? FileManager.default.moveItem(at: original, to: moved)
            }
        )
        XCTAssertEqual(String(data: result.data, encoding: .utf8), "# Hello\n")
        XCTAssertTrue(result.changedDuringRead, "Missing final stat at path must be reported as changedDuringRead")
    }

    // MARK: - Q11-05: Footnote definition continuation image collected while indented code stays excluded

    func testQ11_05_FootnoteContinuationImageCollectedAndIndentedCodeExcluded() throws {
        let dir = try makeTempDir(label: "q11-05")
        let png = makeValidPNGBytes()
        try png.write(to: dir.appendingPathComponent("plot.png"))
        try png.write(to: dir.appendingPathComponent("deep-code.png"))
        try png.write(to: dir.appendingPathComponent("outside-code.png"))

        let md = """
        A note.[^1]

        [^1]: A diagram follows.

            ![Plot](plot.png)

                ![DeepCode](deep-code.png)

        Outside paragraph.

            ![Outside](outside-code.png)
        """
        let mdURL = dir.appendingPathComponent("doc.md")
        try md.write(to: mdURL, atomically: true, encoding: .utf8)

        let analyzed = MarkdownImageDataCollector.analyze(from: mdURL, content: md)
        let collectedNames = Set(analyzed.authorizedResources.map { $0.canonicalURL.lastPathComponent })
        XCTAssertTrue(collectedNames.contains("plot.png"), "4-space continued image inside footnote definition must be collected")
        XCTAssertFalse(collectedNames.contains("deep-code.png"), "8-space indented code block inside footnote must stay excluded")
        XCTAssertFalse(collectedNames.contains("outside-code.png"), "4-space indented code block outside footnote must stay excluded")
    }

    // MARK: - Q11-06: Failed SettingsHistoryStore.clear preserves previous events and unreadable guard

    func testQ11_06_FailedHistoryClearPreservesPendingEventsAndUnreadableGuard() throws {
        let dir = try makeTempDir(label: "q11-06")
        let file = dir.appendingPathComponent("settings-history.json")
        let store = SettingsHistoryStore(fileURL: file, appVersion: "1.0.0")
        store.startSession(settings: ["preferredAppearanceMode": "light"], environment: ["os": "macOS"])
        store.flush()
        store.record(key: "preferredAppearanceMode", oldValue: "light", newValue: "dark", source: .settings)
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) { store.snapshot().events.count == 1 })

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        XCTAssertFalse(store.clear(settings: [:]), "Clear must fail when parent directory is unwritable")

        let afterFailedClear = store.snapshot()
        XCTAssertEqual(afterFailedClear.startups.count, 1)
        XCTAssertEqual(afterFailedClear.events.count, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        store.flush()
        let reloaded = SettingsHistoryStore(fileURL: file, appVersion: "1.0.0").snapshot()
        XCTAssertEqual(reloaded.startups.count, 1)
        XCTAssertEqual(reloaded.events.count, 1)

        let futureDir = try makeTempDir(label: "q11-06-future")
        let futureFile = futureDir.appendingPathComponent("settings-history.json")
        let futurePayload = Data("{\"schemaVersion\":999,\"events\":[],\"startups\":[],\"knownSettings\":{}}".utf8)
        try futurePayload.write(to: futureFile)
        let futureStore = SettingsHistoryStore(fileURL: futureFile, appVersion: "1.0.0")
        XCTAssertTrue(futureStore.isUnreadableExistingFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: futureDir.path)
        XCTAssertFalse(futureStore.clear(settings: [:]))
        XCTAssertTrue(futureStore.isUnreadableExistingFile, "Failed clear must preserve unreadableExistingFile guard")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: futureDir.path)
        XCTAssertEqual(try Data(contentsOf: futureFile), futurePayload)
    }

    // MARK: - Q11-07: Unreadable future-schema history does not block relaunch or falsely fail preferences

    @MainActor
    func testQ11_07_UnreadableDiagnosticHistorySplitOutcomesForRelaunchAndQuit() throws {
        let dir = try makeTempDir(label: "q11-07")
        let historyURL = dir.appendingPathComponent("settings-history.json")
        let futurePayload = Data("{\"schemaVersion\":999,\"events\":[],\"startups\":[],\"knownSettings\":{}}".utf8)
        try futurePayload.write(to: historyURL)

        let history = SettingsHistoryStore(fileURL: historyURL, appVersion: "1.0.0")
        history.startSession(settings: [:], environment: [:])
        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q11-07", history: history)

        XCTAssertFalse(prefs.hasPendingDiagnosticHistoryWrites)
        XCTAssertFalse(prefs.hasPendingSharedPreferenceWrites)

        prefs.currentMode = .dark
        XCTAssertTrue(prefs.hasPendingPreferencePlistWrites)
        let flushExp = expectation(description: "detailed flush completes")
        var detailedResult: AppearancePreference.SharedPreferenceFlushResult?
        prefs.flushSharedPreferencesDetailedAsync(timeout: 2.0) { result in
            detailedResult = result
            flushExp.fulfill()
        }
        wait(for: [flushExp], timeout: 3.0)
        XCTAssertEqual(detailedResult?.preferencesSaved, true)
        XCTAssertEqual(detailedResult?.historySaved, false)
        XCTAssertEqual(detailedResult?.historyUnreadableOnDisk, true)
        XCTAssertEqual(try Data(contentsOf: historyURL), futurePayload, "Unreadable future-schema file must be preserved untouched")

        var failureStages: [String] = []
        var historyWarningStages: [String] = []
        var launchedCount = 0
        var terminatedCount = 0
        let coordinator = AppRelaunchCoordinator(
            flushPreferencesDetailed: { cb in
                cb(AppearancePreference.SharedPreferenceFlushResult(
                    preferencesSaved: true,
                    historySaved: false,
                    historyUnreadableOnDisk: true
                ))
            },
            launchReplacement: { _, cb in
                launchedCount += 1
                cb(true, nil)
            },
            terminateApp: { terminatedCount += 1 },
            presentFailure: { incident, _, _ in
                failureStages.append(incident.stage ?? "")
            },
            presentHistoryWarning: { incident, unreadable, proceed in
                historyWarningStages.append(incident.stage ?? "")
                XCTAssertTrue(unreadable)
                proceed()
            }
        )
        coordinator.requestRelaunch()
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) { launchedCount == 1 && terminatedCount == 1 })
        XCTAssertTrue(failureStages.isEmpty, "Must not abort at preference-save when preferences actually saved")
        XCTAssertEqual(historyWarningStages, ["diagnostic-history-save"])

        var prefFailureStage: String?
        let blockingCoordinator = AppRelaunchCoordinator(
            flushPreferencesDetailed: { cb in
                cb(AppearancePreference.SharedPreferenceFlushResult(
                    preferencesSaved: false,
                    historySaved: false,
                    historyUnreadableOnDisk: false
                ))
            },
            launchReplacement: { _, cb in cb(true, nil) },
            terminateApp: {},
            presentFailure: { incident, _, _ in
                prefFailureStage = incident.stage
            },
            presentHistoryWarning: { _, _, _ in
                XCTFail("Real preference failure must not use history warning path")
            }
        )
        blockingCoordinator.requestRelaunch()
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) { prefFailureStage == "preference-save" })
    }

    // MARK: - Q11-08: Concurrent SettingsHistoryStore & ErrorIncidentStore preserve both writers

    func testQ11_08_ConcurrentSettingsAndIncidentStoresPreserveBothWritersAndRespectClear() throws {
        let dir = try makeTempDir(label: "q11-08")
        let histFile = dir.appendingPathComponent("settings-history.json")
        let incFile = dir.appendingPathComponent("incidents.json")

        let seedHist = SettingsHistoryStore(fileURL: histFile, appVersion: "1.0.0")
        seedHist.startSession(settings: ["preferredAppearanceMode": "system"], environment: [:])
        seedHist.flush()

        let histA = SettingsHistoryStore(fileURL: histFile, appVersion: "1.1.0")
        let histB = SettingsHistoryStore(fileURL: histFile, appVersion: "1.2.0")
        histA.startSession(settings: ["preferredAppearanceMode": "dark"], environment: ["appVersion": "1.1.0"])
        histA.record(key: "preferredAppearanceMode", oldValue: "system", newValue: "dark", source: .settings)
        histA.flush()

        histB.startSession(settings: ["baseFontSize": 16], environment: ["appVersion": "1.2.0"])
        histB.record(key: "baseFontSize", oldValue: 14, newValue: 16, source: .settings)
        histB.flush()

        let mergedHist = SettingsHistoryStore(fileURL: histFile, appVersion: "1.2.0").snapshot()
        XCTAssertTrue(mergedHist.startups.contains { $0.environment["appVersion"] == "1.1.0" }, "Store B must preserve Store A's startup")
        XCTAssertTrue(mergedHist.startups.contains { $0.environment["appVersion"] == "1.2.0" }, "Store B's own startup must be saved")
        XCTAssertTrue(mergedHist.events.contains { $0.key == "preferredAppearanceMode" }, "Store B must preserve Store A's event")
        XCTAssertTrue(mergedHist.events.contains { $0.key == "baseFontSize" }, "Store B's own event must be saved")

        // Stale store B must not resurrect rows cleared by A.
        let histA2 = SettingsHistoryStore(fileURL: histFile, appVersion: "1.3.0")
        let histB2 = SettingsHistoryStore(fileURL: histFile, appVersion: "1.3.0")
        XCTAssertTrue(histA2.clear(settings: [:]))
        histB2.record(key: "enableMermaid", oldValue: true, newValue: false, source: .settings)
        histB2.flush()
        let afterClearMerge = SettingsHistoryStore(fileURL: histFile, appVersion: "1.3.0").snapshot()
        XCTAssertFalse(afterClearMerge.events.contains { $0.key == "preferredAppearanceMode" }, "Cleared events must stay cleared")
        XCTAssertEqual(afterClearMerge.events.map(\.key), ["enableMermaid"])

        // ErrorIncidentStore concurrent instances.
        let incSeed = ErrorIncidentStore(fileURL: incFile)
        incSeed.record(ErrorIncident(kind: .general, source: .app))
        let incA = ErrorIncidentStore(fileURL: incFile)
        let incB = ErrorIncidentStore(fileURL: incFile)
        let itemA = ErrorIncident(kind: .renderer, source: .app)
        let itemB = ErrorIncident(kind: .fileRead, source: .app)
        incA.record(itemA)
        incB.record(itemB)
        let mergedInc = ErrorIncidentStore(fileURL: incFile).incidents
        XCTAssertTrue(mergedInc.contains { $0.id == itemA.id }, "Concurrent ErrorIncidentStore B must preserve A's incident")
        XCTAssertTrue(mergedInc.contains { $0.id == itemB.id }, "Concurrent ErrorIncidentStore B must save its own incident")
    }

    // MARK: - Q11-09 / H11-06: Failed telemetry preference write finished before waiter registration reports false

    func testQ11_09_FailedTelemetryWriteFinishedBeforeWaiterRegistrationReportsFalseToQuit() throws {
        let dir = try makeTempDir(label: "q11-09")
        let telemetry = UsageTelemetry(directory: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)

        let writeDone = expectation(description: "failing telemetry write completes")
        var settingsResult: Bool?
        telemetry.setEnabledAsync(false) { ok in
            settingsResult = ok
            writeDone.fulfill()
        }
        let capturedBatchID = telemetry.capturePendingPreferenceWriteBatchID()
        XCTAssertNotNil(capturedBatchID)

        wait(for: [writeDone], timeout: 3.0)
        XCTAssertEqual(settingsResult, false)
        XCTAssertFalse(telemetry.hasPendingPreferenceWrites)

        let flushExp = expectation(description: "termination flush observes failed batch")
        var flushResult: Bool?
        telemetry.flushPendingPreferenceWritesAsync(forBatchID: capturedBatchID, timeout: 2.0) { ok in
            flushResult = ok
            flushExp.fulfill()
        }
        wait(for: [flushExp], timeout: 3.0)
        XCTAssertEqual(flushResult, false, "Termination flush must observe false for the failed batch even after it finished")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let okDone = expectation(description: "next telemetry write succeeds")
        telemetry.setEnabledAsync(false) { ok in
            XCTAssertTrue(ok)
            okDone.fulfill()
        }
        let batch2 = telemetry.capturePendingPreferenceWriteBatchID()
        wait(for: [okDone], timeout: 3.0)
        let flush2 = expectation(description: "second batch reports true")
        var flush2Result: Bool?
        telemetry.flushPendingPreferenceWritesAsync(forBatchID: batch2, timeout: 2.0) { ok in
            flush2Result = ok
            flush2.fulfill()
        }
        wait(for: [flush2], timeout: 3.0)
        XCTAssertEqual(flush2Result, true)
    }

    // MARK: - Q11-10: Explicit opt-out recovers an oversized (>1 MiB) malformed counters file

    func testQ11_10_ExplicitOptOutRecoversOversizedMalformedCountersFile() throws {
        let dir = try makeTempDir(label: "q11-10")
        let counters = dir.appendingPathComponent("counters.json")
        let oversizedCorrupt = Data(repeating: 0x7B, count: 1_048_576 + 128)
        try oversizedCorrupt.write(to: counters)

        let telemetry = UsageTelemetry(directory: dir)
        if case .unavailable = telemetry.availabilityState {
            // expected
        } else {
            XCTFail("Oversized malformed counters.json must report .unavailable")
        }

        XCTAssertTrue(telemetry.setEnabled(false), "Explicit disable must recover oversized damaged counters.json")
        let fresh = UsageTelemetry(directory: dir)
        if case .disabled = fresh.availabilityState {
            // expected
        } else {
            XCTFail("Fresh instance must observe .disabled after recovering oversized malformed counters.json")
        }
    }

    // MARK: - Q11-11 / H11-32: Post-response telemetry lock timeout returns .unavailable instead of .identityChanged

    func testQ11_11_PromotionPostResponseLockTimeoutReturnsUnavailable() throws {
        let installationID = UUID().uuidString.lowercased()
        let code = String(repeating: "a", count: 64)
        let url = URL(string: "markdownpreview://attribution?code=\(code)")!
        let claim = try XCTUnwrap(PromotionClaimRequest(url: url))
        let campaignID = UUID().uuidString.lowercased()

        for statusCode in [200, 409] {
            R11PromotionURLProtocol.reset()
            R11PromotionURLProtocol.statusCode = statusCode
            R11PromotionURLProtocol.responseBody = { _ in
                Data("{\"status\":\"linked\",\"claim_id\":\"\(claim.claimID)\",\"campaign_id\":\"\(campaignID)\",\"evidence_grade\":\"linked_ticket\"}".utf8)
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [R11PromotionURLProtocol.self]

            let client = PromotionClaimClient(
                configuration: config,
                installation: { installationID },
                availabilityLookup: { .enabled(installationID: installationID, disclosed: true) },
                finalAvailabilityLookup: { .unavailable },
                authorizeResumeDetailed: { _, resume in
                    resume()
                    return .authorized
                },
                clientVersion: "1.0.0"
            )
            let exp = expectation(description: "redeem completes for status \(statusCode)")
            var outcome: Result<PromotionClaimAcknowledgement, PromotionClaimError>?
            client.redeem(claim, installationID: installationID) { result in
                outcome = result
                exp.fulfill()
            }
            wait(for: [exp], timeout: 3.0)
            guard case .failure(let err) = outcome else {
                XCTFail("Expected .failure(.unavailable) for HTTP \(statusCode)")
                return
            }
            XCTAssertEqual(err, .unavailable, "Post-response telemetry lock timeout must return .unavailable, never .identityChanged")
        }
    }

    // MARK: - Q11-12 / H11-21: Switching linked Issue clears scan cursor while keeping primary retains it

    func testQ11_12_SwitchIssueConflictClearsScanCursorAndKeepRetainsIt() throws {
        let dir = try makeTempDir(label: "q11-12")
        let file = dir.appendingPathComponent("follow-up.json")
        let incident = UUID()
        let may10 = Date(timeIntervalSince1970: 1_746_835_200)
        let issueA = FeedbackIssue(number: 10, title: "Issue A", body: "", author: "reporter", createdAt: may10.addingTimeInterval(-86400))
        let issueB = FeedbackIssue(number: 20, title: "Issue B", body: "", author: "reporter", createdAt: may10.addingTimeInterval(-86400 * 5))

        var keepState = try makeConflictingState(
            incident: incident,
            date: may10.addingTimeInterval(-3600),
            primary: issueA,
            conflict: issueB,
            scannedDate: may10,
            scannedID: 555
        )
        XCTAssertNotNil(try keepState.resolveIssueConflict(incident: incident, adoptConflicting: false))
        let keptReport = try XCTUnwrap(keepState.reports.first { $0.incident == incident })
        XCTAssertEqual(keptReport.issue?.number, 10)
        XCTAssertEqual(keptReport.lastScannedCommentDate, may10, "Keeping Issue A must preserve A's scan date")
        XCTAssertEqual(keptReport.lastScannedCommentID, 555, "Keeping Issue A must preserve A's scan comment ID")

        let diskSeed = try makeConflictingState(
            incident: incident,
            date: may10.addingTimeInterval(-3600),
            primary: issueA,
            conflict: issueB,
            scannedDate: may10,
            scannedID: 555
        )
        try diskSeed.save(to: file)

        var switchState = diskSeed
        let res = try XCTUnwrap(try switchState.resolveIssueConflict(incident: incident, adoptConflicting: true))
        let switchedReport = try XCTUnwrap(switchState.reports.first { $0.incident == incident })
        XCTAssertEqual(switchedReport.issue?.number, 20)
        XCTAssertNil(switchedReport.lastScannedCommentDate, "Switching to Issue B must clear A's lastScannedCommentDate")
        XCTAssertNil(switchedReport.lastScannedCommentID, "Switching to Issue B must clear A's lastScannedCommentID")

        let merged = try FeedbackFollowUpState.updateAtomically(at: file) { disk in
            try disk.mergeAtomicDelta(
                from: switchState,
                loadedFromDisk: [incident],
                untracked: [],
                loadedConflictsFromDisk: [incident: 20],
                conflictResolutions: [incident: res],
                compact: false
            )
        }
        let persisted = try XCTUnwrap(merged.reports.first { $0.incident == incident })
        XCTAssertEqual(persisted.issue?.number, 20)
        XCTAssertNil(persisted.lastScannedCommentDate)
        XCTAssertNil(persisted.lastScannedCommentID)
    }

    // MARK: - Q11-13: Stale session unrelated save must not recreate an externally resolved conflict

    @MainActor
    func testQ11_13_StaleSessionUnrelatedSaveDoesNotResurrectResolvedConflict() async throws {
        let dir = try makeTempDir(label: "q11-13")
        let file = dir.appendingPathComponent("follow-up.json")
        let suiteA = "com.xykong.flux.r11.q11_13.a.\(UUID().uuidString)"
        let suiteB = "com.xykong.flux.r11.q11_13.b.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let defaultsB = UserDefaults(suiteName: suiteB)!
        userDefaultsSuites.append(contentsOf: [(suiteA, defaultsA), (suiteB, defaultsB)])

        let incident1 = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let issue10 = FeedbackIssue(number: 10, title: "Issue 10", body: "", author: "reporter", createdAt: baseDate)
        let issue20 = FeedbackIssue(number: 20, title: "Issue 20", body: "", author: "reporter", createdAt: baseDate)
        let seed = try makeConflictingState(incident: incident1, date: baseDate, primary: issue10, conflict: issue20)
        try seed.save(to: file)

        let sessionA = FeedbackFollowUpController(file: file, defaults: defaultsA, attachmentJobsProvider: { [] })
        let sessionB = FeedbackFollowUpController(file: file, defaults: defaultsB, attachmentJobsProvider: { [] })

        // Session A keeps #10 and persists the cleared conflict.
        sessionA.resolveIssueConflict(incident: incident1, adoptConflicting: false)
        await sessionA.waitForPersistenceForTesting()

        // Session B (still holding stale 10/20 in memory) saves an unrelated incident.
        let incident2 = ErrorIncident(kind: .general, source: .app)
        sessionB.register(incident2)
        await sessionB.waitForPersistenceForTesting()

        let reloaded = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: file))
        let r1 = try XCTUnwrap(reloaded.reports.first { $0.incident == incident1 })
        XCTAssertEqual(r1.issue?.number, 10)
        XCTAssertNil(r1.conflictingIssue, "Stale session's unrelated save must NOT resurrect resolved conflict #20")
        XCTAssertTrue(reloaded.reports.contains { $0.incident == incident2.id }, "Unrelated report must still be saved")

        // Verify a genuinely NEW conflict discovered locally still merges into an empty disk slot.
        let issue30 = FeedbackIssue(number: 30, title: "Issue 30", body: "", author: "reporter", createdAt: baseDate)
        let localNewConflict = try makeConflictingState(incident: incident1, date: baseDate, primary: issue10, conflict: issue30)
        let mergedNew = try FeedbackFollowUpState.updateAtomically(at: file) { disk in
            try disk.mergeAtomicDelta(
                from: localNewConflict,
                loadedFromDisk: Set(reloaded.reports.map(\.incident)),
                untracked: [],
                loadedConflictsFromDisk: [:],
                conflictResolutions: [:],
                compact: false
            )
        }
        XCTAssertEqual(mergedNew.reports.first { $0.incident == incident1 }?.conflictingIssue?.number, 30)
    }

    // MARK: - Q11-14 / H11-18 / H11-17: Attachment root listing failure retains rows and exposes retry

    @MainActor
    func testQ11_14_AttachmentRootListingFailureRetainsRowsAndHandlesDuplicateIDs() async throws {
        let missingRoot = try makeTempDir(label: "q11-14-missing").appendingPathComponent("does-not-exist", isDirectory: true)
        FeedbackAttachmentJob.directoryOverride = missingRoot
        let missingScan = FeedbackAttachmentJob.scanAllMetadata()
        XCTAssertNil(missingScan.rootError)
        XCTAssertTrue(missingScan.jobs.isEmpty)

        let emptyRoot = try makeTempDir(label: "q11-14-empty")
        FeedbackAttachmentJob.directoryOverride = emptyRoot
        let emptyScan = FeedbackAttachmentJob.scanAllMetadata()
        XCTAssertNil(emptyScan.rootError)
        XCTAssertTrue(emptyScan.jobs.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: emptyRoot.path)
        let unreadableScan = FeedbackAttachmentJob.scanAllMetadata()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: emptyRoot.path)
        XCTAssertNotNil(unreadableScan.rootError, "Unreadable attachment root must report rootError instead of empty list")

        let followUpDir = try makeTempDir(label: "q11-14-ctrl")
        let suite = "com.xykong.flux.r11.q11_14.\(UUID().uuidString)"
        let suiteDefaults = UserDefaults(suiteName: suite)!
        userDefaultsSuites.append((suite, suiteDefaults))
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let job1 = FeedbackAttachmentJob(
            incident: incident,
            notes: "",
            includeDiagnostics: true,
            document: "",
            displayName: "sample.md",
            fingerprint: String(repeating: "a", count: 64),
            key: String(repeating: "b", count: 64),
            uploadState: .staged
        )
        var scanMode = 0
        let controller = FeedbackFollowUpController(
            file: followUpDir.appendingPathComponent("follow-up.json"),
            defaults: suiteDefaults,
            attachmentScanProvider: {
                if scanMode == 0 {
                    return FeedbackAttachmentMetadataScanResult(jobs: [job1, job1], unreadableIncidentIDs: [], corruptIncidentIDs: [], rootError: nil)
                }
                return FeedbackAttachmentMetadataScanResult(
                    jobs: [],
                    unreadableIncidentIDs: [],
                    corruptIncidentIDs: [],
                    rootError: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
                )
            }
        )
        XCTAssertEqual(controller.attachmentJobs.count, 2)
        XCTAssertFalse(controller.attachmentRootUnavailable)
        _ = controller.orderedBannerFailures

        scanMode = 1
        let reloadDone = expectation(description: "failed root reload completes")
        controller.reloadAttachmentJobs { reloadDone.fulfill() }
        await fulfillment(of: [reloadDone], timeout: 3.0)

        XCTAssertTrue(controller.attachmentRootUnavailable)
        XCTAssertEqual(controller.attachmentJobs.count, 2, "Previous attachment rows must be preserved on root listing failure")
        XCTAssertTrue(
            controller.orderedBannerFailures.contains {
                $0.key == FollowUpOperationKey.attachmentScan && $0.recoveryTitle == "Retry Reading Attachments"
            },
            "Must expose Retry Reading Attachments contextual banner on root listing failure"
        )

        let firstFailCtrl = FeedbackFollowUpController(
            file: followUpDir.appendingPathComponent("follow-up-2.json"),
            defaults: UserDefaults(suiteName: suite)!,
            attachmentScanProvider: {
                FeedbackAttachmentMetadataScanResult(
                    jobs: [],
                    unreadableIncidentIDs: [],
                    corruptIncidentIDs: [],
                    rootError: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                )
            }
        )
        XCTAssertTrue(firstFailCtrl.attachmentRootUnavailable)
        XCTAssertTrue(firstFailCtrl.orderedBannerFailures.contains { $0.key == FollowUpOperationKey.attachmentScan })
    }

    // MARK: - Q11-15: IncidentReportWindow inspects metadata off-main and coalesces filtered notifications

    func testQ11_15_IncidentReportWindowOffMainCoalescedFilteredMetadataRefresh() throws {
        let incA = ErrorIncident(kind: .renderer, source: .app)
        let incB = ErrorIncident(kind: .renderer, source: .app)
        let draftA = IncidentDraft(incA); draftA.includeDocument = false
        let draftB = IncidentDraft(incB); draftB.includeDocument = false

        let lock = NSLock()
        var ranOnMainThread = false
        var countsByID: [UUID: Int] = [:]
        let blockA = DispatchSemaphore(value: 0)
        let enteredA = DispatchSemaphore(value: 0)
        var shouldBlockFirstA = true

        IncidentReportWindow.onMetadataInspectThreadForTesting = { isMain in
            lock.lock()
            if isMain { ranOnMainThread = true }
            lock.unlock()
        }
        IncidentReportWindow.defaultMetadataInspectorForTesting = { (id: UUID) -> FeedbackAttachmentMetadataInspection in
            lock.lock()
            countsByID[id, default: 0] += 1
            let blockNow = (id == incA.id && shouldBlockFirstA)
            if blockNow { shouldBlockFirstA = false }
            lock.unlock()
            if blockNow {
                enteredA.signal()
                _ = blockA.wait(timeout: .now() + 5)
            }
            return .absent
        }
        defer { blockA.signal() }

        let winB = IncidentReportWindow(draft: draftB)
        let winA = IncidentReportWindow(draft: draftA)
        defer {
            winA.window?.close()
            winB.window?.close()
        }

        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) {
            lock.lock(); defer { lock.unlock() }
            return (countsByID[incB.id] ?? 0) >= 1
        })
        XCTAssertEqual(enteredA.wait(timeout: .now() + 2.0), .success)
        lock.lock()
        let countABeforeBNotifs = countsByID[incA.id] ?? 0
        lock.unlock()

        blockA.signal()
        _ = pumpMainRunLoop(timeout: 0.25) { false }

        let aBeforeB = { () -> Int in lock.lock(); defer { lock.unlock() }; return countsByID[incA.id] ?? 0 }()
        for _ in 0..<4 {
            NotificationCenter.default.post(name: FeedbackAttachmentJob.jobsDidChange, object: nil, userInfo: ["incidentID": incB.id])
        }
        _ = pumpMainRunLoop(timeout: 0.25) { false }
        let aAfterB = { () -> Int in lock.lock(); defer { lock.unlock() }; return countsByID[incA.id] ?? 0 }()
        XCTAssertEqual(aAfterB, aBeforeB, "Notifications for incident B must not trigger metadata reads in window A")

        let blockBurst = DispatchSemaphore(value: 0)
        let enteredBurst = DispatchSemaphore(value: 0)
        var blockBurstOnce = true
        winA.metadataInspectorForTesting = { (id: UUID) -> FeedbackAttachmentMetadataInspection in
            lock.lock()
            countsByID[id, default: 0] += 1
            let shouldWait = blockBurstOnce
            if shouldWait { blockBurstOnce = false }
            lock.unlock()
            if shouldWait {
                enteredBurst.signal()
                _ = blockBurst.wait(timeout: .now() + 5)
            }
            return .absent
        }
        defer { blockBurst.signal() }

        let beforeBurst = { () -> Int in lock.lock(); defer { lock.unlock() }; return countsByID[incA.id] ?? 0 }()
        NotificationCenter.default.post(name: FeedbackAttachmentJob.jobsDidChange, object: nil, userInfo: ["incidentID": incA.id])
        XCTAssertEqual(enteredBurst.wait(timeout: .now() + 2.0), .success)
        for _ in 0..<5 {
            NotificationCenter.default.post(name: FeedbackAttachmentJob.jobsDidChange, object: nil, userInfo: ["incidentID": incA.id])
        }
        blockBurst.signal()
        _ = pumpMainRunLoop(timeout: 0.3) { false }

        lock.lock()
        let deltaA = (countsByID[incA.id] ?? 0) - beforeBurst
        let sawMain = ranOnMainThread
        lock.unlock()
        XCTAssertFalse(sawMain, "IncidentReportWindow must never inspect persisted metadata synchronously on the main thread")
        XCTAssertLessThanOrEqual(deltaA, 2, "Burst of 6 notifications for incident A must coalesce to at most 2 reads (in-flight + 1 queued)")
    }

    // MARK: - Q11-16 / H11-05: ErrorFeedback.capture and history.snapshot do not stall on blocked disk write

    func testQ11_16_CaptureAndSnapshotDoNotWaitForBlockedHistoryWrite() throws {
        let dir = try makeTempDir(label: "q11-16")
        let histFile = dir.appendingPathComponent("settings-history.json")
        let history = SettingsHistoryStore(fileURL: histFile, appVersion: "1.0.0")
        let (prefs, _, _, _) = try makeIsolatedPreferences(label: "q11-16-prefs", history: history)

        let blockWrite = DispatchSemaphore(value: 0)
        let writeEntered = DispatchSemaphore(value: 0)
        var blockOnce = true
        let hookLock = NSLock()
        history.beforeWriteForTesting = {
            hookLock.lock()
            let shouldBlock = blockOnce
            blockOnce = false
            hookLock.unlock()
            if shouldBlock {
                writeEntered.signal()
                _ = blockWrite.wait(timeout: .now() + 5)
            }
        }
        defer { blockWrite.signal() }

        history.startSession(settings: ["preferredAppearanceMode": "dark"], environment: [:])
        history.flushAsync(timeout: 5.0) { _ in }
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2.0), .success)

        let savedPrefProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { prefs }
        defer { ErrorFeedback.preferenceProvider = savedPrefProvider }

        let start = CFAbsoluteTimeGetCurrent()
        let snap = history.snapshot()
        let incident = ErrorFeedback.capture(.renderer, phase: .started)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertEqual(snap.startups.count, 1)
        XCTAssertEqual(incident.kind, .renderer)
        XCTAssertLessThan(elapsed, 0.5, "snapshot() and ErrorFeedback.capture must not block on disk persistence")
    }

    // MARK: - Q11-17: Claimed diagram write failure presents detached recovery after navigation

    func testQ11_17_DiagramExportClaimedLateWriteFailurePresentsDetachedRecoveryAfterNavigation() throws {
        let dir = try makeTempDir(label: "q11-17")
        let firstDest = dir.appendingPathComponent("first.svg")
        let retryDest = dir.appendingPathComponent("retry.svg")

        let bridge = DiagramExportBridge()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))

        let writeLock = NSLock()
        var writeEnteredFlag = false
        let releaseWrite = DispatchSemaphore(value: 0)
        var writeCount = 0
        bridge.fileWriter = { data, dest in
            writeLock.lock()
            writeCount += 1
            let isFirst = (writeCount == 1)
            if isFirst { writeEnteredFlag = true }
            writeLock.unlock()
            if isFirst {
                _ = releaseWrite.wait(timeout: .now() + 5)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
            }
            try data.write(to: dest)
        }
        var destCalls = 0
        bridge.saveDestinationProviderForTesting = { _ in
            destCalls += 1
            return destCalls == 1 ? firstDest : retryDest
        }

        var detachedIncident: ErrorIncident?
        var detachedTitle: String?
        var detachedRetry: (() -> Void)?
        bridge.detachedFailurePresenterForTesting = { incident, title, retry in
            detachedIncident = incident
            detachedTitle = title
            detachedRetry = retry
        }

        let scope1 = UUID().uuidString
        let req = DiagramExportRequest(
            id: "1",
            generation: scope1,
            action: "svg",
            svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"><rect width=\"10\" height=\"10\"/></svg>"
        )
        var current = true
        bridge.handleRequest(req, webView: webView, generation: scope1, fileURL: nil, quickLook: false, isCurrent: { current }, reload: {})
        XCTAssertTrue(pumpMainRunLoop(timeout: 3.0) {
            writeLock.lock()
            let entered = writeEnteredFlag
            writeLock.unlock()
            return entered
        })

        current = false
        bridge.retireNotices(forScopeChangedTo: UUID().uuidString)
        releaseWrite.signal()

        XCTAssertTrue(pumpMainRunLoop(timeout: 3.0) { detachedIncident != nil })
        XCTAssertEqual(detachedIncident?.kind, .diagramExport)
        XCTAssertEqual(detachedIncident?.scope.uuidString, scope1)
        XCTAssertEqual(detachedTitle, "Choose Another Folder")

        detachedRetry?()
        XCTAssertTrue(pumpMainRunLoop(timeout: 3.0) { FileManager.default.fileExists(atPath: retryDest.path) })
        let savedText = try String(contentsOf: retryDest, encoding: .utf8)
        XCTAssertTrue(savedText.contains("<svg"))
    }

    // MARK: - Q11-18: Oversized Quick Look Copy PNG timeout retry reruns copy instead of reload

    func testQ11_18_OversizedCopyPNGTimeoutRetryRerunsCopyInsteadOfReload() {
        var prepareCalls = 0
        var reloadCalls = 0
        let service = DiagramExportService()
        service.rasterizeOverride = { _, completion in
            prepareCalls += 1
            DispatchQueue.main.async {
                completion(.failure(NSError(domain: "DiagramExport", code: 2, userInfo: [NSLocalizedDescriptionKey: "timeout"])))
            }
            return nil
        }
        let bridge = DiagramExportBridge(service: service)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let gen = UUID().uuidString
        let req = DiagramExportRequest(
            id: "1",
            generation: gen,
            action: "png",
            svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"><rect width=\"10\" height=\"10\"/></svg>"
        )
        let dummyURL = URL(fileURLWithPath: "/tmp/oversized.md")
        bridge.handleRequest(req, webView: webView, generation: gen, fileURL: dummyURL, quickLook: true, canOpenInHostApp: false, isCurrent: { true }, reload: {
            reloadCalls += 1
        })

        let copyNotice = webView.subviews.compactMap { $0 as? IncidentNotice }.last
        XCTAssertNotNil(copyNotice)
        copyNotice?.triggerRecoveryForTesting()
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) {
            prepareCalls == 1 &&
            webView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == .diagramExport }
        })

        let failNotice = webView.subviews.compactMap { $0 as? IncidentNotice }.last { $0.failureKind == .diagramExport }
        XCTAssertNotNil(failNotice)
        failNotice?.triggerRecoveryForTesting()
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) { prepareCalls == 2 })
        XCTAssertEqual(reloadCalls, 0, "Retryable raster timeout must rerun copyLocalPNG instead of calling reload")
    }

    // MARK: - Q11-19: Oversized search notice and toast localize revealGuidance in non-English locale

    func testQ11_19_OversizedSearchNoticeAndToastLocalizedInChinese() throws {
        isolation.preference.uiLanguage = "zh"
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "zh")
        let expectedLocalized = ErrorFeedback.text(PreviewLimitNotice.revealGuidance)
        XCTAssertNotEqual(expectedLocalized, PreviewLimitNotice.revealGuidance, "zh-Hans localization for revealGuidance must exist")

        let dir = try makeTempDir(label: "q11-19")
        let bigFile = try makeOversizedReadableMarkdownFile(in: dir, name: "zh-large.md")
        let controller = PreviewViewController()
        _ = controller.view
        defer { controller.viewWillDisappear() }

        let prepDone = expectation(description: "prepare oversized file")
        controller.preparePreviewOfFile(at: bigFile) { _ in prepDone.fulfill() }
        wait(for: [prepDone], timeout: 5.0)

        controller.triggerSearchRequestForTesting()
        XCTAssertTrue(pumpMainRunLoop(timeout: 2.0) { controller.lastToastHintForTesting != nil })

        let searchNotice = controller.view.subviews.compactMap { $0 as? IncidentNotice }.last { $0.failureKind == .search }
        XCTAssertNotNil(searchNotice)
        let noticeTexts = searchNotice?.allTextFieldStringsForTesting ?? []
        XCTAssertTrue(
            noticeTexts.contains { $0.contains(expectedLocalized) },
            "Oversized search notice must show localized revealGuidance, got: \(noticeTexts)"
        )
        XCTAssertEqual(
            controller.lastToastHintForTesting,
            expectedLocalized,
            "Oversized search toast hint must be localized rather than raw English key"
        )
    }

    // MARK: - Q11-20: HTML attribute legacy semicolon-optional character references match parse5/renderer

    func testQ11_20_HTMLAttributeLegacyCharacterReferencesMatchRenderer() throws {
        XCTAssertEqual(MarkdownImageDataCollector.decodeHTMLAttributeEntities("&copy.png"), "©.png")
        XCTAssertEqual(MarkdownImageDataCollector.decodeHTMLAttributeEntities("&copy;.png"), "©.png")
        XCTAssertEqual(MarkdownImageDataCollector.decodeHTMLAttributeEntities("&copyx.png"), "&copyx.png")
        XCTAssertEqual(MarkdownImageDataCollector.decodeHTMLAttributeEntities("a?x=1&copy=2"), "a?x=1&copy=2")
        XCTAssertEqual(MarkdownImageDataCollector.decodeHTMLEntities("&copy.png"), "&copy.png")
        XCTAssertEqual(MarkdownImageDataCollector.decodeHTMLEntities("&copy;.png"), "©.png")

        let dir = try makeTempDir(label: "q11-20")
        try makeValidPNGBytes().write(to: dir.appendingPathComponent("©.png"))
        let md = "<img src=\"&copy.png\" alt=\"Copy\">"
        let mdURL = dir.appendingPathComponent("doc.md")
        try md.write(to: mdURL, atomically: true, encoding: .utf8)

        let analyzed = MarkdownImageDataCollector.analyze(from: mdURL, content: md)
        let collectedNames = Set(analyzed.authorizedResources.map { $0.canonicalURL.lastPathComponent })
        XCTAssertTrue(collectedNames.contains("©.png"), "Raw HTML <img src=\"&copy.png\"> must collect ©.png matching parse5")
    }

    // MARK: - Q11-21: Quick Look external link handler accepts uppercase and mixed-case HTTP/HTTPS schemes

    func testQ11_21_QuickLookExternalLinksAcceptUppercaseAndMixedCaseSchemes() {
        let controller = PreviewViewController()
        _ = controller.view
        defer { controller.viewWillDisappear() }

        var openedURLs: [URL] = []
        controller.externalURLOpenerForTesting = { url in
            openedURLs.append(url)
            return true
        }

        controller.triggerLinkClickForTesting("HTTPS://example.org/Guide?Case=Keep&x=1")
        controller.triggerLinkClickForTesting("Http://example.org/MixedPath")
        controller.triggerLinkClickForTesting("https://example.org/lower")

        XCTAssertEqual(openedURLs.map(\.absoluteString), [
            "HTTPS://example.org/Guide?Case=Keep&x=1",
            "Http://example.org/MixedPath",
            "https://example.org/lower",
        ])
        XCTAssertFalse(
            controller.view.subviews.contains { ($0 as? IncidentNotice)?.failureKind == .link },
            "Valid HTTP/HTTPS links must not fall through to local-link unsupported notice"
        )

        controller.triggerLinkClickForTesting("docs/guide.md")
        XCTAssertEqual(openedURLs.count, 3)
        XCTAssertTrue(controller.view.subviews.contains { ($0 as? IncidentNotice)?.failureKind == .link })
    }

    // MARK: - W11-02: RendererErrorRegistry accepts renderer-reported `.link` incidents

    func testW11_02_RendererErrorRegistryAcceptsLinkKind() {
        let registry = RendererErrorRegistry()
        let gen = registry.beginDocument()
        let result = registry.receive([
            "action": "record",
            "kind": "link",
            "generation": gen,
            "id": "1",
            "reason": "invalidInput",
        ])
        XCTAssertNotNil(result, "RendererErrorRegistry must accept renderer 'link' incidents")
        XCTAssertEqual(result?.incident.kind, .link)
    }
}
