import AppKit
import Foundation
import WebKit
import XCTest

private final class Round6RecordingURLProtocol: URLProtocol {
    static var requestCount = 0
    static var statusCode = 500
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requestCount += 1
        let resp = HTTPURLResponse(url: request.url!, statusCode: Self.statusCode, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Regression suite for Round 6 Codex Slice 2 & shared-core findings
/// (S2-01..S2-13, H6-04, H6-06, H6-07, H6-08, H6-09, H6-10, H6-15, H6-16, H6-17, H6-21, P2-16).
final class Round6SharedAndQuickLookTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var savedAttachmentJobsDir: URL?
    private var savedAttachmentStagingDir: URL?
    private var savedErrorPrefProvider: (() -> AppearancePreference)!
    private var savedQLPrefProvider: (() -> AppearancePreference)!
    private var savedQLLocBootstrap: ((String) -> Void)!
    private var savedNativeWebPrefProvider: (() -> AppearancePreference)!
    private var isolatedDefaultsNames: [String] = []

    override func setUp() {
        super.setUp()
        savedAttachmentJobsDir = FeedbackAttachmentJob.directoryOverride
        savedAttachmentStagingDir = IncidentDraft.attachmentDirectoryOverride
        savedErrorPrefProvider = ErrorFeedback.preferenceProvider
        savedQLPrefProvider = PreviewViewController.defaultAppearancePreferencesProvider
        savedQLLocBootstrap = PreviewViewController.localizationBootstrapper
        savedNativeWebPrefProvider = NativeMagnifyingWebView.defaultAppearancePreferencesProvider

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r6-shared-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        tempDirs.append(root)
        FeedbackAttachmentJob.directoryOverride = root.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = root.appendingPathComponent("staging", isDirectory: true)

        let pref = makeIsolatedPreference(in: root)
        ErrorFeedback.preferenceProvider = { pref }
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        NativeMagnifyingWebView.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
    }

    override func tearDown() {
        FeedbackAttachmentJob.directoryOverride = savedAttachmentJobsDir
        IncidentDraft.attachmentDirectoryOverride = savedAttachmentStagingDir
        ErrorFeedback.preferenceProvider = savedErrorPrefProvider
        PreviewViewController.defaultAppearancePreferencesProvider = savedQLPrefProvider
        PreviewViewController.localizationBootstrapper = savedQLLocBootstrap
        NativeMagnifyingWebView.defaultAppearancePreferencesProvider = savedNativeWebPrefProvider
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

    private func makeIsolatedPreference(in root: URL) -> AppearancePreference {
        let suiteName = "com.fluxmarkdown.test.r6.\(UUID().uuidString)"
        isolatedDefaultsNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = SharedPreferenceStore(
            fileURL: root.appendingPathComponent("shared-prefs-\(UUID().uuidString).plist")
        )
        return AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false, history: nil, reportSaveFailures: false)
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r6-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func spinMainRunLoop(until predicate: () -> Bool, timeout: TimeInterval = 5.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: - S2-02: Pure-CR O(N) scanning and periodic cancellation

    func testS2_02_PureCRShortLinesScanInLinearTimeAndHonorCancellation() throws {
        let lineCount = 60_000
        let crData = Data(repeating: 0, count: lineCount * 2).withUnsafeBytes { _ -> Data in
            var bytes = [UInt8]()
            bytes.reserveCapacity(lineCount * 2)
            for _ in 0..<lineCount {
                bytes.append(0x61) // 'a'
                bytes.append(0x0D) // '\r'
            }
            return Data(bytes)
        }

        let start = CFAbsoluteTimeGetCurrent()
        var scanner = MarkdownLineScanner()
        var seenLines = 0
        _ = crData.withUnsafeBytes { raw in
            scanner.feedWithSnapshot(raw) { state, _ in
                seenLines = state.line
                return false
            }
        }
        _ = scanner.finishWithSnapshot { state, _ in
            seenLines = state.line
            return false
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(seenLines, lineCount)
        // Strict O(N) should take a few milliseconds (previously quadratic, hundreds of ms to tens of seconds).
        XCTAssertLessThan(elapsed, 0.5, "Pure-CR scan must stay strictly linear O(N), took \(elapsed)s")

        // Verify periodic cancellation stops promptly mid-chunk.
        var cancelChecks = 0
        var cancelledScanner = MarkdownLineScanner()
        let stopped = crData.withUnsafeBytes { raw in
            cancelledScanner.feedWithSnapshot(raw, shouldCancel: {
                cancelChecks += 1
                return cancelChecks >= 2
            }) { _, _ in false }
        }
        XCTAssertTrue(stopped)
        XCTAssertLessThan(cancelledScanner.line, lineCount)
    }

    // MARK: - S2-06: UTF-8 BOM at offset 0 preserves opening code fence

    func testS2_06_UTF8BOMPreservesLeadingCodeFenceAndExactByteOffsets() throws {
        let w = PreviewFileReader.previewLimit
        let tail = "print(2)\n```\n\nAfter\n"
        let filler = String(repeating: "a", count: w - tail.utf8.count - 1)
        let body = "```swift\nprint(1)\n" + filler + "\n\n" + tail

        let dir = try makeTempDir("bom")
        let plainURL = dir.appendingPathComponent("plain.md")
        let bomURL = dir.appendingPathComponent("bom.md")
        try Data(body.utf8).write(to: plainURL)
        try Data(("\u{FEFF}" + body).utf8).write(to: bomURL)

        let plainSnap = try PreviewFileReader.readTail(plainURL, window: w)
        let bomSnap = try PreviewFileReader.readTail(bomURL, window: w)

        XCTAssertEqual(plainSnap.content, "After\n")
        XCTAssertEqual(bomSnap.content, "After\n")
        XCTAssertEqual(bomSnap.startLine, plainSnap.startLine)
        XCTAssertEqual(bomSnap.startByte, plainSnap.startByte + 3)
    }

    // MARK: - S2-01 / H6-04 / H6-15: Replacing restored document A with B blocks submit while B loads & resets sharing

    func testS2_01_H6_04_H6_15_ReplacingRestoredDocumentBlocksSubmitDuringAsyncReadAndResetsPublicSharing() throws {
        let dir = try makeTempDir("replace-race")
        let docBURL = dir.appendingPathComponent("docB.md")
        try "Document B body".write(to: docBURL, atomically: true, encoding: .utf8)

        // Stage a persisted job for Document A with public sharing enabled.
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draftA = IncidentDraft(incident)
        draftA.materialContext = .captured(document: "Document A body", url: dir.appendingPathComponent("docA.md"), first: nil, last: nil)
        draftA.includeDocument = true
        draftA.shareAttachment = true
        draftA.notes = "Notes A"
        let zipA = try draftA.prepareDocumentAttachment()
        let jobA = try FeedbackAttachmentJob.prepare(draftA, zip: zipA, expectedZipSHA256: draftA.attachmentZipSHA256)

        // Reopen as restored draft from persisted job A.
        let restored = jobA.draft()
        XCTAssertTrue(restored.restoredUpload)
        XCTAssertTrue(restored.shareAttachment)

        var openFeedbackCalls = 0
        Round6RecordingURLProtocol.requestCount = 0
        Round6RecordingURLProtocol.statusCode = 500
        let uploadGate = DispatchSemaphore(value: 0)
        let readerEntered = DispatchSemaphore(value: 0)

        let window = IncidentReportWindow(draft: restored)
        window.openFeedback = { _ in openFeedbackCalls += 1 }
        window.attachmentClient = {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Round6RecordingURLProtocol.self]
            return FeedbackAttachmentClient(configuration: config)
        }
        window.documentReaderForTesting = { url in
            readerEntered.signal()
            _ = uploadGate.wait(timeout: .now() + 5)
            return try FeedbackReproduction.document(url)
        }

        // Start async replacement with Document B, wait until background read is in flight.
        window.beginChooseDocumentForTesting(docBURL)
        XCTAssertEqual(readerEntered.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(window.isReplacingDocumentForTesting)
        XCTAssertFalse(window.isSubmitEnabledForTesting, "Submit must be disabled while replacement document B is still reading")
        XCTAssertFalse(window.shareAttachmentStateForTesting, "H6-15: Public sharing checkbox must reset immediately on replacement")
        XCTAssertFalse(restored.shareAttachment)

        // Attempting to click Submit while B is still reading must NEVER upload A or open feedback!
        window.clickSubmitForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(Round6RecordingURLProtocol.requestCount, 0)
        XCTAssertEqual(openFeedbackCalls, 0)

        // Release B read and verify B commits cleanly with private default sharing.
        uploadGate.signal()
        spinMainRunLoop(until: { !window.isReplacingDocumentForTesting && !window.isPreparingForTesting })
        XCTAssertEqual(restored.materialContext?.document, "Document B body")
        XCTAssertFalse(restored.shareAttachment, "H6-15: Replacement document B must default to private sharing")
        XCTAssertNil(restored.uploadedAttachment)
        XCTAssertNil(restored.uploadedAttachmentReference)
        XCTAssertEqual(Round6RecordingURLProtocol.requestCount, 0)
        window.close()
    }

    // MARK: - H6-06: Corrupt/unreadable delete button cannot blindly delete a later replacement job B

    func testH6_06_UnkeyedCorruptDeleteCannotDeleteReplacementJobB() throws {
        let jobsRoot = try XCTUnwrap(FeedbackAttachmentJob.directoryOverride)
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let folder = jobsRoot.appendingPathComponent(incident.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not-valid-json".utf8).write(to: folder.appendingPathComponent("job.json"))

        let draft = IncidentDraft(incident)
        let window = IncidentReportWindow(draft: draft)
        // Window saw corrupt metadata at open time (displayedDeleteJobKey == nil, corrupt == true).

        // Replace corrupt folder with a valid replacement job B under the same incident ID.
        try FileManager.default.removeItem(at: folder)
        let draftB = IncidentDraft(incident)
        draftB.materialContext = .captured(document: "Replacement B", url: nil, first: nil, last: nil)
        draftB.includeDocument = true
        let zipB = try draftB.prepareDocumentAttachment()
        let jobB = try FeedbackAttachmentJob.prepare(draftB, zip: zipB, expectedZipSHA256: draftB.attachmentZipSHA256)

        // Clicking Delete on the stale corrupt-bound window must NOT delete jobB; it must rebind & stop.
        window.clickDeleteForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let persisted = try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id)
        XCTAssertEqual(persisted?.key, jobB.key, "Valid replacement job B must survive stale unkeyed corrupt Delete click")
        window.close()
    }

    // MARK: - H6-07: Revoking a staged job prevents an in-flight prepare from recreating .staged on disk

    func testH6_07_RevokePreventsInFlightCoordinatorPrepareFromResurrectingStagedJob() async throws {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = .captured(document: "Sensitive doc", url: nil, first: nil, last: nil)
        draft.includeDocument = true
        let zip = try draft.prepareDocumentAttachment()
        let sha = try XCTUnwrap(draft.attachmentZipSHA256)

        let job = try FeedbackAttachmentJob.prepare(draft, zip: zip, expectedZipSHA256: sha)
        let revGenBeforeDelete = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id)

        Round6RecordingURLProtocol.requestCount = 0
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Round6RecordingURLProtocol.self]
        let client = FeedbackAttachmentClient(configuration: config)
        let outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: incident.id,
            expectedKey: job.key,
            client: client
        )
        XCTAssertEqual(outcome, .localDiscarded)
        XCTAssertEqual(Round6RecordingURLProtocol.requestCount, 0, "No network request expected for local staged discard")

        // Stale prepare with old revocation generation must abort without resurrecting the folder!
        do {
            _ = try await FeedbackAttachmentCoordinator.shared.prepare(
                draft,
                zip: zip,
                expectedZipSHA256: sha,
                expectedRevocationGeneration: revGenBeforeDelete
            )
            XCTFail("Expected stale prepare to abort after revocation")
        } catch {
            // Expected FeedbackAttachmentError.busy
        }
        let reloaded = try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id)
        XCTAssertNil(reloaded, "Revoked draft must never be resurrected on disk")
    }

    // MARK: - H6-16: Reopening cached draft with existing .uncertain job reuses exact persisted ZIP & SHA-256

    func testH6_16_ReopenedUncertainDraftReusesPersistedZIPWithoutSHA256Mismatch() throws {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.materialContext = .captured(document: "Exact content", url: nil, first: nil, last: nil)
        draft.includeDocument = true
        draft.notes = "Retry notes"
        let zip = try draft.prepareDocumentAttachment()
        let job = try FeedbackAttachmentJob.prepare(draft, zip: zip, expectedZipSHA256: draft.attachmentZipSHA256)

        // Mark job as .uncertain (simulating 503 failure).
        _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: incident.id, expectedKey: job.key) { current in
            current.uploadState = .uncertain
            return true
        }

        // Reopen window from cached draft where `restoredUpload` is false (not restored from disk!).
        draft.restoredUpload = false
        draft.attachmentURL = nil
        draft.attachmentZipSHA256 = nil
        let window = IncidentReportWindow(draft: draft)
        spinMainRunLoop(until: { !window.isPreparingForTesting })

        XCTAssertEqual(draft.attachmentURL?.standardizedFileURL, job.zip.standardizedFileURL)
        XCTAssertEqual(draft.attachmentZipSHA256, job.zipSHA256)
        XCTAssertTrue(window.isSubmitEnabledForTesting)
        window.close()
    }

    // MARK: - H6-21: Truncated prefilled feedback URL keeps Copy Report & Save Report visible even on success

    func testH6_21_TruncatedNotesKeepCopyAndSaveActionsVisibleWithoutBrowserFailure() {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.notes = String(repeating: "x", count: 700)
        let window = IncidentReportWindow(draft: draft)
        window.updateStatus(failed: false)
        XCTAssertFalse(window.isFailureActionsHiddenForTesting, "Copy/Save report actions must stay visible when prefilled GitHub URL truncates notes")
        window.close()
    }

    // MARK: - S2-04: Post-handshake render timeout recovers cleanly and settles strictly once

    func testS2_04_PostHandshakeRenderTimeoutRecoversAndSettlesOnce() throws {
        let dir = try makeTempDir("ql-timeout")
        let mdURL = dir.appendingPathComponent("stalled.md")
        try "# Stalled Vega".write(to: mdURL, atomically: true, encoding: .utf8)

        let vc = PreviewViewController()
        vc.loadView()
        vc.renderTimeoutIntervalForTesting = 0.08
        var capturedCallback: ((Result<Any, Error>) -> Void)?
        vc.asyncScriptRunnerForTesting = { _, cb in
            capturedCallback = cb
        }

        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: mdURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 3.0)

        var outcomes: [QuickLookReloadOutcome] = []
        let failExp = expectation(description: "timeout failure")
        vc.renderCurrentModeForTesting { outcome in
            outcomes.append(outcome)
            failExp.fulfill()
        }
        wait(for: [failExp], timeout: 2.0)
        XCTAssertEqual(outcomes, [.failed])

        // Late success callback after timeout must be ignored (settled strictly once!).
        capturedCallback?(.success(["status": ["status": "completed"]]))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(outcomes, [.failed])
    }

    // MARK: - S2-05: Staged scope switches atomically at domCommitted

    func testS2_05_StagedScopePreservesOldFeedbackUntilDOMCommittedThenRejectsStale() {
        let registry = RendererErrorRegistry()
        let g1 = registry.beginDocument()
        XCTAssertNotNil(registry.receive([
            "action": "record", "kind": "math", "generation": g1, "id": "1"
        ]))

        // Stage G2 for same-document reload: G1 stays active until domCommitted!
        let g2 = registry.stageDocument()
        XCTAssertEqual(registry.scope.uuidString, g1)
        XCTAssertNotNil(registry.receive([
            "action": "inspect", "kind": "math", "generation": g1, "id": "1"
        ]), "G1 feedback button must remain accepted while G1 DOM is still displayed")

        // Renderer notifies domCommitted(G2): scope atomically swaps to G2.
        XCTAssertTrue(registry.commitStagedDocument(generation: g2))
        XCTAssertEqual(registry.scope.uuidString, g2)
        XCTAssertNil(registry.receive([
            "action": "inspect", "kind": "math", "generation": g1, "id": "1"
        ]), "Late stale G1 message must be rejected after G2 commits")
        XCTAssertNotNil(registry.receive([
            "action": "record", "kind": "math", "generation": g2, "id": "2"
        ]), "G2 record message must be accepted immediately on domCommitted")
    }

    // MARK: - S2-07 / S2-08 / S2-10 / S2-11: Image collector CommonMark & HTML5 attribute parity

    func testS2_07_ReferenceDefinitionBlockBoundariesMatchCommonMark() {
        let cases: [(name: String, md: String, expected: [String])] = [
            ("atx-indented-code", "![ref][y]\n\n# heading\n    [y]: fake.png\n\n[y]: real.png", ["real.png"]),
            ("hashtag-not-heading", "![ref][y]\n\n#tag\n[y]: fake.png\n\n[y]: real.png", ["real.png"]),
            ("blockquote-cannot-continue-root-def", "![ref][y]\n\n[y]:\n> fake.png\n\n[y]: real.png", ["real.png"]),
            ("indented-setext-not-underline", "![ref][id]\n\nParagraph\n    ---\n[id]: fake.png\n\n[id]: real.png", ["real.png"]),
            ("valid-quoted-def", "![ref][id]\n\n> [id]:\n> x.png", ["x.png"]),
            ("valid-setext-def", "![ref][id]\n\nTitle\n=\n[id]: x.png", ["x.png"]),
        ]
        for tc in cases {
            let dests = MarkdownImageDataCollector.extractDocumentImageDestinations(in: tc.md)
            XCTAssertEqual(dests, tc.expected, "Failed case \(tc.name): got \(dests)")
        }
    }

    func testS2_08_BackticksDoNotSpanBlocksOrRawHTMLAttributes() {
        let acrossHeadings = """
        # `one
        ![alt](x.png)
        ## two`
        """
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: acrossHeadings),
            ["x.png"]
        )

        let htmlAttrBackticks = #"<img alt="`" src="x.png" title="`">"#
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: htmlAttrBackticks),
            ["x.png"]
        )
    }

    func testS2_10_ImageTitlesDoNotEmitDecoyImagesAndRejectBlankLines() {
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: "![x](x.png '![y](y.png)')"),
            ["x.png"]
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(
                in: "![alt][ref]\n\n[ref]: a.png \"title ![decoy](other.png)\""
            ),
            ["a.png"]
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: "![x](x.png 'one\n\nmore')"),
            []
        )
        // Soft newline inside title remains valid.
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: "![x](x.png 'one\nmore')"),
            ["x.png"]
        )
    }

    func testS2_11_RawHTMLAttributesDecodeSemicolonlessNumericEntitiesWhileMarkdownKeepsLiteral() {
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: #"<img src="a&#46png">"#),
            ["a.png"]
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: #"<img src="a&#x2Epng">"#),
            ["a.png"]
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.extractDocumentImageDestinations(in: "![x](a&#46png)"),
            ["a&#46png"]
        )
    }

    // MARK: - S2-09 / H6-10 / H6-08 / H6-09: Follow-up state merge, EACCES safety, and locked atomic updates

    func testS2_09_H6_10_MergeRecoveredHistoryNeverMixesRepliesOrCursorsAcrossDifferentIssues() throws {
        let id = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        var disk = FeedbackFollowUpState()
        disk.register(incident: id, date: baseDate)
        try disk.associate(incident: id, candidates: [
            FeedbackIssue(number: 11, title: "Disk #11", body: "", author: "reporter", createdAt: baseDate)
        ], manual: true)
        disk.merge(number: 11, replies: [
            FeedbackReply(id: 100, author: "maintainer", body: "Reply to 11", createdAt: Date(timeIntervalSince1970: 1_700_000_100))
        ])

        var session = FeedbackFollowUpState()
        session.register(incident: id, date: baseDate)
        try session.associate(incident: id, candidates: [
            FeedbackIssue(number: 22, title: "Session #22", body: "", author: "reporter", createdAt: baseDate)
        ], manual: true)
        session.merge(number: 22, replies: [
            FeedbackReply(id: 200, author: "maintainer", body: "Reply to 22", createdAt: Date(timeIntervalSince1970: 1_700_005_000))
        ])

        session.mergeRecoveredDiskHistory(disk)
        let merged = try XCTUnwrap(session.reports.first(where: { $0.incident == id }))
        XCTAssertEqual(merged.issue?.number, 11)
        XCTAssertEqual(merged.conflictingIssue?.number, 22)
        XCTAssertEqual(merged.replies.map(\.id), [100], "Replies from #22 must NEVER mix into #11")
        XCTAssertEqual(merged.effectiveLastReplyDate, Date(timeIntervalSince1970: 1_700_000_100), "Cursor for #11 must NOT advance to #22's reply timestamp")
    }

    func testH6_08_H6_09_LoadIfPresentDistinguishesEACCESAndAtomicUpdatePreservesConcurrentWrites() throws {
        let dir = try makeTempDir("followup-lock")
        let fileURL = dir.appendingPathComponent("feedback-follow-up.json")

        // Missing file returns nil (ENOENT).
        XCTAssertNil(try FeedbackFollowUpState.loadIfPresent(from: fileURL))

        let idX = UUID()
        let idA = UUID()
        let idB = UUID()
        let now = Date()

        try FeedbackFollowUpState.updateAtomically(at: fileURL) { $0.register(incident: idX, date: now) }

        // Temporarily deny directory access -> loadIfPresent MUST throw (never treat EACCES as empty!).
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        XCTAssertThrowsError(try FeedbackFollowUpState.loadIfPresent(from: fileURL))

        // Restore permissions and perform two independent atomic updates -> BOTH must survive!
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try FeedbackFollowUpState.updateAtomically(at: fileURL) { $0.register(incident: idA, date: now) }
        try FeedbackFollowUpState.updateAtomically(at: fileURL) { $0.register(incident: idB, date: now) }

        let finalState = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: fileURL))
        XCTAssertEqual(Set(finalState.reports.map(\.incident)), Set([idX, idA, idB]))
    }

    // MARK: - S2-12 & H6-17: Non-oversized handoff message & fallback preserving other unresolved notices

    func testS2_12_H6_17_NonOversizedHandoffMessageAndFallbackPreservesUnresolvedReloadNotice() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        let fileURL = URL(fileURLWithPath: "/tmp/small.md")
        let imgIncident = ErrorIncident(kind: .images, source: .quicklook)

        let notice = IncidentNotice.attachDocumentHandoffFailure(to: host, incident: imgIncident, fileURL: fileURL, isOversized: false)
        let labels = allTextFields(in: notice).map(\.stringValue).joined(separator: " ")
        XCTAssertFalse(labels.contains("too large"), "Small-document handoff failure must NOT blame file size: \(labels)")
        XCTAssertTrue(labels.contains("Could not open this document in FluxMarkdown"))

        // H6-17: Mount a reload notice, then a link fallback -> closing fallback restores the reload notice!
        let host2 = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        let reloadIncident = ErrorIncident(kind: .reload, source: .app)
        let reloadNotice = IncidentNotice.attach(to: host2, incident: reloadIncident)
        let linkIncident = ErrorIncident(kind: .link, source: .app)
        IncidentNotice.fallback(in: host2, draft: IncidentDraft(linkIncident))

        XCTAssertTrue(reloadNotice.superview === host2, "Reload notice must stay mounted (hidden) behind fallback")
        XCTAssertTrue(reloadNotice.isHidden)
        let fallbackNotice = host2.subviews.compactMap { $0 as? IncidentNotice }.last
        XCTAssertNotNil(fallbackNotice)
        XCTAssertFalse(fallbackNotice === reloadNotice)
        fallbackNotice?.removeFromSuperview()
        XCTAssertFalse(reloadNotice.isHidden, "Closing feedback fallback must restore underlying reload notice")
    }

    // MARK: - S2-13: Literal '+' percent-encoded as %2B in feedback URLs

    func testS2_13_FeedbackURLsEncodeLiteralPlusAsPercent2B() throws {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let url = incident.feedbackURL(includeDiagnostics: false, notes: "C++ / A+B / a b")
        let rawQuery = try XCTUnwrap(url.query)
        XCTAssertTrue(rawQuery.contains("C%2B%2B"), "Literal + must encode as %2B: \(rawQuery)")
        XCTAssertTrue(rawQuery.contains("A%2BB"), "Literal + must encode as %2B: \(rawQuery)")
        XCTAssertFalse(rawQuery.contains("C++"))

        let bugLink = FeedbackIssueLink.bug(version: "1.0", report: nil, description: "C++ / A+B")
        let bugQuery = try XCTUnwrap(bugLink.url.query)
        XCTAssertTrue(bugQuery.contains("C%2B%2B"), "FeedbackIssueLink.bug must encode + as %2B: \(bugQuery)")
        XCTAssertTrue(bugQuery.contains("A%2BB"), "FeedbackIssueLink.bug must encode + as %2B: \(bugQuery)")
    }

    private func allTextFields(in view: NSView) -> [NSTextField] {
        var result: [NSTextField] = []
        if let tf = view as? NSTextField { result.append(tf) }
        for child in view.subviews { result.append(contentsOf: allTextFields(in: child)) }
        return result
    }
}
