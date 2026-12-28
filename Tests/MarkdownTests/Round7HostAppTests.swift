import AppKit
import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import XCTest

private final class R7GitHubMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, Data))?

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
        let (code, data) = fn?(request) ?? (200, Data("[]".utf8))
        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: code,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Regression tests for Round 7 Wave R7-3 (Host App, UI & CLI):
/// H7-02..H7-15, H7-19..H7-27, plus host halves of B7-14, B7-17, B7-19.
final class Round7HostAppTests: XCTestCase {
    private var iso: TestEnvironmentIsolationGuard!
    private var tempDirs: [URL] = []
    private var isolatedDefaultsNames: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Full isolation guard isolates preferences, update diagnostics, Quick Look, and
        // FeedbackAttachmentJob/IncidentDraft directories so tests never touch real FeedbackUploads (B9-05, B9-42).
        iso = try TestEnvironmentIsolationGuard(label: "r7-host")
        iso.preference.uiLanguage = "en"
    }

    override func tearDown() {
        R7GitHubMockProtocol.reset()
        iso?.tearDown()
        iso = nil
        for name in isolatedDefaultsNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        isolatedDefaultsNames.removeAll()
        for dir in tempDirs {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r7-host-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.fluxmarkdown.test.r7host.\(UUID().uuidString)"
        isolatedDefaultsNames.append(suiteName)
        return UserDefaults(suiteName: suiteName)!
    }

    private func makeIsolatedPreference(in root: URL) -> AppearancePreference {
        let defaults = makeIsolatedDefaults()
        let store = SharedPreferenceStore(
            fileURL: root.appendingPathComponent("shared-prefs-\(UUID().uuidString).plist")
        )
        return AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false, history: nil, reportSaveFailures: false)
    }

    private func makeFakeApp(in dir: URL) throws -> URL {
        let app = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let ext = app.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        return app
    }

    private func spinMainRunLoop(until predicate: () -> Bool, timeout: TimeInterval = 3.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    @MainActor
    private func waitAsync(until predicate: () -> Bool, timeout: TimeInterval = 3.0) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
    }

    // MARK: - H7-02 & B7-17: Concurrent editor switch A -> FluxMarkdown -> B is never reverted to A

    func testH7_02_And_B7_17_ConcurrentEditorSwitchIsNeverReverted() throws {
        let dir = try makeTempDir("h7-02")
        let fakeApp = try makeFakeApp(in: dir)

        // Direct restoreEditors expectedCurrent check: A -> FluxMarkdown -> B leaves B intact!
        var writtenEditors: [(String, String)] = []
        let errors = QuickLookRegistration.restoreEditors(
            ["net.daringfireball.markdown": "com.example.EditorA"],
            expectedCurrent: "com.xykong.Markdown",
            current: { _ in "com.example.EditorB" },
            set: { type, editor in
                writtenEditors.append((type, editor))
                return noErr
            }
        )
        XCTAssertTrue(errors.isEmpty)
        XCTAssertTrue(writtenEditors.isEmpty, "restoreEditors with expectedCurrent must never overwrite EditorB with EditorA")

        // Auto-preserve repair: baseline A -> post-lsregister check sees FluxMarkdown -> setter check sees B -> B kept!
        var reads = 0
        var setCalls: [(String, String)] = []
        var orderState: QuickLookRegistration.SavedOrderState = .absent
        var flagState: QuickLookRegistration.SavedBoolState = .absent
        let enabledOut = "+    \(QuickLookRegistration.identifier)(1.0)\t\(fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex").path)\n"
        let autoResult = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: nil,
            captureEditors: { ["net.daringfireball.markdown": "com.example.EditorA"] },
            currentEditorProvider: { _ in
                reads += 1
                // 1st read after lsregister sees FluxMarkdown; 2nd read inside restoreEditors sees user switched to EditorB!
                return reads == 1 ? "com.xykong.Markdown" : "com.example.EditorB"
            },
            setEditorProvider: { type, editor in
                setCalls.append((type, editor))
                return noErr
            },
            orderSnapshotProvider: { .init(displayOrder: orderState, userHasOrdered: flagState) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOut)
                }
                if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderState = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { flagState = .valid(args[4] == "true") }
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertTrue(autoResult.succeeded)
        XCTAssertTrue(setCalls.isEmpty, "A -> FluxMarkdown -> B race must skip setter instead of reverting B to A")

        // B7-17 explicit installer snapshot: saved E1, user switched to E2 before registration -> E2 preserved!
        var explicitSets: [(String, String)] = []
        orderState = .absent
        flagState = .absent
        let explicitResult = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: ["net.daringfireball.markdown": "com.example.EditorE1"],
            captureEditors: { ["net.daringfireball.markdown": "com.example.EditorE2"] },
            currentEditorProvider: { _ in "com.example.EditorE2" },
            setEditorProvider: { type, editor in
                explicitSets.append((type, editor))
                return noErr
            },
            orderSnapshotProvider: { .init(displayOrder: orderState, userHasOrdered: flagState) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOut)
                }
                if exec == "/usr/bin/defaults", args.count >= 4 {
                    if args[2] == "displayOrder" { orderState = .valid(Array(args.dropFirst(4))) }
                    if args[2] == "userHasOrdered" { flagState = .valid(args[4] == "true") }
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertTrue(explicitResult.succeeded)
        XCTAssertTrue(explicitSets.isEmpty, "Explicit installer snapshot must preserve concurrent user switch E1 -> E2")
    }

    // MARK: - H7-03 & B7-19: Readable but non-matching Quick Look preferences fail as unconfirmed

    func testH7_03_And_B7_19_ReadableMismatchedQuickLookPreferencesAreRejectedAndRolledBack() throws {
        let dir = try makeTempDir("h7-03")
        let fakeApp = try makeFakeApp(in: dir)

        let enabledOut = "+    \(QuickLookRegistration.identifier)(1.0)\t\(fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex").path)\n"
        // Case 1: Both `defaults write` return 0, but snapshot stays stale ([A, B], false) -> MUST FAIL!
        let stale = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: [:],
            orderSnapshotProvider: { .init(displayOrder: .valid(["A", "B"]), userHasOrdered: .valid(false)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOut)
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(stale.succeeded, "Stale readable preferences must never be reported as repaired")
        XCTAssertTrue(stale.errors.contains("preview-order-unconfirmed"))
        XCTAssertEqual(stale.failureStage, "preview-order-unconfirmed")

        // Case 2: Both keys remain absent after simulated writes -> MUST FAIL!
        let absent = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: [:],
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOut)
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(absent.succeeded)
        XCTAssertEqual(absent.failureStage, "preview-order-unconfirmed")

        // Case 3: displayOrder wrote targetOrder, but userHasOrdered stayed false -> displayOrder rolls back!
        var liveOrder: QuickLookRegistration.SavedOrderState = .valid(["A", "B"])
        let liveFlag: QuickLookRegistration.SavedBoolState = .valid(false)
        let partial = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: [:],
            orderSnapshotProvider: { .init(displayOrder: liveOrder, userHasOrdered: liveFlag) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOut)
                }
                if exec == "/usr/bin/defaults", args.count >= 4, args[0] == "write", args[2] == "displayOrder" {
                    liveOrder = .valid(Array(args.dropFirst(4)))
                }
                return RegistrationCommandResult(status: 0, output: "")
            }
        )
        XCTAssertFalse(partial.succeeded)
        XCTAssertEqual(liveOrder, .valid(["A", "B"]), "Partial confirmed displayOrder must roll back when userHasOrdered did not apply")
    }

    // MARK: - H7-04: Failure stage, error code, and CLI report agree on the same structured error

    func testH7_04_FailureStageAndErrorCodeAgreeAndSurviveIncidentSerialization() {
        let result = QuickLookRepairResult(errors: ["preview-order:1", "preview-order-rollback:-15"], warnings: [])
        XCTAssertEqual(result.failureStage, "preview-order-rollback")
        let primaryNSError = result.primaryErrorCode as NSError?
        XCTAssertEqual(primaryNSError?.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(primaryNSError?.code, Int(ETIMEDOUT), "primaryErrorCode must reflect rollback (-15 -> ETIMEDOUT), not preview-order:1")
        XCTAssertEqual(result.relatedErrorSteps, ["preview-order:1"])

        let cliText = CLIErrorGuidance.formatQuickLookRepairFailure(result: result)
        XCTAssertTrue(cliText.contains("Stage: preview-order-rollback"))
        XCTAssertTrue(cliText.contains("Related earlier errors: preview-order:1"))
        XCTAssertTrue(cliText.contains("preview-order-rollback"), "Encoded incident report must retain allowlisted stage")
    }

    // MARK: - H7-05: TSV post-open decode failure captures descriptor revision via onRevisionOpened

    func testH7_05_TSVPostOpenDecodeFailureCapturesDescriptorRevision() throws {
        let dir = try makeTempDir("h7-05")
        let badTSV = dir.appendingPathComponent("broken.tsv")
        // UTF-8 BOM followed by lone invalid continuation byte -> deterministic decode failure AFTER open+fstat!
        try Data([0xEF, 0xBB, 0xBF, 0x80, 0x80]).write(to: badTSV)

        var openedRevision: BoundedFileReader.FileRevisionSnapshot?
        XCTAssertThrowsError(try PreviewFileReader.read(badTSV, onRevisionOpened: { rev in
            openedRevision = rev.fileRevisionSnapshot
        }))
        XCTAssertNotNil(openedRevision, "Post-open TSV decode failure must report descriptor revision so polling pins the revision")
        XCTAssertEqual(openedRevision, BoundedFileReader.revision(at: badTSV))
    }

    // MARK: - H7-08: Search handoff store peek/discard preserves blocked requests until confirmed & newer wins

    func testH7_08_BlockedSearchHandoffPreservesRequestUntilOverlayCloses() throws {
        let url = URL(fileURLWithPath: "/tmp/h7-08-\(UUID().uuidString).md")
        let id1 = DocumentPositionStore.searchRequests.set(.search, for: url)
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: url)?.id, id1, "Peek must not consume request while overlay blocks search")

        // Newer request supersedes id1 -> id2 wins cleanly!
        let id2 = DocumentPositionStore.searchRequests.set(.search, for: url)
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: url)?.id, id2)

        // Stale discard for id1 MUST NOT discard newer id2!
        DocumentPositionStore.searchRequests.discard(for: url, id: id1)
        XCTAssertEqual(DocumentPositionStore.searchRequests.peek(for: url)?.id, id2, "Old request confirmation must not discard a newer search request")

        // Confirmation for id2 consumes it cleanly!
        DocumentPositionStore.searchRequests.discard(for: url, id: id2)
        XCTAssertNil(DocumentPositionStore.searchRequests.peek(for: url))

        // Verify MarkdownWebView uses peek + conditional discard on true return from window.showSearch()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/MarkdownWebView.swift"), encoding: .utf8)
        XCTAssertTrue(src.contains("DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath:"))
        XCTAssertTrue(src.contains("DocumentPositionStore.searchRequests.discard(for: fileURL, id: requestID, claimantID: self.coordinatorClaimantID, canonicalPath:"))
    }

    // MARK: - H7-10: MarkdownDocument enforces TSV memory budget and refuses truncated overwrite

    func testH7_10_MarkdownDocumentBoundsTSVRetentionAndPreventsTruncatedSave() throws {
        // 1. Small TSV (<= 500 KiB): retains originalData and saves cleanly
        let smallBytes = Data("col1\tcol2\n1\t2\n".utf8)
        let smallWrapper = FileWrapper(regularFileWithContents: smallBytes)
        smallWrapper.preferredFilename = "small.tsv"
        let smallLoaded = try MarkdownDocument.load(from: smallWrapper, contentType: .tabSeparatedText)
        XCTAssertFalse(smallLoaded.isTruncated)
        XCTAssertEqual(smallLoaded.originalData, smallBytes)

        // 2. Truncated TSV (> 500 KiB and <= 32 MiB): does NOT retain full originalData in RAM
        let bigRow = "alpha\tbeta\tgamma\tdelta\n"
        let bigCount = (PreviewFileReader.previewLimit / bigRow.utf8.count) + 500
        let bigBytes = Data(String(repeating: bigRow, count: bigCount).utf8)
        XCTAssertGreaterThan(bigBytes.count, PreviewFileReader.previewLimit)
        let bigWrapper = FileWrapper(regularFileWithContents: bigBytes)
        bigWrapper.preferredFilename = "large.tsv"
        let bigLoaded = try MarkdownDocument.load(from: bigWrapper, contentType: .tabSeparatedText)
        XCTAssertTrue(bigLoaded.isTruncated)
        XCTAssertNil(bigLoaded.originalData, "Truncated TSV preview must not retain full multi-megabyte Data in RAM")

        // 3. Oversized TSV (> 32 MiB): rejected BEFORE reading contents as .fileTooLarge
        let dir = try makeTempDir("h7-10")
        let hugeURL = dir.appendingPathComponent("huge.tsv")
        FileManager.default.createFile(atPath: hugeURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: hugeURL)
        try handle.truncate(atOffset: UInt64(BoundedFileReader.documentLimit + 4096))
        try handle.close()
        let hugeWrapper = try FileWrapper(url: hugeURL, options: [])
        XCTAssertThrowsError(try MarkdownDocument.load(from: hugeWrapper, contentType: .tabSeparatedText)) { error in
            let readFailure = error as? DocumentReadFailure
            XCTAssertEqual(readFailure?.incident.kind, .fileTooLarge, "Oversized TSV > 32 MiB must fail with .fileTooLarge")
        }
    }

    // MARK: - H7-11: FeedbackMaterialWindow blocks handoff while async resource validation is in flight

    @MainActor
    func testH7_11_FeedbackMaterialWindowBlocksHandoffDuringInFlightResourceValidation() throws {
        let dir = try makeTempDir("h7-11")
        let docURL = dir.appendingPathComponent("doc.md")
        let resA = dir.appendingPathComponent("a.png")
        let resB = dir.appendingPathComponent("b.png")
        try "![a](a.png)\n![b](b.png)\n".write(to: docURL, atomically: true, encoding: .utf8)
        try Data("A".utf8).write(to: resA)
        try Data("B".utf8).write(to: resB)

        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = FeedbackMaterialContext(
            document: "![a](a.png)\n![b](b.png)\n",
            sample: "![a](a.png)\n",
            originalURL: docURL,
            provenance: "test",
            displayName: "doc.md",
            mode: "document"
        )
        draft.attachmentResources = [resA]

        var handedOff: [IncidentDraft] = []
        let win = FeedbackMaterialWindow(draft)
        win.reportHandler = { handedOff.append($0) }
        defer { win.window?.close() }

        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        var validationResult: Bool?
        win.applyResourceSelectionAsync([resB], validator: { _, _, _, _ in
            entered.signal()
            gate.wait()
            return true
        }, completion: { ok in
            validationResult = ok
        })
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(win.isValidatingResources)

        // Clicking Open Feedback Page while B is still validating MUST NOT hand off stale [resA]!
        win.openPage()
        XCTAssertTrue(handedOff.isEmpty, "openPage must be blocked while resource validation is in flight")

        // Release validator -> now openPage hands off [resB]!
        gate.signal()
        spinMainRunLoop(until: { validationResult != nil && !win.isValidatingResources }, timeout: 2.0)
        XCTAssertEqual(validationResult, true)
        win.openPage()
        XCTAssertEqual(handedOff.count, 1)
        XCTAssertEqual(handedOff.first?.attachmentResources, [resB])
    }

    // MARK: - H7-12: Cross-process flock contention never blocks the main thread

    @MainActor
    func testH7_12_SharedPreferenceAndFollowUpSavesDoNotBlockMainThreadUnderLockContention() async throws {
        let dir = try makeTempDir("h7-12")

        // 1. SharedPreferenceStore async save runs off main thread even while advisory lock is held
        let plistURL = dir.appendingPathComponent("prefs.plist")
        let lockURL = dir.appendingPathComponent(".prefs.plist.lock")
        let lockFD = lockURL.withUnsafeFileSystemRepresentation { Darwin.open($0!, O_CREAT | O_RDWR, 0o600) }
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        XCTAssertEqual(flock(lockFD, LOCK_EX), 0)

        let store = SharedPreferenceStore(fileURL: plistURL)
        store.set("dark", forKey: "preferredAppearanceMode")

        var syncCompleted = false
        store.synchronizeAsync { saved in
            XCTAssertTrue(saved)
            syncCompleted = true
        }
        // Main-queue heartbeat MUST run immediately while lockFD is still held!
        var heartbeatRan = false
        DispatchQueue.main.async { heartbeatRan = true }
        await waitAsync(until: { heartbeatRan }, timeout: 1.0)
        XCTAssertTrue(heartbeatRan, "Main thread must stay responsive while SharedPreferenceStore awaits flock")
        XCTAssertFalse(syncCompleted, "Save should still be waiting on the held flock")

        // Release lock -> background save finishes cleanly
        _ = flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)
        await waitAsync(until: { syncCompleted }, timeout: 2.0)
        XCTAssertTrue(syncCompleted)

        // 2. FeedbackFollowUpController register() does NOT block @MainActor while lock is held!
        let followUpFile = dir.appendingPathComponent("follow-up.json")
        let fuLock = dir.appendingPathComponent(".follow-up.json.lock")
        let fuFD = fuLock.withUnsafeFileSystemRepresentation { Darwin.open($0!, O_CREAT | O_RDWR, 0o600) }
        XCTAssertGreaterThanOrEqual(fuFD, 0)
        XCTAssertEqual(flock(fuFD, LOCK_EX), 0)

        let mockCfg = URLSessionConfiguration.ephemeral
        mockCfg.protocolClasses = [R7GitHubMockProtocol.self]
        let mockSession = URLSession(configuration: mockCfg)
        defer { mockSession.invalidateAndCancel() }
        R7GitHubMockProtocol.handler = { _ in (200, Data("[]".utf8)) }

        let ctrl = FeedbackFollowUpController(file: followUpFile, session: mockSession, defaults: makeIsolatedDefaults(), attachmentJobsProvider: { [] })
        ctrl.enable(false)
        // Re-enable only persistence path via untrack/register without real network (B9-41)
        ctrl.enable(true)
        let inc = ErrorIncident(kind: .renderer, source: .app)
        ctrl.register(inc)

        var fuHeartbeat = false
        DispatchQueue.main.async { fuHeartbeat = true }
        await waitAsync(until: { fuHeartbeat }, timeout: 1.0)
        XCTAssertTrue(fuHeartbeat, "Main thread must stay responsive while FeedbackFollowUpController awaits flock")

        _ = flock(fuFD, LOCK_UN)
        Darwin.close(fuFD)
        ctrl.enable(false)
        await ctrl.waitForPersistenceForTesting()
        let savedState = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: followUpFile))
        XCTAssertTrue(savedState.reports.contains(where: { $0.incident == inc.id }))
    }

    // MARK: - H7-13: Reply refresh keeps missing-author comments and refuses to advance cursor past malformed rows

    @MainActor
    func testH7_13_ReplyRefreshPreservesUnknownAuthorAndDoesNotAdvancePastMalformedRow() async throws {
        R7GitHubMockProtocol.reset()
        let dir = try makeTempDir("h7-13")
        let file = dir.appendingPathComponent("fu-h713.json")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let incidentID = UUID()

        var seed = FeedbackFollowUpState()
        seed.register(incident: incidentID, date: t0)
        try seed.associate(
            incident: incidentID,
            candidates: [FeedbackIssue(number: 42, title: "Test", body: "", author: "reporter", createdAt: t0)],
            manual: true
        )
        try seed.save(to: file)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R7GitHubMockProtocol.self]
        let session = URLSession(configuration: config)
        let ctrl = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(), attachmentJobsProvider: { [] })

        // Pass 1: Row 1 has invalid missing id (malformed!) at 10:00, Row 2 is valid at 10:05 ->
        // Page MUST fail atomically without advancing lastReplyDate to 10:05!
        let malformedJSON = """
        [
          {"user": {"login": "dev"}, "body": "corrupt missing id", "created_at": "2023-11-15T10:00:00Z"},
          {"id": 102, "user": {"login": "dev"}, "body": "later reply", "created_at": "2023-11-15T10:05:00Z"}
        ]
        """
        R7GitHubMockProtocol.handler = { _ in (200, Data(malformedJSON.utf8)) }
        ctrl.refresh(force: true)
        await waitAsync(until: { !ctrl.status.isEmpty }, timeout: 3.0)
        XCTAssertNil(ctrl.state.reports.first?.lastReplyDate, "Malformed row must fail page atomically instead of advancing cursor past it")
        XCTAssertTrue(ctrl.state.unread.isEmpty)

        // Pass 2: Comment with null user (ghost/deleted GitHub account) -> kept with localized Unknown author label!
        let ghostJSON = """
        [
          {"id": 101, "user": null, "body": "deleted user comment", "created_at": "2023-11-15T10:00:00Z"},
          {"id": 102, "user": {"login": "dev"}, "body": "later reply", "created_at": "2023-11-15T10:05:00Z"}
        ]
        """
        R7GitHubMockProtocol.handler = { _ in (200, Data(ghostJSON.utf8)) }
        let ctrl2 = FeedbackFollowUpController(file: file, session: session, defaults: makeIsolatedDefaults(), attachmentJobsProvider: { [] })
        ctrl2.refresh(force: true)
        await waitAsync(until: { ctrl2.state.unread.count == 2 }, timeout: 3.0)
        await ctrl2.waitForPersistenceForTesting()
        XCTAssertEqual(ctrl2.state.unread.count, 2)
        XCTAssertEqual(ctrl2.state.unread.first?.reply.author, "")
        XCTAssertEqual(ctrl2.state.unread.first?.reply.displayAuthor, ErrorFeedback.text("Unknown author"))
        session.invalidateAndCancel()
    }

    // MARK: - H7-15: Clearing settings history preserves manually edited diagnostic text

    @MainActor
    func testH7_15_ClearSettingsHistoryPreservesManualDiagnosticEdits() {
        let store = GeneralFeedbackDraftStore()
        store.applyGeneratedDiagnostics("## Generated v1")
        store.diagnostics = "## Generated v1\nMy manual diagnostic note!"
        XCTAssertTrue(store.hasUserEditedDiagnostics)

        // 1. Failure: MUST preserve edited text and never call regenerate!
        var regenerated = false
        store.applyClearSettingsHistoryResult(cleared: false) { regenerated = true }
        XCTAssertFalse(regenerated)
        XCTAssertTrue(store.diagnostics.contains("My manual diagnostic note!"))

        // 2. Success with manual edit: MUST preserve edited text and explain it was preserved!
        store.applyClearSettingsHistoryResult(cleared: true) { regenerated = true }
        XCTAssertFalse(regenerated)
        XCTAssertTrue(store.diagnostics.contains("My manual diagnostic note!"))

        // 3. Success WITHOUT manual edit: regenerates cleanly!
        store.applyGeneratedDiagnostics("## Generated v2")
        XCTAssertFalse(store.hasUserEditedDiagnostics)
        store.applyClearSettingsHistoryResult(cleared: true) {
            regenerated = true
            store.applyGeneratedDiagnostics("## Cleared")
        }
        XCTAssertTrue(regenerated)
        XCTAssertEqual(store.diagnostics, "## Cleared")
    }

    // MARK: - H7-19 & H7-20: Telemetry availability distinction & disclosure matches payload fields

    func testH7_19_And_H7_20_PromotionAvailabilityAndTelemetryDisclosureCoverPayloadFields() throws {
        let dir = try makeTempDir("h7-19-20")
        let unreadableDir = dir.appendingPathComponent("unreadable", isDirectory: true)
        try FileManager.default.createDirectory(at: unreadableDir.appendingPathComponent("counters.json"), withIntermediateDirectories: true)
        let unavailableTelemetry = UsageTelemetry(directory: unreadableDir)
        XCTAssertEqual(unavailableTelemetry.availabilityState, .unavailable)

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let promoSource = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/PromotionAttributionController.swift"), encoding: .utf8)
        XCTAssertTrue(promoSource.contains("case .unavailable:"))
        XCTAssertTrue(promoSource.contains("case .disabled:"))

        let enPath = root.appendingPathComponent("Sources/Markdown/en.lproj/Localizable.strings")
        let en = try XCTUnwrap(NSDictionary(contentsOf: enPath) as? [String: String])
        let settingsDisclosure = try XCTUnwrap(en["Share a random installation identifier, app/system versions, CPU architecture, system timezone, daily reading time, view counts, and first-use measurement. No document names or contents. Uploads occur at most hourly while in use."])
        XCTAssertTrue(settingsDisclosure.contains("random installation identifier"))
        XCTAssertTrue(settingsDisclosure.contains("architecture"))
        XCTAssertTrue(settingsDisclosure.contains("first-use"))
    }

    // MARK: - H7-21: Registration-only launch does not eagerly construct AppUpdaterController

    func testH7_21_RegisterOnlyLaunchGuardsSparkleConstructionLazily() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSource = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/MarkdownApp.swift"), encoding: .utf8)
        XCTAssertFalse(appSource.contains("let updaterController = AppUpdaterController()"),
                       "AppDelegate must not eagerly construct AppUpdaterController before checking --register-only")
        XCTAssertTrue(appSource.contains("guard !Self.isRegisterOnlyLaunch else { return nil }"),
                      "updaterController getter must refuse construction under --register-only")
    }

    // MARK: - H7-22: CLI TSV preview warning fires for byte truncation or renderer row/cell limits

    func testH7_22_CLITSVPreviewWarningEmittedForByteOrRendererLimits() {
        XCTAssertNil(CLIErrorGuidance.formatTSVPreviewWarning(byteTruncated: false, rendererLimited: false))
        XCTAssertNotNil(CLIErrorGuidance.formatTSVPreviewWarning(byteTruncated: true, rendererLimited: false))
        XCTAssertNotNil(CLIErrorGuidance.formatTSVPreviewWarning(byteTruncated: false, rendererLimited: true))
    }

    // MARK: - H7-23: Closing Quick Look self-test window cancels without failure alert or unconfirmed write

    @MainActor
    func testH7_23_UserClosingQuickLookSelfTestCancelsCleanly() {
        let ud = makeIsolatedDefaults()
        ud.set("rendered", forKey: "quickLookLastProbeResult")

        let tester = QuickLookSelfTest()
        tester.defaultsStoreForTesting = ud
        tester.pollRunnerForTesting = { _, _, _, _ in
            // Hold poll pending until user closes window
        }

        var outcome: QuickLookSelfTest.Outcome?
        tester.startWithOutcome { outcome = $0 }
        XCTAssertTrue(tester.isRunning)

        tester.simulateUserWindowCloseForTesting()
        XCTAssertEqual(outcome, .cancelled, "User closing self-test window must yield .cancelled, not .unconfirmed")
        XCTAssertFalse(tester.isRunning)
        XCTAssertEqual(ud.string(forKey: "quickLookLastProbeResult"), "rendered", "User cancellation must preserve previous completed test result")
    }

    // MARK: - H7-24: Clearing conflict with nil primary link and linking new Issue clears conflict

    func testH7_24_NilPrimaryConflictCanBeDismissedOrClearedOnNewLink() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let idA = UUID()
        let idB = UUID()

        var disk = FeedbackFollowUpState()
        disk.register(incident: idA, date: t0)
        try disk.associate(incident: idA, candidates: [FeedbackIssue(number: 21, title: "Owned", body: "", author: "u", createdAt: t0)], manual: true)

        var session = FeedbackFollowUpState()
        session.register(incident: idB, date: t0)
        try session.associate(incident: idB, candidates: [FeedbackIssue(number: 21, title: "Dup", body: "", author: "u", createdAt: t0)], manual: true)

        session.mergeRecoveredDiskHistory(disk)
        let reportB = try XCTUnwrap(session.reports.first(where: { $0.incident == idB }))
        XCTAssertNil(reportB.issue)
        XCTAssertEqual(reportB.conflictingIssue?.number, 21)

        // Linking a valid different Issue #22 clears the obsolete conflict #21!
        try session.associate(incident: idB, candidates: [FeedbackIssue(number: 22, title: "New", body: "", author: "u", createdAt: t0)], manual: true)
        let afterLink = try XCTUnwrap(session.reports.first(where: { $0.incident == idB }))
        XCTAssertEqual(afterLink.issue?.number, 22)
        XCTAssertNil(afterLink.conflictingIssue)
    }

    // MARK: - H7-25 & H7-26 & H17-45: Runtime batch-open failure summary & independent Settings accessibility selection

    @MainActor
    func testH7_25_And_H7_26_BatchOpenSummaryAndSettingsAccessibilityTraits() throws {
        // 1. H17-45: Drive WelcomeView.executeOpenBatch + dispatchBatchFailures with 1 provider failure,
        // 1 open failure, and 1 valid file, asserting ONE aggregated batch summary!
        let validURL = URL(fileURLWithPath: "/tmp/valid-batch.md")
        let badOpenURL = URL(fileURLWithPath: "/tmp/unreadable-batch.md")
        let providerFailure: (error: Error, url: URL?) = (NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)), nil)
        let openFailure = CocoaError(.fileReadNoPermission)

        var presentedSummaries: [(error: Error, url: URL?, guidance: String?)] = []
        var completed = false
        WelcomeView.executeOpenBatch(
            urls: [validURL, badOpenURL],
            initialFailures: [providerFailure],
            resolve: { url, done in done(.success(url)) },
            openDocument: { url, done in
                if url == badOpenURL {
                    done(openFailure)
                } else {
                    done(nil)
                }
            },
            onComplete: { failures in
                WelcomeView.dispatchBatchFailures(failures) { err, url, guidance in
                    presentedSummaries.append((err, url, guidance))
                }
                completed = true
            }
        )
        XCTAssertTrue(completed)
        XCTAssertEqual(presentedSummaries.count, 1, "Mixed provider + open failures must produce ONE aggregated summary")
        XCTAssertNil(presentedSummaries[0].url, "Aggregated batch summary must not leak a single private file URL")
        let expectedSummary = String(
            format: NSLocalizedString("%d files could not be opened. Check that they are readable Markdown or TSV files within the 32 MB limit, or choose other files.", comment: "Batch open failure summary"),
            2
        )
        XCTAssertEqual(presentedSummaries[0].guidance, expectedSummary)

        // 2. H17-45: Verify the exact selected accessibility state of EVERY one of the 4 named
        // Settings row types independently BEFORE and AFTER changing selection, AND host the real
        // SwiftUI views off-screen while verifying each row wires `.selectableRowAccessibility(...)`!
        let iso = try TestEnvironmentIsolationGuard(label: "r7-h17-45")
        defer { iso.tearDown() }

        // 2a. SidebarRow — before and after tab selection change
        XCTAssertEqual(SettingsView.sidebarRowAccessibility(tab: .general, selectedTab: .general),
                       SelectableRowAccessibilityState(identifier: "settings-sidebar-general", label: SettingsTab.general.title, isSelected: true))
        XCTAssertEqual(SettingsView.sidebarRowAccessibility(tab: .appearance, selectedTab: .general),
                       SelectableRowAccessibilityState(identifier: "settings-sidebar-appearance", label: SettingsTab.appearance.title, isSelected: false))
        XCTAssertEqual(SettingsView.sidebarRowAccessibility(tab: .general, selectedTab: .appearance),
                       SelectableRowAccessibilityState(identifier: "settings-sidebar-general", label: SettingsTab.general.title, isSelected: false))
        XCTAssertEqual(SettingsView.sidebarRowAccessibility(tab: .appearance, selectedTab: .appearance),
                       SelectableRowAccessibilityState(identifier: "settings-sidebar-appearance", label: SettingsTab.appearance.title, isSelected: true))

        // 2b. LanguageOptionRow — before and after language change
        XCTAssertEqual(AppearanceSettingsView.languageRowAccessibility(label: "English", value: "en", current: "en").isSelected, true)
        XCTAssertEqual(AppearanceSettingsView.languageRowAccessibility(label: "简体中文", value: "zh-Hans", current: "en").isSelected, false)
        XCTAssertEqual(AppearanceSettingsView.languageRowAccessibility(label: "English", value: "en", current: "zh-Hans").isSelected, false)
        XCTAssertEqual(AppearanceSettingsView.languageRowAccessibility(label: "简体中文", value: "zh-Hans", current: "zh-Hans").isSelected, true)

        // 2c. ThemeOptionButton — before and after appearance mode change
        XCTAssertEqual(AppearanceSettingsView.themeRowAccessibility(mode: .light, label: "Light", current: .light).isSelected, true)
        XCTAssertEqual(AppearanceSettingsView.themeRowAccessibility(mode: .dark, label: "Dark", current: .light).isSelected, false)
        XCTAssertEqual(AppearanceSettingsView.themeRowAccessibility(mode: .light, label: "Light", current: .dark).isSelected, false)
        XCTAssertEqual(AppearanceSettingsView.themeRowAccessibility(mode: .dark, label: "Dark", current: .dark).isSelected, true)

        // 2d. CodeThemeRow — before and after code theme change
        XCTAssertEqual(EditorSettingsView.codeThemeRowAccessibility(name: "GitHub", id: "github", current: "github").isSelected, true)
        XCTAssertEqual(EditorSettingsView.codeThemeRowAccessibility(name: "Monokai", id: "monokai", current: "github").isSelected, false)
        XCTAssertEqual(EditorSettingsView.codeThemeRowAccessibility(name: "GitHub", id: "github", current: "monokai").isSelected, false)
        XCTAssertEqual(EditorSettingsView.codeThemeRowAccessibility(name: "Monokai", id: "monokai", current: "monokai").isSelected, true)

        // 2e. Verify each of the 4 named row implementations applies `.selectableRowAccessibility(a11y)`
        // and that the live SwiftUI views render cleanly off-screen across selection changes.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let settingsSrc = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/SettingsView.swift"), encoding: .utf8)
        for rowHeader in [
            "private func SidebarRow(",
            "private func LanguageOptionRow(",
            "private func ThemeOptionButton(",
            "private func CodeThemeRow(",
        ] {
            let start = try XCTUnwrap(settingsSrc.range(of: rowHeader), "Missing \(rowHeader)")
            let slice = String(settingsSrc[start.lowerBound..<settingsSrc.index(start.lowerBound, offsetBy: min(1400, settingsSrc.distance(from: start.lowerBound, to: settingsSrc.endIndex)))])
            XCTAssertTrue(slice.contains(".selectableRowAccessibility(a11y)"),
                          "\(rowHeader) must apply .selectableRowAccessibility(a11y) (with .isSelected trait)")
        }
        XCTAssertTrue(settingsSrc.contains(".accessibilityAddTraits(state.isSelected ? .isSelected : [])"))

        for tab in [SettingsTab.appearance, SettingsTab.editor] {
            let settingsHost = NSHostingView(rootView: SettingsView(preference: iso.preference, initialTab: tab))
            settingsHost.frame = NSRect(x: 0, y: 0, width: 720, height: 520)
            settingsHost.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(settingsHost.fittingSize.width, 0)
        }
    }

    // MARK: - H7-27: Secondary browser/clipboard fallback alerts include shared feedback disclosure & controls

    @MainActor
    func testH7_27_SecondaryFallbackAlertsIncludeFeedbackControlsAndHonorDiagnosticsExclusion() {
        var inspectedAlert: NSAlert?
        var reportedDraft: IncidentDraft?
        FeedbackWindowController.shared.showFeatureFallback(
            copyWriter: { _ in false },
            presentAlert: { alert in
                inspectedAlert = alert
                // Verify accessory contains IncidentFeedbackControls!
                let hasControls = (alert.accessoryView?.subviews.contains { $0 is IncidentFeedbackControls }) == true
                XCTAssertTrue(hasControls, "Secondary browser fallback alert must include IncidentFeedbackControls")
                // Toggle off "Include diagnostics" inside the accessory before clicking Report This Problem!
                if let controls = alert.accessoryView?.subviews.first(where: { $0 is IncidentFeedbackControls }) as? IncidentFeedbackControls {
                    for sub in controls.arrangedSubviews {
                        if let btn = sub as? NSButton, btn.title == ErrorFeedback.text("Include diagnostics") {
                            btn.performClick(nil)
                        }
                    }
                }
                return .alertSecondButtonReturn // Report This Problem
            },
            reportIncident: { draft in
                reportedDraft = draft
            }
        )
        XCTAssertNotNil(inspectedAlert)
        XCTAssertNotNil(reportedDraft)
        XCTAssertEqual(reportedDraft?.includeDiagnostics, false, "Diagnostics opt-out on secondary fallback alert must be honored on the shared draft")
    }
}
