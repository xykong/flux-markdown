import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class QS40AttachmentURLProtocol: URLProtocol {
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
        let result = handler?(request) ?? .success((404, Data()))
        switch result {
        case .success(let (code, data)):
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: code,
                httpVersion: nil,
                headerFields: [:]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 40 Wave R40-2 (Quick Look Extension & Shared Core: F-01..F-16).
final class Round40SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r40-shared")
        QS40AttachmentURLProtocol.setHandler(nil)
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        FeedbackAttachmentJob.beforeLegacyEmbeddedDocumentReadForTesting = nil
        FeedbackAttachmentJob.beforeRepairComponentWriteForTesting = nil
        FeedbackAttachmentJob.beforeExistingJobZipVerifyForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        QS40AttachmentURLProtocol.setHandler(nil)
        for win in openedWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        FeedbackAttachmentJob.beforeLegacyEmbeddedDocumentReadForTesting = nil
        FeedbackAttachmentJob.beforeRepairComponentWriteForTesting = nil
        FeedbackAttachmentJob.beforeExistingJobZipVerifyForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [QS40AttachmentURLProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func makeIncident(kind: FailureKind = .mermaid) -> ErrorIncident {
        ErrorIncident(
            kind: kind,
            source: .app,
            phase: .failed,
            environment: ["appVersion": "1.99.999", "macOS": "15.0"],
            settings: [:]
        )
    }

    private func makeReceipt(id: String, bytes: Data, visibility: String = "private") -> FeedbackAttachmentReceipt {
        let sha = FeedbackAttachmentClient.digest(bytes)
        return FeedbackAttachmentReceipt(
            id: id,
            url: visibility == "public" ? URL(string: "https://t.xykong.cc/feedback/files/\(id).zip") : nil,
            size: bytes.count,
            sha256: sha,
            delete_token: String(repeating: "d", count: 64),
            expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
            visibility: visibility,
            schema_version: 2
        )
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    // MARK: - F-01 (P0): Conflict rollback must not delete a second writer's in-place save

    func testF01_ConflictRollbackPreservesSecondWriterInPlaceSave() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f01", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("export.html")
        let dataA = Data("original-A-content".utf8)
        let dataB = Data("concurrent-B-rename".utf8)
        let exportBytes = Data("EXPORT-1234567890".utf8)
        let dataC = Data("WRITER-C-INPLACE!".utf8) // exact same byte length as exportBytes!
        XCTAssertEqual(exportBytes.count, dataC.count)

        try dataA.write(to: dest)
        let approvedA = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: dest))

        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
            let tmpB = dir.appendingPathComponent("tmp-b")
            try? dataB.write(to: tmpB)
            _ = try? FileManager.default.replaceItemAt(target, withItemAt: tmpB)
        }
        PrivateFileWriter.rollbackSwapHookForTesting = { _, target in
            // Writer 2 modifies `target` (our export inode) IN PLACE before rollback swap runs!
            let fd = Darwin.open(target.path, O_WRONLY)
            if fd >= 0 {
                _ = dataC.withUnsafeBytes { raw in
                    Darwin.pwrite(fd, raw.baseAddress, dataC.count, 0)
                }
                Darwin.close(fd)
            }
            return nil // let the real RENAME_SWAP run!
        }

        XCTAssertThrowsError(
            try PrivateFileWriter.writeAtomicWithExpectation(
                exportBytes,
                to: dest,
                expectation: .replaceExisting(approvedA),
                verifyWrittenBytes: true
            )
        ) { err in
            guard case .destinationChangedPreservingFile(let url, let isHidden) = (err as? DestinationPublicationError) else {
                XCTFail("Expected structured preserved conflict error, got \(err)")
                return
            }
            XCTAssertFalse(isHidden)
            XCTAssertEqual(url, PrivateFileWriter.lastPreservedConflictURLForTesting)
            XCTAssertFalse(err.localizedDescription.contains(url.path), "Diagnostics must never leak local preserved paths")
        }

        // B MUST be restored at destination, AND C MUST be preserved in a sibling conflict file!
        XCTAssertEqual(try Data(contentsOf: dest), dataB)
        let preservedURL = try XCTUnwrap(PrivateFileWriter.lastPreservedConflictURLForTesting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preservedURL.path))
        XCTAssertEqual(try Data(contentsOf: preservedURL), dataC)

        // Also test when sibling preservation fails -> staging file itself is preserved (NOT deleted)
        // and surfaced via structured error with isHiddenStaging == true (R41 F-05)!
        let dest2 = dir.appendingPathComponent("export2.html")
        try dataA.write(to: dest2)
        let approvedA2 = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: dest2))
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }
        let beforeEntries = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        var hiddenPreservedURL: URL?
        XCTAssertThrowsError(
            try PrivateFileWriter.writeAtomicWithExpectation(
                exportBytes,
                to: dest2,
                expectation: .replaceExisting(approvedA2)
            )
        ) { err in
            guard case .destinationChangedPreservingFile(let url, let isHidden) = (err as? DestinationPublicationError) else {
                XCTFail("Expected structured hidden preserved conflict error, got \(err)")
                return
            }
            XCTAssertTrue(isHidden)
            hiddenPreservedURL = url
            XCTAssertFalse(err.localizedDescription.contains(url.path))
        }
        XCTAssertEqual(try Data(contentsOf: dest2), dataB)
        let afterEntries = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        let newlyPreserved = afterEntries.subtracting(beforeEntries)
        XCTAssertEqual(newlyPreserved.count, 1)
        let survivedPath = dir.appendingPathComponent(try XCTUnwrap(newlyPreserved.first))
        XCTAssertEqual(hiddenPreservedURL, survivedPath)
        XCTAssertEqual(try Data(contentsOf: survivedPath), dataC)
    }

    // MARK: - F-02 (P1): Lost receipt conflict & 404 DELETE recheck protect live replacement R2

    func testF02_ReceiptConflictSurvivesRevisionBumpAnd404DeleteRechecksLiveReplacement() async throws {
        let incident = makeIncident()
        let zipBytes = Data("PK-fake-zip-bytes".utf8)
        let key = String(repeating: "a", count: 64)
        let r1 = makeReceipt(id: String(repeating: "1", count: 64), bytes: zipBytes)
        let r2 = makeReceipt(id: String(repeating: "2", count: 64), bytes: zipBytes)

        let jobDir = FeedbackAttachmentJob.root.appendingPathComponent(incident.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: jobDir, withIntermediateDirectories: true)
        try zipBytes.write(to: jobDir.appendingPathComponent("reproduction.zip"))
        try Data("# doc".utf8).write(to: jobDir.appendingPathComponent("document.txt"))
        let initialJob = FeedbackAttachmentJob(
            incident: incident,
            notes: "note",
            includeDiagnostics: false,
            document: "",
            displayName: "doc.md",
            fingerprint: String(repeating: "f", count: 64),
            key: key,
            receipt: r1,
            sharePublic: false,
            zipSHA256: FeedbackAttachmentClient.digest(zipBytes),
            zipSize: zipBytes.count,
            uploadState: .uploaded,
            revision: 1
        )
        try JSONEncoder().encode(initialJob).write(to: jobDir.appendingPathComponent("job.json"))

        // Part 1: During verification of R1, another writer bumps revision (markOpened) and server returns R2.
        let r2Data = try JSONEncoder().encode(r2)
        QS40AttachmentURLProtocol.setHandler { req in
            if req.httpMethod == "GET" && req.url?.path.hasSuffix("/uploads") == true {
                // Concurrently advance revision on disk before returning R2.
                _ = try? FeedbackAttachmentJob.updateMetadataCAS(
                    incident: incident.id,
                    expectedKey: key,
                    expectedRevision: 1
                ) { cur in
                    cur.opened = true
                    return true
                }
                return .success((200, r2Data))
            }
            return .success((404, Data()))
        }

        do {
            _ = try await FeedbackAttachmentCoordinator.shared.upload(
                incident: incident.id,
                expectedKey: key,
                expectedSHA256: FeedbackAttachmentClient.digest(zipBytes),
                sharePublic: false,
                client: makeClient()
            )
            XCTFail("Expected existingReceiptMismatch")
        } catch let err as FeedbackAttachmentError {
            XCTAssertEqual(err, .existingReceiptMismatch)
        }
        let persistedAfterVerify = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        XCTAssertEqual(persistedAfterVerify.receipt?.id, r2.id, "Conflict must survive benign revision bump and persist R2")
        XCTAssertEqual(persistedAfterVerify.receiptIDConflictDetected, true)

        // Part 2: Even if a stale journal still holds R1, DELETE(R1)->404 MUST recheck key,
        // discover live R2, persist conflict, keep journal intact, and return .keyMismatch!
        _ = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: incident.id,
            expectedKey: key
        ) { cur in
            cur.receipt = r1
            cur.uploadState = .uploaded
            cur.receiptIDConflictDetected = nil
            return true
        }
        var seenMethods: [String] = []
        QS40AttachmentURLProtocol.setHandler { req in
            seenMethods.append("\(req.httpMethod ?? "") \(req.url?.path ?? "")")
            if req.httpMethod == "DELETE" && req.url?.path.contains(r1.id) == true {
                return .success((404, Data()))
            }
            if req.httpMethod == "GET" && req.url?.path.hasSuffix("/uploads") == true {
                return .success((200, r2Data))
            }
            return .success((404, Data()))
        }
        let revokeOutcome = try await FeedbackAttachmentCoordinator.shared.revoke(
            incident: incident.id,
            expectedKey: key,
            client: makeClient()
        )
        XCTAssertEqual(revokeOutcome, .keyMismatch, "404 on stale R1 must NOT report serverRevoked while R2 is live")
        XCTAssertTrue(seenMethods.contains { $0.contains("DELETE") && $0.contains(r1.id) })
        XCTAssertTrue(seenMethods.contains { $0.hasPrefix("GET ") && $0.hasSuffix("/uploads") })
        let stillAlive = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        XCTAssertEqual(stillAlive.receipt?.id, r2.id)
        XCTAssertEqual(stillAlive.receiptIDConflictDetected, true)
    }

    // MARK: - F-03 (P1): Metadata update preserves inline legacy draft when document.txt is unreadable/directory

    func testF03_MetadataUpdatePreservesLegacyInlineDraftAcrossCorruptSidecarDirectoryAndReadFailure() async throws {
        func writeLegacyJob(incident: ErrorIncident, key: String, inlineText: String) throws -> URL {
            let folder = FeedbackAttachmentJob.root.appendingPathComponent(incident.id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let zipBytes = Data("zip-bytes".utf8)
            try zipBytes.write(to: folder.appendingPathComponent("reproduction.zip"))
            let jsonObj: [String: Any] = [
                "incident": try JSONSerialization.jsonObject(with: JSONEncoder().encode(incident)),
                "notes": "legacy note",
                "includeDiagnostics": false,
                "document": inlineText,
                "displayName": "legacy.md",
                "fingerprint": String(repeating: "e", count: 64),
                "key": key,
                "opened": false,
                "linked": false,
                "created": Date().timeIntervalSinceReferenceDate,
                "uploadState": "staged",
                "revision": 1,
                "zipSize": zipBytes.count,
                "zipSHA256": FeedbackAttachmentClient.digest(zipBytes),
            ]
            let data = try JSONSerialization.data(withJSONObject: jsonObj)
            try data.write(to: folder.appendingPathComponent("job.json"))
            return folder
        }

        // Case 1: Invalid UTF-8 at document.txt -> markOpened migrates valid inline text to document.txt and draft retains it!
        let inc1 = makeIncident()
        let key1 = String(repeating: "1", count: 64)
        let folder1 = try writeLegacyJob(incident: inc1, key: key1, inlineText: "# Recovered Legacy Draft 1")
        try Data([0xFF, 0xFE, 0x80]).write(to: folder1.appendingPathComponent("document.txt"))
        await FeedbackAttachmentCoordinator.shared.markOpened(incident: inc1.id, expectedKey: key1)
        let reloaded1 = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(inc1.id))
        XCTAssertTrue(reloaded1.opened)
        XCTAssertEqual(reloaded1.draft().materialContext?.document, "# Recovered Legacy Draft 1")

        // Case 2: Directory at document.txt -> migration cannot overwrite directory, so inline document stays preserved in job.json!
        let inc2 = makeIncident()
        let key2 = String(repeating: "2", count: 64)
        let folder2 = try writeLegacyJob(incident: inc2, key: key2, inlineText: "# Recovered Legacy Draft 2")
        try FileManager.default.createDirectory(at: folder2.appendingPathComponent("document.txt"), withIntermediateDirectories: true)
        await FeedbackAttachmentCoordinator.shared.markOpened(incident: inc2.id, expectedKey: key2)
        let reloaded2 = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(inc2.id))
        XCTAssertTrue(reloaded2.opened)
        XCTAssertEqual(reloaded2.draft().materialContext?.document, "# Recovered Legacy Draft 2")

        // Case 3: Injected read failure during nonterminal pending-deletion rewrite MUST abort instead of dropping inline text!
        let inc3 = makeIncident()
        let key3 = String(repeating: "3", count: 64)
        _ = try writeLegacyJob(incident: inc3, key: key3, inlineText: "# Recovered Legacy Draft 3")
        FeedbackAttachmentJob.beforeLegacyEmbeddedDocumentReadForTesting = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        XCTAssertThrowsError(
            try FeedbackAttachmentJob.updateMetadataCAS(
                incident: inc3.id,
                expectedKey: key3,
                expectedRevision: 1,
                migrateLegacyDocument: false
            ) { cur in
                cur.uncertainDeletionRequestedAt = Date()
                return true
            }
        )
        FeedbackAttachmentJob.beforeLegacyEmbeddedDocumentReadForTesting = nil
        let reloaded3 = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(inc3.id))
        XCTAssertNil(reloaded3.uncertainDeletionRequestedAt)
        XCTAssertEqual(reloaded3.draft().materialContext?.document, "# Recovered Legacy Draft 3")
    }

    // MARK: - F-04 (P1): Interrupted repair leaves staged attachment intact and retryable

    func testF04_InterruptedRepairAcrossEveryComponentRemainsRetryable() throws {
        let incident = makeIncident()
        let key = String(repeating: "4", count: 64)
        let docText = "# Repairable Source"
        let oldFP = String(repeating: "b", count: 64)
        let staleDigest = String(repeating: "c", count: 64)

        let folder = FeedbackAttachmentJob.root.appendingPathComponent(incident.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(docText.utf8).write(to: folder.appendingPathComponent("document.txt"))
        let legacyJob = FeedbackAttachmentJob(
            incident: incident,
            notes: "notes",
            includeDiagnostics: false,
            document: "",
            displayName: "doc.md",
            fingerprint: oldFP,
            key: key,
            receipt: nil,
            sharePublic: false,
            zipSHA256: staleDigest,
            zipSize: 999,
            uploadState: .staged,
            revision: 1,
            provenance: nil
        )
        try JSONEncoder().encode(legacyJob).write(to: folder.appendingPathComponent("job.json"))

        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = false
        draft.notes = "notes"
        draft.materialContext = FeedbackMaterialContext(document: docText, sample: nil, originalURL: nil, provenance: "live-editor", displayName: "doc.md")
        draft.attachmentFingerprint = String(repeating: "d", count: 64)
        draft.preparedAttachmentJobKey = key

        let candidateZip = isolation.rootDirectory.appendingPathComponent("candidate.zip")
        let candidateBytes = Data("PK-new-repaired-zip".utf8)
        try candidateBytes.write(to: candidateZip)
        let candidateSHA = FeedbackAttachmentClient.digest(candidateBytes)

        for failStage in ["document", "zip", "metadata", "swap"] {
            FeedbackAttachmentJob.beforeRepairComponentWriteForTesting = { stage in
                if stage == failStage {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
                }
            }
            XCTAssertThrowsError(
                try FeedbackAttachmentJob.prepare(draft, zip: candidateZip, expectedZipSHA256: candidateSHA)
            )
            // Original folder MUST still lack `reproduction.zip` and keep original revision/metadata!
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("reproduction.zip").path))
            let intact = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
            XCTAssertEqual(intact.revision, 1)
            XCTAssertEqual(intact.fingerprint, oldFP)
        }

        // Storage recovers -> retry succeeds cleanly under the original key and verifies!
        FeedbackAttachmentJob.beforeRepairComponentWriteForTesting = nil
        let repaired = try FeedbackAttachmentJob.prepare(draft, zip: candidateZip, expectedZipSHA256: candidateSHA)
        XCTAssertEqual(repaired.key, key)
        XCTAssertEqual(repaired.revision, 2)
        XCTAssertEqual(try repaired.readVerifiedZIP(), candidateBytes)
    }

    // MARK: - F-05 (P1): Restored report drops auto-generated App version on diagnostics opt-out

    @MainActor
    func testF05_WindowStagedReportPreservesAutoGeneratedNotesFlagAcrossRestartAndOptOut() throws {
        // Verify IncidentReportWindow's actual upload staging path persists `notesAutoGenerated == true`
        // even though `uploadAttachment` constructs a fresh `prepareSnapshot` copy.
        let inc2 = makeIncident(kind: .mermaid)
        let draft2 = IncidentDraft(inc2)
        draft2.includeDiagnostics = true
        draft2.includeDocument = true
        draft2.prepareDefaultContent()
        draft2.materialContext = FeedbackMaterialContext(document: "# Demo 2", sample: nil, originalURL: nil, provenance: "live", displayName: "demo2.md")
        XCTAssertTrue(draft2.isUsingAutoGeneratedDefaultNotes)
        XCTAssertTrue(draft2.notes.contains("1.99.999"))

        let win2 = IncidentReportWindow(draft: draft2)
        openedWindows.append(win2)
        win2.openFeedback = { _ in }
        QS40AttachmentURLProtocol.setHandler { _ in .failure(URLError(.notConnectedToInternet)) }
        win2.attachmentClient = { self.makeClient() }
        _ = win2.window

        // Wait for initial local ZIP preparation to complete, then click Continue to run upload staging.
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win2.isPreparingForTesting && win2.isSubmitEnabledForTesting })
        win2.triggerContinueForTesting()

        XCTAssertTrue(waitUntil(timeout: 5.0) {
            (try? FeedbackAttachmentJob.loadMetadataIfPresent(inc2.id)) != nil && !win2.isUploadingOrDeletingForTesting
        })

        let persisted2 = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(inc2.id))
        XCTAssertEqual(persisted2.notesAutoGenerated, true, "Window staging must persist notesAutoGenerated=true")

        // Simulate restart -> restore draft -> uncheck diagnostics -> App version MUST be removed!
        let restoredDraft = persisted2.draft()
        XCTAssertTrue(restoredDraft.isUsingAutoGeneratedDefaultNotes)
        restoredDraft.includeDiagnostics = false
        XCTAssertFalse(restoredDraft.notes.contains("1.99.999"), "Opting out of diagnostics must strip generated App version")
        XCTAssertFalse(restoredDraft.finalReportText.contains("1.99.999"))
        let urlStr = restoredDraft.incident.feedbackURLWithMetadata(
            includeDiagnostics: restoredDraft.includeDiagnostics,
            notes: restoredDraft.notes,
            customDiagnostics: restoredDraft.customDiagnostics
        ).url.absoluteString
        XCTAssertFalse(urlStr.contains("1.99.999"))

        // Control: edited notes and explicitly cleared notes survive diagnostics opt-out unchanged.
        let editedDraft = persisted2.draft()
        editedDraft.notes = "User custom notes mentioning 1.99.999"
        editedDraft.includeDiagnostics = false
        XCTAssertEqual(editedDraft.notes, "User custom notes mentioning 1.99.999")

        let clearedDraft = persisted2.draft()
        clearedDraft.notes = ""
        clearedDraft.includeDiagnostics = false
        XCTAssertEqual(clearedDraft.notes, "")
    }

    // MARK: - F-06 (P2): Restored Copy/Save never cites a different archive than disk ZIP

    func testF06_RestoredDraftVerifiesLocalArchiveAgainstReceipt() throws {
        let zipA = Data("PK-archive-AAA".utf8)
        let zipB = Data("PK-archive-BBB-different".utf8)
        let shaA = FeedbackAttachmentClient.digest(zipA)
        let shaB = FeedbackAttachmentClient.digest(zipB)
        let receiptA = makeReceipt(id: String(repeating: "a", count: 64), bytes: zipA, visibility: "private")

        // Case 1: Local ZIP is B AND journal zipSize/zipSHA256 describe B, while receipt describes A.
        let inc1 = makeIncident()
        let key1 = String(repeating: "6", count: 64)
        let folder1 = FeedbackAttachmentJob.root.appendingPathComponent(inc1.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder1, withIntermediateDirectories: true)
        try zipB.write(to: folder1.appendingPathComponent("reproduction.zip"))
        let jobMismatch = FeedbackAttachmentJob(
            incident: inc1, notes: "", includeDiagnostics: false, document: "", displayName: "doc.md",
            fingerprint: String(repeating: "f", count: 64), key: key1, receipt: receiptA, sharePublic: false,
            zipSHA256: shaB, zipSize: zipB.count, uploadState: .uploaded, revision: 2
        )
        try JSONEncoder().encode(jobMismatch).write(to: folder1.appendingPathComponent("job.json"))
        let draft1 = jobMismatch.draft()
        XCTAssertNil(draft1.uploadedAttachmentReference, "Mismatched ZIP B must NOT export receipt A")
        XCTAssertFalse(draft1.finalReportText.contains(receiptA.reference))
        XCTAssertEqual(draft1.preparedAttachmentJobKey, key1, "Delete must remain available")

        // Case 2: Legacy job lacking zipSize/zipSHA256 with ZIP B on disk alongside receipt A.
        let inc2 = makeIncident()
        let folder2 = FeedbackAttachmentJob.root.appendingPathComponent(inc2.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder2, withIntermediateDirectories: true)
        try zipB.write(to: folder2.appendingPathComponent("reproduction.zip"))
        let jobLegacyMismatch = FeedbackAttachmentJob(
            incident: inc2, notes: "", includeDiagnostics: false, document: "", displayName: "doc.md",
            fingerprint: String(repeating: "f", count: 64), key: key1, receipt: receiptA, sharePublic: false,
            zipSHA256: nil, zipSize: nil, uploadState: .uploaded, revision: 2
        )
        try JSONEncoder().encode(jobLegacyMismatch).write(to: folder2.appendingPathComponent("job.json"))
        let draft2 = jobLegacyMismatch.draft()
        XCTAssertNil(draft2.uploadedAttachmentReference)
        XCTAssertFalse(draft2.finalReportText.contains(receiptA.reference))

        // Case 3: Matching ZIP A on disk exports receipt A cleanly.
        let inc3 = makeIncident()
        let folder3 = FeedbackAttachmentJob.root.appendingPathComponent(inc3.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder3, withIntermediateDirectories: true)
        try zipA.write(to: folder3.appendingPathComponent("reproduction.zip"))
        let jobMatch = FeedbackAttachmentJob(
            incident: inc3, notes: "", includeDiagnostics: false, document: "", displayName: "doc.md",
            fingerprint: String(repeating: "f", count: 64), key: key1, receipt: receiptA, sharePublic: false,
            zipSHA256: shaA, zipSize: zipA.count, uploadState: .uploaded, revision: 2
        )
        try JSONEncoder().encode(jobMatch).write(to: folder3.appendingPathComponent("job.json"))
        let draft3 = jobMatch.draft()
        XCTAssertEqual(draft3.uploadedAttachmentReference, receiptA.reference)
        XCTAssertTrue(draft3.finalReportText.contains(receiptA.reference))
    }

    // MARK: - F-07 (P2): Switching back after dropped association settles cleanly; late completion cannot overwrite newer target

    func testF07_SwitchingBackAfterDroppedAssociationReassociatesAndLateCompletionCannotClobber() async throws {
        let incident = makeIncident()
        let zipBytes = Data("PK-f07-zip".utf8)
        let key = String(repeating: "7", count: 64)
        let receipt = makeReceipt(id: String(repeating: "7", count: 64), bytes: zipBytes)
        let folder = FeedbackAttachmentJob.root.appendingPathComponent(incident.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try zipBytes.write(to: folder.appendingPathComponent("reproduction.zip"))
        try Data("# doc".utf8).write(to: folder.appendingPathComponent("document.txt"))
        let job = FeedbackAttachmentJob(
            incident: incident, notes: "", includeDiagnostics: false, document: "", displayName: "doc.md",
            fingerprint: String(repeating: "f", count: 64), key: key, receipt: receipt, sharePublic: false,
            linked: true, zipSHA256: FeedbackAttachmentClient.digest(zipBytes), zipSize: zipBytes.count,
            uploadState: .uploaded, revision: 2, linkedIssueNumber: 10,
            associationPendingIssueNumber: 20, associationPendingReceiptID: receipt.id
        )
        try JSONEncoder().encode(job).write(to: folder.appendingPathComponent("job.json"))

        // Switching back to 10 while pending=20 MUST POST issue=10 and clear pending!
        var postedIssues: [Int] = []
        QS40AttachmentURLProtocol.setHandler { req in
            if req.httpMethod == "POST", let body = req.httpBody ?? Self.readBodyStream(req.httpBodyStream),
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let issueNum = json["issue"] as? Int {
                postedIssues.append(issueNum)
            }
            return .success((204, Data()))
        }
        await FeedbackAttachmentCoordinator.shared.associate(incident: incident.id, issue: 10, client: makeClient())
        XCTAssertEqual(postedIssues, [10], "Switching back to 10 with pending=20 must NOT skip POST")
        let afterSwitchBack = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        XCTAssertEqual(afterSwitchBack.linkedIssueNumber, 10)
        XCTAssertNil(afterSwitchBack.associationPendingIssueNumber)

        // Simulate reversed completion: while issue=20 POST is in flight, another instance switches to 30 and settles 30.
        // The late 204 for issue=20 MUST NOT overwrite linkedIssueNumber=30!
        QS40AttachmentURLProtocol.setHandler { _ in
            _ = try? FeedbackAttachmentJob.updateMetadataCAS(incident: incident.id, expectedKey: key) { cur in
                cur.linked = true
                cur.linkedIssueNumber = 30
                cur.associationPendingIssueNumber = nil
                cur.associationPendingReceiptID = nil
                cur.associationPendingAttemptID = nil
                return true
            }
            return .success((204, Data()))
        }
        await FeedbackAttachmentCoordinator.shared.associate(incident: incident.id, issue: 20, client: makeClient())
        let afterLate = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        XCTAssertEqual(afterLate.linkedIssueNumber, 30, "Late completion for 20 must NOT overwrite newer target 30")
        XCTAssertNil(afterLate.associationPendingIssueNumber)
    }

    private static func readBodyStream(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }

    // MARK: - F-08 (P2): Concurrent discovery preserves ambiguity in BOTH merge orders

    func testF08_ConcurrentDiscoveryPreservesAmbiguityInBothPageOrders() throws {
        let incID = UUID()
        let now = Date()
        let issueA = FeedbackIssue(number: 101, title: "Issue A", body: "", author: "alice", createdAt: now)
        let issueB = FeedbackIssue(number: 202, title: "Issue B", body: "", author: "bob", createdAt: now)

        let page5WithA = FeedbackDiscoveryProgress(
            sinceISO: "2026-12-01T00:00:00Z",
            nextPage: 5,
            matchedIssues: [issueA],
            ambiguous: false,
            overLimit: false,
            firstIssueNumber: 900,
            firstIssueUpdatedAt: "2026-12-20T00:00:00Z",
            scanGeneration: 1,
            perPage: 30
        )
        let page4WithB = FeedbackDiscoveryProgress(
            sinceISO: "2026-12-01T00:00:00Z",
            nextPage: 4,
            matchedIssues: [issueB],
            ambiguous: false,
            overLimit: false,
            firstIssueNumber: 900,
            firstIssueUpdatedAt: "2026-12-20T00:00:00Z",
            scanGeneration: 1,
            perPage: 30
        )

        var disk5 = FeedbackFollowUpState()
        disk5.register(incident: incID, date: now)
        disk5.updateDiscoveryProgress(incident: incID, progress: page5WithA)

        var local4 = FeedbackFollowUpState()
        local4.register(incident: incID, date: now)
        local4.updateDiscoveryProgress(incident: incID, progress: page4WithB)

        // Order 1: Disk has page 5 (match A), local saves page 4 (match B) -> MUST preserve BOTH A and B and mark ambiguous!
        var merge1 = local4
        merge1.mergeRecoveredDiskHistory(disk5)
        let merged1 = try XCTUnwrap(merge1.reports.first?.discoveryProgress)
        XCTAssertEqual(merged1.nextPage, 5)
        XCTAssertTrue(merged1.ambiguous, "Lower-page local match B must merge into higher-page disk match A and mark ambiguous")
        XCTAssertEqual(Set(merged1.matchedIssues.map(\.number)), Set([101, 202]))

        // Order 2: Disk has page 4 (match B), local saves page 5 (match A) -> identical ambiguity!
        var merge2 = disk5
        merge2.mergeRecoveredDiskHistory(local4)
        let merged2 = try XCTUnwrap(merge2.reports.first?.discoveryProgress)
        XCTAssertEqual(merged2.nextPage, 5)
        XCTAssertTrue(merged2.ambiguous)
        XCTAssertEqual(Set(merged2.matchedIssues.map(\.number)), Set([101, 202]))

        // Order 3: Incompatible perPage resets incompatible progress cleanly instead of merging across page scales.
        var page5DiffPerPage = page5WithA
        page5DiffPerPage.perPage = 100
        var diskDiff = FeedbackFollowUpState()
        diskDiff.register(incident: incID, date: now)
        diskDiff.updateDiscoveryProgress(incident: incID, progress: page5DiffPerPage)
        var merge3 = local4
        merge3.mergeRecoveredDiskHistory(diskDiff)
        XCTAssertNil(merge3.reports.first?.discoveryProgress, "Incompatible perPage must restart discovery cleanly")
    }

    // MARK: - F-09 (P2) & F-15 (P3): Slow probe cannot escape deadline; cancelled tickets do not leak

    func testF09_And_F15_SlowProbeRespectsDeadlineAndCancelledTicketsDoNotAccumulate() {
        let queue = DestinationPublicationQueue()
        queue.expectationCaptureTimeoutForTesting = 0.05
        let target = isolation.rootDirectory.appendingPathComponent("f09-out.html")

        // R41 F-24: Drive expectation deadlines with a deterministic controllable clock and observe
        // actual probe completion and ExpectationBox release instead of sleeping blindly or reading a constant.
        let clockLock = NSLock()
        var virtualNow: TimeInterval = 100.0
        queue.uptimeProviderForTesting = {
            clockLock.lock(); defer { clockLock.unlock() }
            return virtualNow
        }
        func advanceClock(by delta: TimeInterval) {
            clockLock.lock()
            virtualNow += delta
            clockLock.unlock()
        }

        // 1) Late probe: advances virtual clock past the 50 ms budget before returning -> .captureTimedOut!
        let lateDone = expectation(description: "late probe timed out")
        let lateProbeEntered = DispatchSemaphore(value: 0)
        let lateProbeRelease = DispatchSemaphore(value: 0)
        queue.destinationExpectationProviderForTesting = { _ in
            lateProbeEntered.signal()
            _ = lateProbeRelease.wait(timeout: .now() + 2.0)
            return .mustNotExist
        }
        let lateTicket = queue.reserveTicket(for: target)
        XCTAssertEqual(lateProbeEntered.wait(timeout: .now() + 2.0), .success)
        advanceClock(by: 0.11)
        lateProbeRelease.signal()
        let lateDrainDeadline = Date().addingTimeInterval(2.0)
        while queue.activePhysicalExpectationProbeCountForTesting > 0 && Date() < lateDrainDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(queue.activePhysicalExpectationProbeCountForTesting, 0)
        var lateExpectations: [DestinationExpectation] = []
        queue.enqueueConfirmedWriteWithExpectation(ticket: lateTicket, to: target) { _, exp, _, done in
            lateExpectations.append(exp)
            done(.failed, nil)
            lateDone.fulfill()
        }
        wait(for: [lateDone], timeout: 2.0)
        XCTAssertEqual(lateExpectations, [.captureTimedOut])

        // 2) Timely probe: completes while virtual clock is strictly BEFORE deadline (even if enqueue
        //    happens after the deadline later!) -> succeeds with .mustNotExist!
        let timelyDone = expectation(description: "timely probe succeeded")
        let timelyProbeReturned = DispatchSemaphore(value: 0)
        queue.destinationExpectationProviderForTesting = { _ in
            defer { timelyProbeReturned.signal() }
            return .mustNotExist
        }
        let timelyTicket = queue.reserveTicket(for: target)
        XCTAssertEqual(timelyProbeReturned.wait(timeout: .now() + 2.0), .success)
        let timelyDrainDeadline = Date().addingTimeInterval(2.0)
        while queue.activePhysicalExpectationProbeCountForTesting > 0 && Date() < timelyDrainDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(queue.activePhysicalExpectationProbeCountForTesting, 0)
        advanceClock(by: 0.20)
        var timelyExpectations: [DestinationExpectation] = []
        queue.enqueueConfirmedWriteWithExpectation(ticket: timelyTicket, to: target) { _, exp, _, done in
            timelyExpectations.append(exp)
            done(.succeeded, nil)
            timelyDone.fulfill()
        }
        wait(for: [timelyDone], timeout: 2.0)
        XCTAssertEqual(timelyExpectations, [.mustNotExist])

        // 3) Delayed-dispatch & cancellation release: hold sole probe slot while cancelling 25 refused
        //    tickets, then release and verify live ExpectationBox allocations return to baseline!
        queue.maxPhysicalExpectationProbesForTesting = 1
        let blockEntered = DispatchSemaphore(value: 0)
        let blockRelease = DispatchSemaphore(value: 0)
        queue.destinationExpectationProviderForTesting = { _ in
            blockEntered.signal()
            _ = blockRelease.wait(timeout: .now() + 2.0)
            return .mustNotExist
        }
        let baselineBoxes = DestinationPublicationQueue.liveExpectationBoxCountForTesting
        autoreleasepool {
            let blocker = queue.reserveTicket(for: target)
            XCTAssertEqual(blockEntered.wait(timeout: .now() + 2.0), .success)
            for _ in 0..<25 {
                let refused = queue.reserveTicket(for: target)
                queue.cancelTicket(refused)
            }
            blockRelease.signal()
            let probeDrain = Date().addingTimeInterval(2.0)
            while queue.activePhysicalExpectationProbeCountForTesting > 0 && Date() < probeDrain {
                Thread.sleep(forTimeInterval: 0.005)
            }
            queue.cancelTicket(blocker)
        }
        XCTAssertEqual(queue.activePhysicalExpectationProbeCountForTesting, 0)
        XCTAssertEqual(queue.inFlightTicketCountForTesting, 0)
        let boxReleaseDeadline = Date().addingTimeInterval(2.0)
        while DestinationPublicationQueue.liveExpectationBoxCountForTesting > baselineBoxes && Date() < boxReleaseDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(DestinationPublicationQueue.liveExpectationBoxCountForTesting, baselineBoxes,
                       "Cancelled tickets must release their ExpectationBoxes rather than accumulating retained state")
    }

    // MARK: - F-10 (P2): Late file growth cannot hide an in-place prefix rewrite

    func testF10_LateGrowthAfterPrefixRewriteIsDetectedForUTF8AndFixedWidth() throws {
        // UTF-8 case
        let utf8URL = isolation.rootDirectory.appendingPathComponent("f10-utf8.md")
        let initialUTF8 = Data(String(repeating: "A\n", count: 200).utf8)
        try initialUTF8.write(to: utf8URL)

        let rewriteSnap = try PreviewFileReader.readTail(
            utf8URL,
            window: 32,
            beforeFinalTailSeekForTesting: {
                // Overwrite byte 1 ('\n' -> 'X', same width, well outside 64-byte tail overlap).
                let fd = Darwin.open(utf8URL.path, O_WRONLY)
                if fd >= 0 {
                    var replacement: UInt8 = 0x58
                    _ = Darwin.pwrite(fd, &replacement, 1, 1)
                    Darwin.close(fd)
                }
            },
            beforePostReadStabilityCheckForTesting: {
                // Append 1 byte AFTER tail read & size check, right before final stability evaluation!
                if let h = try? FileHandle(forWritingTo: utf8URL) {
                    _ = try? h.seekToEnd()
                    try? h.write(contentsOf: Data("Z".utf8))
                    try? h.close()
                }
            }
        )
        XCTAssertTrue(rewriteSnap.changedDuringRead, "Late growth must NOT hide prefix rewrite")
        XCTAssertTrue(rewriteSnap.tailTruncatedOrReplaced)
        XCTAssertTrue(rewriteSnap.prefixScanBounded)
        XCTAssertEqual(rewriteSnap.startLine, 0)

        // Pure append control (no prefix rewrite) still makes forward progress!
        let pureURL = isolation.rootDirectory.appendingPathComponent("f10-pure.md")
        try initialUTF8.write(to: pureURL)
        let pureSnap = try PreviewFileReader.readTail(
            pureURL,
            window: 32,
            beforePostReadStabilityCheckForTesting: {
                if let h = try? FileHandle(forWritingTo: pureURL) {
                    _ = try? h.seekToEnd()
                    try? h.write(contentsOf: Data("Z".utf8))
                    try? h.close()
                }
            }
        )
        XCTAssertFalse(pureSnap.changedDuringRead)
        XCTAssertFalse(pureSnap.tailTruncatedOrReplaced)
        XCTAssertGreaterThan(pureSnap.startLine, 0)

        // Fixed-width UTF-16LE case
        let utf16URL = isolation.rootDirectory.appendingPathComponent("f10-utf16.md")
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append(try XCTUnwrap(String(repeating: "A\n", count: 200).data(using: .utf16LittleEndian)))
        try utf16Data.write(to: utf16URL)

        let utf16Snap = try PreviewFileReader.readTail(
            utf16URL,
            window: 64,
            beforeFinalTailSeekForTesting: {
                // Overwrite first UTF-16LE '\n' at byte offset 4..5 with 'X' (0x58, 0x00).
                let fd = Darwin.open(utf16URL.path, O_WRONLY)
                if fd >= 0 {
                    var rep: [UInt8] = [0x58, 0x00]
                    _ = Darwin.pwrite(fd, &rep, 2, 4)
                    Darwin.close(fd)
                }
            },
            beforePostReadStabilityCheckForTesting: {
                if let h = try? FileHandle(forWritingTo: utf16URL) {
                    _ = try? h.seekToEnd()
                    try? h.write(contentsOf: Data([0x5A, 0x00]))
                    try? h.close()
                }
            }
        )
        XCTAssertTrue(utf16Snap.changedDuringRead)
        XCTAssertTrue(utf16Snap.tailTruncatedOrReplaced)
        XCTAssertTrue(utf16Snap.prefixScanBounded)
        XCTAssertEqual(utf16Snap.startLine, 0)
    }

    // MARK: - F-11 (P2): Oversized preferences save fails cleanly and preserves existing plist

    func testF11_SharedPreferenceStoreEnforcesSizeCapOnWriteAndPreservesExistingFile() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-f11.plist")
        let store = SharedPreferenceStore(fileURL: plistURL)
        store.set("dark", forKey: "theme")
        XCTAssertTrue(store.synchronize())
        let originalBytes = try Data(contentsOf: plistURL)

        // Store a valid string exceeding the 2 MiB cold-read cap -> synchronize MUST return false!
        let oversized = String(repeating: "A", count: SharedPreferenceStore.maxPreferenceFileBytes + 4096)
        store.set(oversized, forKey: "hugeValue")
        XCTAssertFalse(store.synchronize(), "Oversized preference payload must be rejected before writing")

        // Previous on-disk plist stays intact and readable by a cold store!
        XCTAssertEqual(try Data(contentsOf: plistURL), originalBytes)
        let coldReader = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        XCTAssertEqual(coldReader.string(forKey: "theme"), "dark")
        XCTAssertNil(coldReader.string(forKey: "hugeValue"))

        // Replacing with an under-cap value succeeds and reads back cleanly.
        store.set("small-ok", forKey: "hugeValue")
        XCTAssertTrue(store.synchronize())
        let coldReader2 = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        XCTAssertEqual(coldReader2.string(forKey: "theme"), "dark")
        XCTAssertEqual(coldReader2.string(forKey: "hugeValue"), "small-ok")
    }

    // MARK: - F-12 (P2): Invalid srcset descriptors do not consume Quick Look image budget

    func testF12_InvalidSrcsetDescriptorsAreFilteredBeforeCountingImageBudget() throws {
        XCTAssertFalse(MarkdownImageDataCollector.isValidSrcsetDescriptor("0x"))
        XCTAssertFalse(MarkdownImageDataCollector.isValidSrcsetDescriptor("-1x"))
        XCTAssertFalse(MarkdownImageDataCollector.isValidSrcsetDescriptor("0w"))
        XCTAssertFalse(MarkdownImageDataCollector.isValidSrcsetDescriptor("1x 2x"))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor(""))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor("1x"))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor("1.5x"))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor("1e0x"))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor("400w"))

        let dir = isolation.rootDirectory.appendingPathComponent("f12-images", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Minimal valid 1x1 PNG bytes.
        let tinyPNG = Data([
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
        var badEntries: [String] = []
        for idx in 0..<32 {
            let name = "bad-\(idx).png"
            try tinyPNG.write(to: dir.appendingPathComponent(name))
            badEntries.append("\(name) 0x")
        }
        try tinyPNG.write(to: dir.appendingPathComponent("good.png"))
        let docURL = dir.appendingPathComponent("doc.md")
        let md = "<img srcset=\"\(badEntries.joined(separator: ", "))\">\n\n![ok](good.png)\n"
        try md.write(to: docURL, atomically: true, encoding: .utf8)

        let imageData = MarkdownImageDataCollector.collectImageData(from: docURL, content: md)
        XCTAssertNotNil(imageData["good.png"], "Valid Markdown image must not be starved by 32 invalid 0x srcset candidates")
        XCTAssertNil(imageData["bad-0.png"])
    }

    // MARK: - F-13 (P2): Failed Review preserves tracking-only retry overlay

    func testF13_FailedReviewPreservesTrackingPendingWarningAndRetriesTrackingOnly() throws {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let incident = makeIncident()
        var reportCalls: [(review: Bool, transport: ErrorFeedback.QuickLookFeedbackTransport)] = []
        var trackingRetryCalls = 0
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, completion in
            let req = try? JSONDecoder().decode(IncidentFeedbackRequest.self, from: data)
            reportCalls.append((req?.review ?? (transport == .hostReview), transport))
            completion(transport == .hostReview ? .failed : .confirmedTrackingPending)
        }
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = { _, completion in
            trackingRetryCalls += 1
            completion(.confirmed)
        }

        let baseNotice = IncidentNotice.attach(to: hostView, incident: incident, guidance: "Test guidance")
        // Step 1: Report opens GitHub with tracking registration failing -> mounts tracking-pending warning.
        baseNotice.triggerReportForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            reportCalls.count == 1 && hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.isTrackingPendingOverlay }
        })
        XCTAssertEqual(reportCalls.count, 1)
        XCTAssertEqual(reportCalls[0].review, false)

        let trackingNotice = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.first { $0.isTrackingPendingOverlay })
        XCTAssertFalse(trackingNotice.isHidden)

        // Step 2: Choose Review Feedback on tracking warning and fail host handoff -> mounts copy fallback.
        trackingNotice.triggerReviewForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            reportCalls.count == 2 && hostView.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.isFallbackOverlay && !$0.isTrackingPendingOverlay }
        })
        XCTAssertEqual(reportCalls.count, 2)
        XCTAssertEqual(reportCalls[1].review, true)
        let reviewFallback = try XCTUnwrap(hostView.subviews.compactMap { $0 as? IncidentNotice }.first { $0.isFallbackOverlay && !$0.isTrackingPendingOverlay })
        XCTAssertTrue(trackingNotice.isHidden, "Tracking warning should be hidden underneath, NOT removed")
        XCTAssertNotNil(trackingNotice.superview, "Tracking warning must remain mounted underneath review fallback")

        // Step 3: Dismiss copy fallback -> tracking warning MUST reappear and Retry sends ONLY tracking registration!
        reviewFallback.triggerCloseForTesting()
        XCTAssertFalse(trackingNotice.isHidden, "Closing review fallback must restore tracking-pending warning")
        trackingNotice.performPrimaryRecoveryForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) { trackingRetryCalls == 1 })
        XCTAssertEqual(trackingRetryCalls, 1)
        XCTAssertEqual(reportCalls.filter { !$0.review }.count, 1, "Must NEVER launch a second GitHub browser form")
    }

    // MARK: - F-14 (P2): Timed-out preparation cannot mutate an existing journal

    func testF14_TimedOutPrepareCannotMutateExistingJournal() async throws {
        let incident = makeIncident()
        let zipBytes = Data("PK-f14-intact".utf8)
        let zipURL = isolation.rootDirectory.appendingPathComponent("f14.zip")
        try zipBytes.write(to: zipURL)
        let zipSHA = FeedbackAttachmentClient.digest(zipBytes)

        let draft1 = IncidentDraft(incident)
        draft1.includeDiagnostics = false
        draft1.notes = "initial notes"
        draft1.materialContext = FeedbackMaterialContext(document: "# doc", sample: nil, originalURL: nil, provenance: "live", displayName: "doc.md")
        let initial = try FeedbackAttachmentJob.prepare(draft1, zip: zipURL, expectedZipSHA256: zipSHA)
        XCTAssertEqual(initial.revision, 1)
        XCTAssertEqual(initial.notes, "initial notes")

        // Reuse intact job with changed notes, pausing inside ZIP verification past the 60ms timeout!
        let draft2 = IncidentDraft(incident)
        draft2.includeDiagnostics = false
        draft2.notes = "updated notes after timeout"
        draft2.materialContext = FeedbackMaterialContext(document: "# doc", sample: nil, originalURL: nil, provenance: "live", displayName: "doc.md")
        draft2.attachmentFingerprint = initial.fingerprint

        // R41 F-23: Require positive proof that the worker actually entered ZIP verification BEFORE
        // timeout expires, and await actual worker exit before inspecting the journal or resetting hooks.
        let gate = NSCondition()
        var enteredVerify = false
        var releaseVerify = false
        var exitedVerify = false
        FeedbackAttachmentJob.beforeExistingJobZipVerifyForTesting = {
            gate.lock()
            enteredVerify = true
            gate.broadcast()
            let deadline = Date().addingTimeInterval(3.0)
            while !releaseVerify && Date() < deadline {
                gate.wait(until: deadline)
            }
            exitedVerify = true
            gate.broadcast()
            gate.unlock()
        }

        let revGen = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id)
        do {
            _ = try await FeedbackAttachmentCoordinator.shared.prepare(
                draft2,
                zip: zipURL,
                expectedZipSHA256: zipSHA,
                expectedRevocationGeneration: revGen,
                timeout: 0.30
            )
            XCTFail("Expected prepare timeout")
        } catch let err as FeedbackAttachmentError {
            XCTAssertEqual(err, .timedOut)
        }

        gate.lock()
        let didEnterBeforeTimeout = enteredVerify
        releaseVerify = true
        gate.broadcast()
        let exitDeadline = Date().addingTimeInterval(2.0)
        while !exitedVerify && Date() < exitDeadline {
            gate.wait(until: exitDeadline)
        }
        let didExit = exitedVerify
        gate.unlock()
        XCTAssertTrue(didEnterBeforeTimeout, "Worker must have entered ZIP verification before timeout fired")
        XCTAssertTrue(didExit, "Worker must exit verification hook before inspecting journal")
        await FeedbackAttachmentCoordinator.shared.drainPrepareIOQueueForTesting()

        let persisted = try XCTUnwrap(try FeedbackAttachmentJob.loadMetadataIfPresent(incident.id))
        XCTAssertEqual(persisted.revision, 1, "Timed-out prepare must NOT advance existing journal revision")
        XCTAssertEqual(persisted.notes, "initial notes", "Timed-out prepare must NOT overwrite existing notes")
    }

    // MARK: - F-16 (P3): Notice tooltip and accessibility help reflect live includeDiagnostics flag

    func testF16_NoticeReportHelpMatchesDraftDiagnosticsFlagAndLanguageChanges() {
        let draft = IncidentDraft(makeIncident())
        draft.includeDiagnostics = false

        let notice = IncidentNotice(draft: draft, guidance: "Test guidance")
        let withoutHelp = ErrorFeedback.githubSubmissionDisclosure(includeDiagnostics: false)
        let withHelp = ErrorFeedback.githubSubmissionDisclosure(includeDiagnostics: true)

        let stateOff = notice.feedbackControlHelpForTesting
        XCTAssertEqual(stateOff.reportToolTip, withoutHelp)
        XCTAssertEqual(stateOff.reportA11yHelp, withoutHelp)
        XCTAssertNotEqual(stateOff.reportToolTip, withHelp)

        // Toggle diagnostics on and refresh -> switches to includeDiagnostics: true disclosure.
        draft.includeDiagnostics = true
        notice.refreshLocalization(applyLayoutDirection: false)
        let stateOn = notice.feedbackControlHelpForTesting
        XCTAssertEqual(stateOn.reportToolTip, withHelp)
        XCTAssertEqual(stateOn.reportA11yHelp, withHelp)

        // Toggle back off + switch language to zh-Hans -> reflects localized without-diagnostics disclosure!
        draft.includeDiagnostics = false
        LocalizationManager.bootstrapInProcess(initialPreference: "zh-Hans")
        notice.refreshLocalization(applyLayoutDirection: true)
        let zhWithout = ErrorFeedback.githubSubmissionDisclosure(includeDiagnostics: false)
        let stateZhOff = notice.feedbackControlHelpForTesting
        XCTAssertEqual(stateZhOff.reportToolTip, zhWithout)
        XCTAssertEqual(stateZhOff.reportA11yHelp, zhWithout)
    }

    // MARK: - R40 build_scripts_tests F-10: Quick Look 8 MiB combined image budget boundary (4 MiB + 4 MiB vs +1 byte)

    func testF10_QuickLookImageBudgetAcceptsExact8MiBAndRejects8MiBPlusOneByte() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("ql-img-budget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docURL = dir.appendingPathComponent("budget.md")

        // Construct valid minimal PNG header + padding to hit exact byte sizes.
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let fourMiB = 4 * 1024 * 1024
        func makePayload(size: Int) -> Data {
            var d = Data(count: size)
            d.replaceSubrange(0..<pngHeader.count, with: pngHeader)
            return d
        }

        let imgA = dir.appendingPathComponent("a.png")
        let imgBExact = dir.appendingPathComponent("b-exact.png")
        let imgBOver = dir.appendingPathComponent("b-over.png")
        try makePayload(size: fourMiB).write(to: imgA)
        try makePayload(size: fourMiB).write(to: imgBExact)
        try makePayload(size: fourMiB + 1).write(to: imgBOver)

        // Exact 8 MiB combined (4 MiB + 4 MiB): BOTH images fit within Quick Look's default 32 / 8 MiB / 8 MiB budget!
        let exactAnalysis = MarkdownImageDataCollector.analyze(
            from: docURL,
            content: "![](a.png)\n![](b-exact.png)\n",
            limits: .default,
            includeInlinePayload: true
        )
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxImageCount, 32)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxImageBytes, 8 * 1024 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxTotalBytes, 8 * 1024 * 1024)
        XCTAssertEqual(exactAnalysis.authorizedResources.count, 2, "Quick Look 8 MiB combined budget must accept two 4 MiB images exactly")
        XCTAssertEqual(exactAnalysis.inlinePayload.assets.count, 2)

        // 8 MiB + 1 byte combined (4 MiB + 4 MiB + 1 byte): second image MUST be omitted due to combined limit!
        let overAnalysis = MarkdownImageDataCollector.analyze(
            from: docURL,
            content: "![](a.png)\n![](b-over.png)\n",
            limits: .default,
            includeInlinePayload: true
        )
        XCTAssertEqual(overAnalysis.authorizedResources.count, 1, "Quick Look 8 MiB combined budget must reject the second image once 8 MiB + 1 byte is reached")
        XCTAssertEqual(overAnalysis.inlinePayload.assets.count, 1)
    }
}
