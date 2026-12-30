import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class QS41AttachmentURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> Result<(Int, Data), Error>)?

    static func setHandler(_ handler: ((URLRequest) -> Result<(Int, Data), Error>)?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> Result<(Int, Data), Error>)? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let result = handler?(request) ?? .success((200, Data("{}".utf8)))
        switch result {
        case .success(let (code, data)):
            let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 41 Wave R41-2 (Quick Look & Shared Core: F-01..F-18).
final class Round41SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []
    private var openedReportWindows: [IncidentReportWindow] = []
    private var isolatedDefaultSuites: [String] = []
    private var chmodRestoreURLs: [URL] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r41-shared")
        QS41AttachmentURLProtocol.setHandler(nil)
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        DocumentOpenSupport.failureReasonClassifierForTesting = nil
        DocumentOpenSupport.classificationTimeoutForTesting = nil
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for url in chmodRestoreURLs.reversed() {
            _ = Darwin.chmod(url.path, 0o700)
        }
        chmodRestoreURLs.removeAll()
        for rwin in openedReportWindows {
            rwin.window?.isReleasedWhenClosed = false
            rwin.close()
        }
        openedReportWindows.removeAll()
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        QS41AttachmentURLProtocol.setHandler(nil)
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        DocumentOpenSupport.failureReasonClassifierForTesting = nil
        DocumentOpenSupport.classificationTimeoutForTesting = nil
        IncidentNotice.revealInspectorForTesting = nil
        IncidentNotice.revealActivateViewerForTesting = nil
        IncidentNotice.revealOpenFolderForTesting = nil
        IncidentNotice.revealCopyTextWriterForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeIncident(kind: FailureKind = .renderer) -> ErrorIncident {
        ErrorIncident(kind: kind, source: .app, phase: .failed, scope: UUID(), environment: [:], settings: [:])
    }

    private func makeClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [QS41AttachmentURLProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func makeIsolatedController(sharedStore: SharedPreferenceStore? = nil) -> (PreviewViewController, AppearancePreference, SharedPreferenceStore) {
        let suite = "com.xykong.Markdown.test.r41.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let store = sharedStore ?? SharedPreferenceStore(
            fileURL: isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist"),
            alwaysReload: false
        )
        let prefs = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)
        let prev = PreviewViewController.defaultAppearancePreferencesProvider
        PreviewViewController.defaultAppearancePreferencesProvider = { prefs }
        let controller = PreviewViewController()
        PreviewViewController.defaultAppearancePreferencesProvider = prev
        controller.loadView()
        controller.viewDidLoad()
        return (controller, prefs, store)
    }

    private func prepareSyntheticPreview(
        _ vc: PreviewViewController,
        url: URL,
        scriptRunner: ((String, @escaping (Result<Any, Error>) -> Void) -> Void)? = nil
    ) {
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = scriptRunner ?? { _, cb in
            cb(.success(["status": ["status": "completed"]]))
        }
        let prep = expectation(description: "prepare \(url.lastPathComponent)")
        vc.preparePreviewOfFile(at: url) { _ in prep.fulfill() }
        wait(for: [prep], timeout: 5.0)
        XCTAssertTrue(waitUntil(timeout: 3.0) { vc.hasCommittedUsableRenderForTesting })
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - F-01 (P0): Oversized preferences plist is never erased by startup migration or synchronize

    func testF01_OversizedPreferencesPlistPreservedAcrossMigrationAndSynchronize() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f01-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("shared-preferences.plist")

        // Build a valid XML plist strictly above 2 MiB carrying _didMigrateFromAppGroup=true,
        // feedbackFollowRepliesEnabled=false, and uiLanguage=fr.
        let padding = String(repeating: "A", count: SharedPreferenceStore.maxPreferenceFileBytes + 1024)
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <!-- \(padding) -->
        <dict>
            <key>_didMigrateFromAppGroup</key><true/>
            <key>feedbackFollowRepliesEnabled</key><false/>
            <key>uiLanguage</key><string>fr</string>
        </dict>
        </plist>
        """
        let originalBytes = Data(xml.utf8)
        XCTAssertGreaterThan(originalBytes.count, SharedPreferenceStore.maxPreferenceFileBytes)
        try originalBytes.write(to: plistURL)

        let legacySuiteName = "r41.f01.legacy.\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuiteName))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuiteName) }
        legacyDefaults.set("de", forKey: "uiLanguage")

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        XCTAssertTrue(store.isOversizedOnDisk)
        XCTAssertEqual(store.verifiedBool(forKey: "feedbackFollowRepliesEnabled"), .unavailable,
                       "Oversized plist must not fall back to verifiedMissing/enabled")

        // 1) Startup migration must leave original bytes untouched.
        store.migrateFromAppGroupIfNeeded(legacyDefaults: legacyDefaults, lockTimeout: 0.5)
        XCTAssertEqual(try Data(contentsOf: plistURL), originalBytes)

        // 2) Ordinary synchronize of a dirty edit must abort cleanly, retain dirty state, and preserve file bytes.
        store.set("es", forKey: "uiLanguage")
        XCTAssertFalse(store.synchronize())
        XCTAssertTrue(store.hasPendingDirtyWrites)
        XCTAssertEqual(try Data(contentsOf: plistURL), originalBytes)
    }

    // MARK: - F-02 (P0): Restored reminder counters normalize and saturate without overflow trap

    func testF02_StarReminderStateBoundaryCountersSaturateAndRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)

        let maxActiveJSON = Data(#"{"firstSeen":0,"activeDays":9223372036854775807,"displayCount":0}"#.utf8)
        var s1 = try JSONDecoder().decode(StarReminderState.self, from: maxActiveJSON)
        XCTAssertEqual(s1.activeDays, Int.max)
        s1.recordReading(at: now)
        XCTAssertEqual(s1.activeDays, Int.max)
        XCTAssertTrue(s1.isEligible(at: now))

        let maxDisplayJSON = Data(#"{"firstSeen":0,"activeDays":10,"displayCount":9223372036854775807}"#.utf8)
        var s2 = try JSONDecoder().decode(StarReminderState.self, from: maxDisplayJSON)
        XCTAssertEqual(s2.displayCount, Int.max)
        s2.recordDisplay(at: now)
        XCTAssertEqual(s2.displayCount, Int.max)

        let negativeJSON = Data(#"{"firstSeen":0,"activeDays":-5,"displayCount":-2,"stopReason":"optedOut"}"#.utf8)
        let s3 = try JSONDecoder().decode(StarReminderState.self, from: negativeJSON)
        XCTAssertEqual(s3.activeDays, 0)
        XCTAssertEqual(s3.displayCount, 0)
        XCTAssertEqual(s3.stopReason, .optedOut)

        let roundTripped = try JSONDecoder().decode(StarReminderState.self, from: try JSONEncoder().encode(s1))
        XCTAssertEqual(roundTripped.activeDays, Int.max)
    }

    // MARK: - F-03 (P1): Failed association lease acquisition blocks unlocked POST and remains retryable


    // MARK: - F-04 (P1) & F-16 (P2): Transient EACCES retains Stop Tracking; renamed marker rejected by ID


    // MARK: - F-05 (P1): Displaced conflict surfaces structured URL & recovery in DiagramExportBridge and PDF runner

    func testF05_ExportConflictSurfacesPreservedRecoveryWithoutLeakingPathInDiagnostics() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f05-conflict", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let origA = Data("orig-A".utf8)
        let concurrentB = Data("concurrent-save-B".utf8)
        let exportBytes = Data("EXPORT-PDF-12345".utf8)
        let writerC = Data("WRITER-C-MODIFIED".utf8).prefix(exportBytes.count)

        let dest = dir.appendingPathComponent("chart.svg")
        try origA.write(to: dest)
        let approvedA = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: dest))

        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
            let tmp = dir.appendingPathComponent("tmp-b")
            try? concurrentB.write(to: tmp)
            _ = try? FileManager.default.replaceItemAt(target, withItemAt: tmp)
        }
        PrivateFileWriter.rollbackSwapHookForTesting = { _, target in
            let fd = Darwin.open(target.path, O_WRONLY)
            if fd >= 0 {
                _ = writerC.withUnsafeBytes { raw in Darwin.pwrite(fd, raw.baseAddress, writerC.count, 0) }
                Darwin.close(fd)
            }
            return nil
        }

        // Hidden staging preservation case (sibling preserve fails) -> structured hidden conflict + savePreservedConflictFile recovers exact bytes!
        PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }
        var capturedError: DestinationPublicationError?
        do {
            _ = try PrivateFileWriter.writeAtomicWithExpectation(
                exportBytes,
                to: dest,
                expectation: .replaceExisting(approvedA),
                verifyWrittenBytes: true
            )
            XCTFail("Expected conflict")
        } catch let err as DestinationPublicationError {
            capturedError = err
        }
        let err = try XCTUnwrap(capturedError)
        let hiddenURL = try XCTUnwrap(err.preservedConflictFileURL)
        XCTAssertTrue(err.isPreservedConflictHidden)
        XCTAssertFalse((err.errorDescription ?? "").contains(hiddenURL.path), "Error description must never contain local path")
        XCTAssertEqual(try Data(contentsOf: hiddenURL), Data(writerC))

        // Saving the preserved hidden copy recovers exact displaced bytes into a visible destination.
        let recoveredVisible = dir.appendingPathComponent("recovered-copy.svg")
        try PrivateFileWriter.savePreservedConflictFile(from: hiddenURL, to: recoveredVisible)
        XCTAssertEqual(try Data(contentsOf: recoveredVisible), Data(writerC))
    }

    // MARK: - F-06 (P1): Migration writability probe runs off cache queue so cached readers never stall

    func testF06_MigrationWritabilityProbeDoesNotBlockCachedReaders() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f06-race", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("shared-preferences.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        store.set("fr", forKey: "uiLanguage")

        let probeEntered = DispatchSemaphore(value: 0)
        let probeRelease = DispatchSemaphore(value: 0)
        store.directoryWritabilityProbeForTesting = { _ in
            probeEntered.signal()
            _ = probeRelease.wait(timeout: .now() + 2.0)
            return true
        }

        let migDone = expectation(description: "migration finished")
        DispatchQueue.global(qos: .userInitiated).async {
            store.migrateFromAppGroupIfNeeded(legacyDefaults: nil, lockTimeout: 0.5)
            migDone.fulfill()
        }
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 2.0), .success)

        // While the directory probe is paused on ioQueue, cached getters MUST return immediately!
        let start = Date()
        let snap = store.cachedSnapshot()
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(snap["uiLanguage"] as? String, "fr")
        XCTAssertLessThan(elapsed, 0.25, "Cached reader must never block behind migration directory probe")

        probeRelease.signal()
        wait(for: [migDone], timeout: 2.0)
    }

    // MARK: - F-07 (P1): Failed document replacement cannot restore a deleted attachment reference


    // MARK: - F-08 (P2): Quick Look consumes recovery retry only when a content read starts

    func testF08_QuickLookPreservesAutomaticRecoveryRetryAcrossBusySlotAndBackoff() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f08.md")
        try "# Hello F08".write(to: fileURL, atomically: true, encoding: .utf8)

        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.fileReadTimeoutIntervalForTesting = 0.08
        prepareSyntheticPreview(vc, url: fileURL)

        let blockEntered = DispatchSemaphore(value: 0)
        let blockRelease = DispatchSemaphore(value: 0)
        var readCalls: [(onlyIfChanged: Bool, callNum: Int)] = []
        let lock = NSLock()
        vc.reloadFileReaderForTesting = { url, limit, onlyIfChanged, _, _, _, _, _ in
            lock.lock()
            let num = readCalls.count + 1
            readCalls.append((onlyIfChanged: onlyIfChanged, callNum: num))
            lock.unlock()
            if num == 1 {
                blockEntered.signal()
                _ = blockRelease.wait(timeout: .now() + 3.0)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            }
            return try PreviewFileReader.read(url, limit: limit, rejectSymlink: false)
        }

        // 1) Manual head reload times out while its physical read still holds the slot.
        let manualDone = expectation(description: "manual reload timed out")
        vc.triggerManualReloadForTesting { _ in manualDone.fulfill() }
        XCTAssertEqual(blockEntered.wait(timeout: .now() + 2.0), .success)
        wait(for: [manualDone], timeout: 2.0)
        XCTAssertEqual(vc.reloadContentRecoveryRetryRemainingForTesting, 1)

        // 2) Poll arrives while backoff/slot is busy -> MUST NOT prematurely spend the 1 retry!
        vc.triggerPollForChangesForTesting()
        XCTAssertEqual(vc.reloadContentRecoveryRetryRemainingForTesting, 1,
                       "Poll blocked by backoff or busy slot must not spend recovery retry before content read starts")

        // 3) Clear backoff by waiting briefly and poll while physical slot is still held -> coalesces retry intent.
        Thread.sleep(forTimeInterval: 0.12)
        vc.triggerPollForChangesForTesting()
        XCTAssertEqual(vc.reloadContentRecoveryRetryRemainingForTesting, 1,
                       "Poll coalesced behind busy physical slot must preserve recovery retry until slot frees")

        // 4) Release blocked physical read -> queued automatic recovery retry executes with onlyIfChanged=false!
        blockRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            lock.lock(); defer { lock.unlock() }
            return readCalls.count >= 2
        })
        lock.lock()
        let calls = readCalls
        lock.unlock()
        XCTAssertEqual(calls[1].onlyIfChanged, false, "Coalesced recovery retry must perform full content read (onlyIfChanged=false)")
        XCTAssertEqual(vc.reloadContentRecoveryRetryRemainingForTesting, 0)
    }

    // MARK: - F-09 (P2): Symlink retargeting between byte-identical files triggers render & updates committed identity

    func testF09_SymlinkRetargetToEqualBytesFileCommitsNewCanonicalIdentity() throws {
        let dirA = isolation.rootDirectory.appendingPathComponent("f09-a", isDirectory: true)
        let dirB = isolation.rootDirectory.appendingPathComponent("f09-b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("same.md")
        let fileB = dirB.appendingPathComponent("same.md")
        let body = "# Identical Bytes\n\nParagraph content.\n"
        try body.write(to: fileA, atomically: true, encoding: .utf8)
        try body.write(to: fileB, atomically: true, encoding: .utf8)
        let linkURL = isolation.rootDirectory.appendingPathComponent("active-link.md")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileA)

        let canonA = ReadingJourneyStore.path(fileA)
        let canonB = ReadingJourneyStore.path(fileB)
        XCTAssertNotEqual(canonA, canonB)

        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        var renderedDocIDs: [String] = []
        var failNextRender = false
        prepareSyntheticPreview(vc, url: linkURL) { script, reply in
            if failNextRender {
                reply(.failure(NSError(domain: "TestRender", code: 1)))
                return
            }
            if let range = script.range(of: #""documentId":"([^"]+)""#, options: .regularExpression) {
                let token = String(script[range]).replacingOccurrences(of: "\"documentId\":\"", with: "").replacingOccurrences(of: "\"", with: "")
                renderedDocIDs.append(token)
            }
            reply(.success(["status": ["status": "completed"]]))
        }

        // Initial prepare already committed identity A.
        XCTAssertEqual(vc.committedDocumentCanonicalPathForTesting, canonA)

        // Retarget symlink to byte-identical B while render fails -> committed identity MUST stay A!
        try FileManager.default.removeItem(at: linkURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileB)
        failNextRender = true
        let failDone = expectation(description: "failed replacement render")
        vc.triggerPollUnchangedCheckForTesting { _ in failDone.fulfill() }
        wait(for: [failDone], timeout: 2.0)
        XCTAssertEqual(vc.committedDocumentCanonicalPathForTesting, canonA,
                       "Failed replacement render must retain A's committed canonical identity")

        // Now allow render to succeed -> poll/reload renders B's documentId and commits B's canonical path!
        failNextRender = false
        let okDone = expectation(description: "retarget render B")
        vc.triggerManualReloadForTesting { _ in okDone.fulfill() }
        wait(for: [okDone], timeout: 2.0)
        XCTAssertEqual(vc.committedDocumentCanonicalPathForTesting, canonB)
        XCTAssertEqual(renderedDocIDs.last, ReadingJourneyStore.documentID(canonicalPath: canonB))
    }

    // MARK: - F-10 (P2): Malformed deferred boundary check restarts scan without losing history or read flags


    // MARK: - F-11 (P2): Numeric plist values return .unavailable instead of bridging to Bool

    func testF11_VerifiedBoolRejectsNumericPlistValuesAndAcceptsTrueBooleans() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f11-bool", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = "feedbackFollowRepliesEnabled"

        func writePlistXML(_ valueElement: String, name: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict><key>\(key)</key>\(valueElement)</dict></plist>
            """
            try Data(xml.utf8).write(to: url)
            return url
        }

        for (label, element, expected) in [
            ("int-1", "<integer>1</integer>", SharedPreferenceStore.VerifiedBoolPreference.unavailable),
            ("int-0", "<integer>0</integer>", .unavailable),
            ("real-1", "<real>1.0</real>", .unavailable),
            ("bool-true", "<true/>", .explicit(true)),
            ("bool-false", "<false/>", .explicit(false)),
        ] {
            let url = try writePlistXML(element, name: "\(label).plist")
            let store = SharedPreferenceStore(fileURL: url, alwaysReload: false)
            XCTAssertEqual(store.verifiedBool(forKey: key), expected, "Sync verifiedBool mismatch for \(label)")
            XCTAssertEqual(store.cachedVerifiedBool(forKey: key), expected, "Cached verifiedBool mismatch for \(label)")

            let asyncDone = expectation(description: "async \(label)")
            var asyncVal: SharedPreferenceStore.VerifiedBoolPreference?
            store.resolveVerifiedBoolAsync(forKey: key, timeout: 1.0) { result in
                asyncVal = result
                asyncDone.fulfill()
            }
            wait(for: [asyncDone], timeout: 2.0)
            XCTAssertEqual(asyncVal, expected, "Async verifiedBool mismatch for \(label)")
        }

        // Absent key -> .verifiedMissing
        let emptyURL = dir.appendingPathComponent("empty.plist")
        try Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict/></plist>".utf8).write(to: emptyURL)
        let emptyStore = SharedPreferenceStore(fileURL: emptyURL, alwaysReload: false)
        XCTAssertEqual(emptyStore.verifiedBool(forKey: key), .verifiedMissing)

        // Dirty numeric value -> .unavailable
        emptyStore.set(1.0, forKey: key)
        XCTAssertEqual(emptyStore.cachedVerifiedBool(forKey: key), .unavailable)
    }

    // MARK: - F-12 (P2): Async open failure freezes cached context and never blocks main thread on stalled preferences

    func testF12_CaptureOpenFailureAsyncFreezesCachedLanguageWithoutMainDiskProbe() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f12-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("shared.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false)
        store.set("fr", forKey: "uiLanguage")
        XCTAssertTrue(store.synchronize())

        let localName = "r41.f12.local.\(UUID().uuidString)"
        let localDefaults = try XCTUnwrap(UserDefaults(suiteName: localName))
        defer { localDefaults.removePersistentDomain(forName: localName) }
        let prefs = AppearancePreference(sharedStore: store, localStore: localDefaults, migrateFromAppGroup: false, reportSaveFailures: false)
        let origProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { prefs }
        defer { ErrorFeedback.preferenceProvider = origProvider }

        // Change file fingerprint on disk AND stall the preference reader so any synchronous
        // main-thread preference read would block for 2 seconds!
        try Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>uiLanguage</key><string>es</string></dict></plist>".utf8).write(to: plistURL)
        let stalledReaderGate = DispatchSemaphore(value: 0)
        var syncDiskReadTriggered = false
        store.diskDataReaderForTesting = { _ in
            syncDiskReadTriggered = true
            _ = stalledReaderGate.wait(timeout: .now() + 2.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        defer { stalledReaderGate.signal() }

        let classifyEntered = DispatchSemaphore(value: 0)
        let classifyRelease = DispatchSemaphore(value: 0)
        DocumentOpenSupport.failureReasonClassifierForTesting = { _, _ in
            classifyEntered.signal()
            _ = classifyRelease.wait(timeout: .now() + 2.0)
            return .resourceUnavailable
        }

        let capturedDone = expectation(description: "open failure captured")
        var capturedIncident: ErrorIncident?
        DocumentOpenSupport.captureOpenFailureAsync(CocoaError(.fileReadNoPermission), for: dir.appendingPathComponent("note.md")) { inc in
            capturedIncident = inc
            capturedDone.fulfill()
        }
        XCTAssertEqual(classifyEntered.wait(timeout: .now() + 2.0), .success)

        // Mutate cached language while classification is in flight -> incident MUST retain original "fr"!
        store.set("de", forKey: "uiLanguage")
        classifyRelease.signal()

        wait(for: [capturedDone], timeout: 1.0)
        XCTAssertFalse(syncDiskReadTriggered, "captureOpenFailureAsync must not synchronously read disk preferences on main")
        XCTAssertEqual(capturedIncident?.environment["languagePreference"], "fr")
        XCTAssertEqual(capturedIncident?.reason, .resourceUnavailable)
    }

    // MARK: - F-13 (P2): Copy Document Path failure uses .copy / finder-copy-path across all 6 locales

    func testF13_CopyDocumentPathFailureReportsCopyIncidentAndPathGuidanceAcrossAllLocales() throws {
        let validURL = isolation.rootDirectory.appendingPathComponent("f13-note.md")
        try "# test".write(to: validURL, atomically: true, encoding: .utf8)
        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        prepareSyntheticPreview(vc, url: validURL)
        vc.finderRevealInspectorForTesting = { _ in .unreadable(error: CocoaError(.fileReadNoSuchFile) as NSError) }
        vc.finderRevealCopyTextWriterForTesting = { _ in false }

        for lang in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            for sub in vc.view.subviews where sub is IncidentNotice { sub.removeFromSuperview() }

            // Exercise PreviewViewController reveal failure -> Copy Document Path -> pasteboard failure.
            vc.triggerRevealDocumentInFinderForTesting(validURL)
            XCTAssertTrue(waitUntil(timeout: 1.5) { vc.view.subviews.contains(where: { $0 is IncidentNotice }) })
            let initialNotice = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.last)
            initialNotice.performPrimaryRecoveryForTesting()

            let copyNotice = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.last)
            XCTAssertEqual(copyNotice.incidentForTesting.kind, .copy, "Expected .copy incident in \(lang)")
            XCTAssertEqual(copyNotice.incidentForTesting.stage, "finder-copy-path", "Expected finder-copy-path stage in \(lang)")
            XCTAssertNotEqual(copyNotice.incidentForTesting.kind, .fileRead)
        }
        LocalizationManager.apply(languageCode: "en")
    }

    // MARK: - F-14 (P2): Duplicate usage bucket IDs rejected on decode and guarded on acknowledge

    func testF14_DuplicateUsageBucketIDsRejectedAndAcknowledgeNeverExceedsSequence() throws {
        let day = UsageTelemetryState.day(Date())
        let dupID = UUID().uuidString.lowercased()
        let json = """
        {
          "enabled": true,
          "disclosed": true,
          "installationID": "\(UUID().uuidString.lowercased())",
          "buckets": [
            {"bucket_id":"\(dupID)","day":"\(day)","app_version":"1.0","os_version":"15.0","source":"app","sequence":1,"active_seconds":10,"documents_viewed":1,"acknowledged":1},
            {"bucket_id":"\(dupID)","day":"\(day)","app_version":"1.0","os_version":"15.0","source":"app","sequence":2,"active_seconds":20,"documents_viewed":2,"acknowledged":0}
          ],
          "activityEnd": {},
          "nextAttempt": 0
        }
        """
        XCTAssertThrowsError(try JSONDecoder().decode(UsageTelemetryState.self, from: Data(json.utf8)),
                             "Duplicate bucket_id entries must be rejected during decode")

        // Normal valid state advancing sequence during upload round-trips cleanly.
        var state = UsageTelemetryState()
        state.record(source: "app", version: "1.0", os: "15.0", at: Date(), seconds: 30, views: 1)
        let upload = try XCTUnwrap(state.prepare(at: Date()))
        state.record(source: "app", version: "1.0", os: "15.0", at: Date(), seconds: 15, views: 1)
        state.acknowledge(upload)
        let encoded = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(UsageTelemetryState.self, from: encoded)
        XCTAssertEqual(decoded.buckets.count, 1)
        XCTAssertEqual(decoded.buckets[0].acknowledged, 1)
        XCTAssertEqual(decoded.buckets[0].sequence, 2)
    }

    // MARK: - F-15 (P2): Stale .repair- directories cleaned under lock while preserving sole recoverable copy


    // MARK: - F-17 (P2): Malformed web link surfaces contextual .link incident with Copy Link

    func testF17_MalformedWebLinkSurfacesLinkIncidentWithCopyLinkAndValidURLOpensOnce() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("f17.md")
        try "# Links".write(to: fileURL, atomically: true, encoding: .utf8)
        let (vc, _, _) = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        prepareSyntheticPreview(vc, url: fileURL)

        var openedURLs: [URL] = []
        vc.externalURLOpenerForTesting = { url in
            openedURLs.append(url)
            return true
        }

        for malformed in ["https://example.com:notaport/path", "https://[2001:db8/path"] {
            for sub in vc.view.subviews where sub is IncidentNotice { sub.removeFromSuperview() }
            vc.triggerLinkClickForTesting(malformed)
            let notice = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? IncidentNotice }.last,
                                       "Malformed URL '\(malformed)' must present contextual link notice")
            XCTAssertEqual(notice.incidentForTesting.kind, .link)
            XCTAssertEqual(notice.incidentForTesting.stage, "open-link")
            XCTAssertEqual(notice.incidentForTesting.reason, .invalidInput)
            XCTAssertNotNil(notice.primaryRecoveryTitleForTesting)
        }
        XCTAssertTrue(openedURLs.isEmpty)

        // Valid URL still opens once cleanly.
        vc.triggerLinkClickForTesting("https://example.org/docs")
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://example.org/docs"])
    }

    // MARK: - F-18 (P3): Diagram replacement confirmation forwards visible owner window to publication queue

    func testF18_DiagramReplacementConfirmationForwardsCapturedOwnerWindow() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f18-diagram", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("existing.svg")
        try Data("<svg/>".utf8).write(to: dest)

        let hostWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        openedWindows.append(hostWin)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        hostWin.contentView = webView

        let queue = DestinationPublicationQueue()
        var observedHostWindow: NSWindow?
        queue.replaceConfirmationHostWindowObserverForTesting = { win in
            observedHostWindow = win
        }

        let bridge = DiagramExportBridge(service: DiagramExportService())
        bridge.publicationQueue = queue
        bridge.saveDestinationProviderForTesting = { _ in dest }
        bridge.replacementConfirmationProviderForTesting = { _, _ in false }

        let cancelledDone = expectation(description: "declined replacement completed once")
        var replyStatuses: [String] = []
        bridge.replyObserver = { _, _, status in
            replyStatuses.append(status)
            if status == "failed" || status == "cancelled" {
                cancelledDone.fulfill()
            }
        }

        let scope = UUID().uuidString
        let req = DiagramExportRequest(id: "1", generation: scope, action: "svg", svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"></svg>")
        bridge.handleRequest(
            req,
            webView: webView,
            generation: scope,
            fileURL: nil,
            quickLook: false,
            canOpenInHostApp: true,
            noticeHostView: webView,
            isCurrent: { true },
            reload: {}
        )
        wait(for: [cancelledDone], timeout: 3.0)
        XCTAssertTrue(observedHostWindow === hostWin,
                      "Off-main destination queue callback must forward the owner window captured on main instead of nil")
    }
}
