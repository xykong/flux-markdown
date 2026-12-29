import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

/// Isolated regression tests for Round 37 Wave R37-2 (Quick Look Extension, XPC Broker,
/// ShortcutProbe & Shared Core: QS-01..QS-13).
final class Round37SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r37-shared")
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.resetHostHandoffAttemptsForTesting()
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.alertDraftPresenterForTesting = nil
        UsageTelemetry.preferenceFailurePresenterForTesting = nil
        FeedbackAttachmentJob.directoryOverride = nil
        IncidentDraft.attachmentDirectoryOverride = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.bootstrapInProcess(initialPreference: "en")
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedController(sharedStore: SharedPreferenceStore? = nil) -> (PreviewViewController, AppearancePreference, SharedPreferenceStore) {
        let suite = "com.xykong.Markdown.test.r37.\(UUID().uuidString)"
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
        return (controller, prefs, store)
    }

    private func hexID(_ digit: String) -> String {
        String(repeating: digit, count: 64)
    }

    private func makeReceipt(id: String, zipBytes: Data, visibility: String) throws -> FeedbackAttachmentReceipt {
        let sha = FeedbackAttachmentClient.digest(zipBytes)
        let token = String(repeating: "b", count: 64)
        let obj: [String: Any] = [
            "schema_version": 2,
            "id": id,
            "visibility": visibility,
            "size": zipBytes.count,
            "sha256": sha,
            "delete_token": token,
            "url": visibility == "public" ? "https://t.xykong.cc/feedback/files/\(id).zip" : NSNull(),
            "expires_at": 1_893_456_000,
        ]
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try JSONDecoder().decode(FeedbackAttachmentReceipt.self, from: data)
    }

    // MARK: - QS-01 (P1): Independent save inserted between revision check and replacement is preserved

    func testQS01_IndependentSaveInsertedBeforeReplaceSwapIsPreservedAndConflictReported() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs01-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("export.md")
        try Data("REVISION_A_APPROVED".utf8).write(to: target)
        let expectedA = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: target))

        let independentBytes = Data("REVISION_B_INDEPENDENT_EDITOR_SAVE".utf8)
        let fluxBytes = Data("FLUX_NEW_EXPORT_PAYLOAD".utf8)

        // Inject an independent atomic replacement of target with B right AFTER pre-check sees A
        // and immediately BEFORE the kernel swap.
        var hookFired = false
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { url in
            guard url == target, !hookFired else { return }
            hookFired = true
            let tmpB = dir.appendingPathComponent(".editor-b-\(UUID().uuidString).tmp")
            try? independentBytes.write(to: tmpB)
            _ = Darwin.rename(tmpB.path, target.path)
        }

        XCTAssertThrowsError(
            try PrivateFileWriter.writeAtomicWithExpectation(
                fluxBytes,
                to: target,
                expectation: .replaceExisting(expectedA)
            )
        ) { error in
            XCTAssertEqual(error as? DestinationPublicationError, .destinationChanged)
        }
        XCTAssertTrue(hookFired)
        // Independent save B MUST remain intact at target!
        XCTAssertEqual(try Data(contentsOf: target), independentBytes)

        // Also verify when filesystem lacks RENAME_SWAP: destructive overwrite is refused and B stays intact.
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = true
        let expectedB = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: target))
        XCTAssertThrowsError(
            try PrivateFileWriter.writeAtomicWithExpectation(
                fluxBytes,
                to: target,
                expectation: .replaceExisting(expectedB)
            )
        ) { error in
            XCTAssertEqual(error as? DestinationPublicationError, .destinationChanged)
        }
        XCTAssertEqual(try Data(contentsOf: target), independentBytes)
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false

        // Control: unmodified approved target succeeds via RENAME_SWAP and cleans up staging file.
        let newRev = try PrivateFileWriter.writeAtomicWithExpectation(
            fluxBytes,
            to: target,
            expectation: .replaceExisting(expectedB)
        )
        XCTAssertNotNil(newRev)
        XCTAssertEqual(try Data(contentsOf: target), fluxBytes)
        let leftoverTemps = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(".flux-tmp-") }
        XCTAssertTrue(leftoverTemps.isEmpty)
    }

    // MARK: - QS-02 (P2): Same-length in-place external edit before post-publish verify invalidates reusable revision

    func testQS02_SameLengthInPlaceEditAfterFirstPublishBlocksOverlappingTicketOverwrite() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs02-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("diagram.png")

        let payloadA = Data("AAAA_1234567890".utf8)
        let externalEdit = Data("EXT!_9876543210".utf8)
        let payloadB = Data("BBBB_OVERLAPPING".utf8)
        XCTAssertEqual(payloadA.count, externalEdit.count)

        let queue = DestinationPublicationQueue()
        let ticketA = queue.reserveTicket(for: target)
        let ticketB = queue.reserveTicket(for: target)

        // Inject a same-length in-place edit right after ticket A publishes and BEFORE A's
        // post-publication revision verification runs.
        var inPlaceEdited = false
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = { url in
            guard url == target, !inPlaceEdited else { return }
            inPlaceEdited = true
            let fd = Darwin.open(url.path, O_WRONLY | O_NOFOLLOW)
            if fd >= 0 {
                defer { Darwin.close(fd) }
                _ = externalEdit.withUnsafeBytes { raw in
                    Darwin.pwrite(fd, raw.baseAddress, raw.count, 0)
                }
            }
        }

        let stateLock = NSLock()
        var aPublishedRev: BoundedFileReader.FileRevisionSnapshot? = BoundedFileReader.FileRevisionSnapshot(
            identity: FileIdentity(device: 0, inode: 0), size: 0, modifiedSec: 0, modifiedNsec: 0
        )
        var aError: Error?
        var aSettled = false
        var bError: Error?
        var bSettled = false

        queue.enqueueConfirmedWriteWithExpectation(ticket: ticketA, to: target) { _, exp, selfRev, done in
            do {
                let rev = try PrivateFileWriter.writeAtomicWithExpectation(
                    payloadA,
                    to: target,
                    expectation: exp,
                    selfPublishedRevision: selfRev
                )
                stateLock.lock()
                aPublishedRev = rev
                aSettled = true
                stateLock.unlock()
                done(.succeeded, rev)
            } catch {
                stateLock.lock()
                aError = error
                aSettled = true
                stateLock.unlock()
                done(.failed, nil)
            }
        }

        // Wait for overlapping ticket A to publish and settle before enqueuing overlapping
        // ticket B so concurrent key-resolution threads never race B ahead of A.
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            stateLock.lock()
            defer { stateLock.unlock() }
            return aSettled
        })
        stateLock.lock()
        let capturedAError = aError
        stateLock.unlock()
        XCTAssertNil(capturedAError, "QS-02: Ticket A publish should succeed cleanly")

        queue.enqueueConfirmedWriteWithExpectation(ticket: ticketB, to: target) { _, exp, selfRev, done in
            do {
                let rev = try PrivateFileWriter.writeAtomicWithExpectation(
                    payloadB,
                    to: target,
                    expectation: exp,
                    selfPublishedRevision: selfRev
                )
                stateLock.lock()
                bSettled = true
                stateLock.unlock()
                done(.succeeded, rev)
            } catch {
                stateLock.lock()
                bError = error
                bSettled = true
                stateLock.unlock()
                done(.failed, nil)
            }
        }

        XCTAssertTrue(waitUntil(timeout: 5.0) {
            stateLock.lock()
            defer { stateLock.unlock() }
            return bSettled
        })
        XCTAssertTrue(inPlaceEdited)
        stateLock.lock()
        let capturedARev = aPublishedRev
        let capturedBError = bError
        stateLock.unlock()

        XCTAssertNil(capturedARev, "QS-02: In-place modified post-publication bytes must return nil reusable revision")
        XCTAssertNotNil(capturedBError, "QS-02: Overlapping ticket B must report a conflict instead of overwriting external edit")
        XCTAssertEqual(try Data(contentsOf: target), externalEdit, "QS-02: Independent in-place edit must survive intact")
    }

    // MARK: - QS-03 (P2): Stalled destination-key lookup shares monotonic deadline and settles cleanly

    func testQS03_StalledCanonicalDestinationKeySettlesWithTimeoutCleanupAndDrain() {
        let target = isolation.rootDirectory.appendingPathComponent("stalled-\(UUID().uuidString).md")
        let queue = DestinationPublicationQueue()
        queue.expectationCaptureTimeoutForTesting = 0.15
        queue.destinationExpectationProviderForTesting = { _ in .mustNotExist }

        let releaseStall = DispatchSemaphore(value: 0)
        queue.canonicalPathResolverForTesting = { url in
            _ = releaseStall.wait(timeout: .now() + 5.0)
            return url.path
        }

        let lock = NSLock()
        var executeCount = 0
        var observedExpectation: DestinationExpectation?
        var wroteToDisk = false

        let ticket = queue.reserveTicket(for: target)
        queue.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: target) { _, expectation, _, done in
            lock.lock()
            executeCount += 1
            observedExpectation = expectation
            lock.unlock()
            if expectation != .captureTimedOut {
                try? Data("LATE_WRITE".utf8).write(to: target)
                lock.lock()
                wroteToDisk = true
                lock.unlock()
                done(.succeeded, nil)
                return
            }
            done(.failed, nil)
        }

        // Flush must observe drained=true, failedCount=1 promptly (well before the 5s stall).
        var flushSummary: DestinationPublicationQueue.FlushSummary?
        let flushDoneLock = NSLock()
        queue.flushPendingWritesWithSummaryAsync(timeout: 2.0) { summary in
            flushDoneLock.lock()
            flushSummary = summary
            flushDoneLock.unlock()
        }

        XCTAssertTrue(waitUntil(timeout: 2.5) {
            flushDoneLock.lock()
            defer { flushDoneLock.unlock() }
            return flushSummary != nil
        })

        // Release the stalled key resolver and give it a brief moment to ensure the late key is ignored.
        releaseStall.signal()
        _ = waitUntil(timeout: 0.2) { false }

        flushDoneLock.lock()
        let summary = flushSummary
        flushDoneLock.unlock()
        lock.lock()
        let count = executeCount
        let exp = observedExpectation
        let didWrite = wroteToDisk
        lock.unlock()

        XCTAssertEqual(summary, DestinationPublicationQueue.FlushSummary(drained: true, failedCount: 1))
        XCTAssertEqual(count, 1)
        XCTAssertEqual(exp, .captureTimedOut)
        XCTAssertFalse(didWrite)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(queue.hasPendingConfirmedWrites)
    }

    // MARK: - QS-04 (P2): Automatic same-scope Follow append never emits setQuickLookFollow(true)

    @MainActor
    func testQS04_SameScopeFollowAppendPreservesReaderPauseByOmittingSetQuickLookFollow() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs04-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("log.md")
        try Data("# Log\n\nline 1\n".utf8).write(to: mdURL)

        let (vc, _, _) = makeIsolatedController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)

        var executedScripts: [String] = []
        vc.evalScriptRunnerForTesting = { script, completion in
            executedScripts.append(script)
            completion(nil, nil)
        }

        // Initial load + commit usable render + activate Follow.
        var initialFinished = false
        vc.preparePreviewOfFile(at: mdURL) { _ in initialFinished = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { initialFinished })

        let analysisGate = DispatchSemaphore(value: 0)
        let analysisEnteredLock = NSLock()
        var analysisEntered = false
        vc.imageAnalysisRunnerForTesting = { url, _, _ in
            analysisEnteredLock.lock()
            analysisEntered = true
            analysisEnteredLock.unlock()
            _ = analysisGate.wait(timeout: .now() + 3.0)
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: url.deletingLastPathComponent(),
                prefixAliases: []
            )
        }

        // Start Follow and commit initial tail state, then simulate a same-scope append.
        vc.enableFollowAndSimulateCommittedForTesting(content: "# Log\n\nline 1\n")
        let initialScriptsBeforeAppend = executedScripts.count
        let appended = "# Log\n\nline 1\n\nline 2\n"
        try Data(appended.utf8).write(to: mdURL)

        vc.triggerSameScopeAppendRenderForTesting(fullContent: appended, appendedSuffix: "\nline 2\n")
        _ = waitUntil(timeout: 2.0) {
            analysisEnteredLock.lock()
            defer { analysisEnteredLock.unlock() }
            return analysisEntered
        }
        analysisGate.signal()

        XCTAssertTrue(waitUntil(timeout: 4.0) { executedScripts.count > initialScriptsBeforeAppend })
        let appendScripts = Array(executedScripts.dropFirst(initialScriptsBeforeAppend))
        let setFollowCalls = appendScripts.filter { $0.contains("setQuickLookFollow(true)") }
        XCTAssertTrue(setFollowCalls.isEmpty,
                      "QS-04: Same-scope Follow append must NOT re-emit setQuickLookFollow(true) (scripts: \(appendScripts))")
        XCTAssertTrue(appendScripts.contains { $0.contains("setFeedbackGeneration") && $0.contains("sameDocument: true") },
                      "QS-04: Same-scope Follow append must keep sameDocument: true on setFeedbackGeneration")
    }

    // MARK: - QS-05 (P2): Find keeps one deadline and retry cap across failing poll epoch advances

    @MainActor
    func testQS05_FindSizeRecheckStopsAtRetryCapUnderContinuousEpochAdvancesAndRecoversOnStableSize() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs05-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mdURL = dir.appendingPathComponent("vol.md")
        try Data("# Failing Volume\n".utf8).write(to: mdURL)

        let (vc, _, _) = makeIsolatedController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.currentURL = mdURL
        vc.fileReadTimeoutIntervalForTesting = 2.0
        vc.maxSearchSizeRecheckAttemptsForTesting = 2

        let probeCountLock = NSLock()
        var probeCount = 0
        vc.searchSizeRecheckForTesting = { _ in
            probeCountLock.lock()
            probeCount += 1
            probeCountLock.unlock()
            Thread.sleep(forTimeInterval: 0.05)
            // Simulate background poll advancing the size observation epoch while failing!
            DispatchQueue.main.async {
                vc.bumpPreviewSizeObservationEpochForTesting(stillFailed: true)
            }
            Thread.sleep(forTimeInterval: 0.05)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }

        vc.setPreviewFileSizeStateFailedForTesting()
        vc.triggerSearchRequestForTesting()

        // Must settle cleanly into a search size-check failure notice after at most 1 + 2 = 3 probes.
        XCTAssertTrue(waitUntil(timeout: 4.0) {
            vc.hasVisibleFailureNoticeForTesting(kind: .search)
        }, "QS-05: Repeated failing epoch advances must settle to search failure recovery instead of looping forever")

        probeCountLock.lock()
        let finalProbes = probeCount
        probeCountLock.unlock()
        XCTAssertLessThanOrEqual(finalProbes, 3, "QS-05: Probe count must be bounded by retry cap")

        // Case 2: Recovery to a stable size during the retry window immediately launches host search.
        var launchedURL: URL?
        vc.searchDocumentOutcomeOpener = { url, done in
            launchedURL = url
            done(.confirmed)
        }
        var secondPassCalls = 0
        vc.searchSizeRecheckForTesting = { _ in
            secondPassCalls += 1
            if secondPassCalls == 1 {
                DispatchQueue.main.async {
                    vc.setPreviewFileSizeStableForTesting(256)
                }
                Thread.sleep(forTimeInterval: 0.05)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return 256
        }
        vc.setPreviewFileSizeStateFailedForTesting()
        vc.triggerSearchRequestForTesting()
        XCTAssertTrue(waitUntil(timeout: 4.0) { launchedURL != nil },
                      "QS-05: Newer stable size arriving during retry window must be accepted immediately")
    }

    // MARK: - QS-06 (P2): Collector generates distinct raw aliases without colliding plot%20A.png and plot%2520A.png

    func testQS06_CollectorAndAliasMapKeepPercentEncodedRawSpellingsSeparate() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs06-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pngA = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01])
        let pngB = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x02])
        let fileA = dir.appendingPathComponent("plot A.png")
        let mdURL = dir.appendingPathComponent("doc.md")
        try pngA.write(to: fileA)

        let md = "<img src=\"plot%20A.png\">\n<img src=\"plot%2520A.png\">\n"
        try Data(md.utf8).write(to: mdURL)

        // When only `plot A.png` exists, only `plot%20A.png` receives an alias; `plot%2520A.png` does NOT.
        let resultMissing = MarkdownImageDataCollector.analyze(
            from: mdURL,
            content: md,
            limits: .default,
            includeInlinePayload: true
        )
        XCTAssertNotNil(resultMissing.inlinePayload.aliases["plot%20A.png"])
        XCTAssertNil(resultMissing.inlinePayload.aliases["plot%2520A.png"])

        // When both `plot A.png` and literal `plot%20A.png` exist, they map to TWO distinct assets.
        let fileB = dir.appendingPathComponent("plot%20A.png")
        try pngB.write(to: fileB)
        let resultBoth = MarkdownImageDataCollector.analyze(
            from: mdURL,
            content: md,
            limits: .default,
            includeInlinePayload: true
        )
        let idA = try XCTUnwrap(resultBoth.inlinePayload.aliases["plot%20A.png"])
        let idB = try XCTUnwrap(resultBoth.inlinePayload.aliases["plot%2520A.png"])
        XCTAssertNotEqual(idA, idB)
        XCTAssertNotEqual(resultBoth.inlinePayload.assets[idA], resultBoth.inlinePayload.assets[idB])
    }

    // MARK: - QS-07 (P2): Restored report with missing custom diagnostics withholds uploaded receipt link/reference

    @MainActor
    func testQS07_RestoredUploadWithMissingCustomDiagnosticsWithholdsReceiptUntilRebuilt() throws {
        let jobsDir = isolation.rootDirectory.appendingPathComponent("qs07-jobs", isDirectory: true)
        let stageDir = isolation.rootDirectory.appendingPathComponent("qs07-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = jobsDir
        IncidentDraft.attachmentDirectoryOverride = stageDir

        for visibility in ["public", "private"] {
            let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed)
            let draft = IncidentDraft(incident)
            draft.notes = String(repeating: "Long note detail ", count: 50) // >600 chars
            draft.includeDocument = true
            draft.includeDiagnostics = true
            draft.customDiagnostics = "EDITED_DIAGNOSTICS_SECRET_CONTENT"
            draft.shareAttachment = (visibility == "public")
            draft.materialContext = FeedbackMaterialContext(
                document: "# Doc\n",
                sample: nil,
                originalURL: nil,
                provenance: "test",
                displayName: "qs07.md"
            )
            let zipURL = try draft.prepareDocumentAttachment()
            let zipSHA = try XCTUnwrap(draft.attachmentZipSHA256)
            let job = try FeedbackAttachmentJob.prepare(draft, zip: zipURL, expectedZipSHA256: zipSHA)
            let zipBytes = try Data(contentsOf: job.zip)
            let receipt = try makeReceipt(id: hexID(visibility == "public" ? "7" : "8"), zipBytes: zipBytes, visibility: visibility)

            _ = try FeedbackAttachmentJob.updateMetadataCAS(incident: job.incident.id, expectedKey: job.key) { cur in
                cur.receipt = receipt
                cur.uploadState = .uploaded
                return true
            }

            // Delete the custom diagnostics sidecar so restoration turns diagnostics off and flags review.
            try FileManager.default.removeItem(at: job.diagnosticsFile)
            let restoredJob = try XCTUnwrap(FeedbackAttachmentJob.load(job.incident.id))
            let restored = restoredJob.draft()

            XCTAssertTrue(restored.requiresDiagnosticsReview)
            XCTAssertFalse(restored.includeDiagnostics)
            XCTAssertEqual(restored.preparedAttachmentJobKey, job.key, "QS-07: Must retain job key for deletion")
            XCTAssertNil(restored.uploadedAttachment, "QS-07: Must withhold public receipt URL on mismatched restored diagnostics")
            XCTAssertNil(restored.uploadedAttachmentReference, "QS-07: Must withhold private receipt reference on mismatched restored diagnostics")
            XCTAssertNil(restored.effectiveUploadedAttachmentURL)
            XCTAssertNil(restored.effectiveUploadedAttachmentReference)
            XCTAssertFalse(restored.finalReportText.contains(receipt.reference))
            if let url = receipt.url {
                XCTAssertFalse(restored.finalReportText.contains(url.absoluteString))
            }
        }
    }

    // MARK: - QS-08 (P2): Usage preference failure captures cached preferences without blocking main thread

    @MainActor
    func testQS08_UsagePreferenceFailureUsesCachedPreferencesWithoutDiskProbe() {
        let storeURL = isolation.rootDirectory.appendingPathComponent("qs08-prefs.plist")
        let store = SharedPreferenceStore(fileURL: storeURL, alwaysReload: false)
        let suite = "com.xykong.Markdown.test.qs08.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let prefs = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false)

        // Force disk reads on `store` to stall for 3 seconds if accidentally touched synchronously!
        let stallSem = DispatchSemaphore(value: 0)
        var diskReadHit = false
        store.diskDataReaderForTesting = { _ in
            diskReadHit = true
            _ = stallSem.wait(timeout: .now() + 3.0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        let prevProvider = ErrorFeedback.preferenceProvider
        ErrorFeedback.preferenceProvider = { prefs }
        defer {
            stallSem.signal()
            ErrorFeedback.preferenceProvider = prevProvider
        }

        var presentedIncident: ErrorIncident?
        var presentedTitle: String?
        let start = ProcessInfo.processInfo.systemUptime
        UsageTelemetry.preferenceFailurePresenterForTesting = { incident, _, title, _ in
            presentedIncident = incident
            presentedTitle = title
        }
        UsageTelemetry.showPreferenceFailure(requestedEnabled: false)
        let elapsed = ProcessInfo.processInfo.systemUptime - start

        XCTAssertNotNil(presentedIncident)
        XCTAssertEqual(presentedIncident?.stage, "usage-disable")
        XCTAssertEqual(presentedTitle, ErrorFeedback.text("Turn Off Usage Statistics"))
        XCTAssertFalse(diskReadHit, "QS-08: showPreferenceFailure must use cached preferences without synchronous disk reads")
        XCTAssertLessThan(elapsed, 0.5)
    }

    // MARK: - QS-09 (P3): Review controls prepare defaults early, keep empty cleared notes, and gate App version on diagnostics

    @MainActor
    func testQS09_AlertReviewControlsMatchDecodedURLInBothCheckboxStatesAndPreserveClearedEmptyNotes() throws {
        let incident = ErrorIncident(
            kind: .usageSettings,
            source: .app,
            environment: ["appVersion": "9.9.999"],
            stage: "usage-disable"
        )
        let draft = IncidentDraft(incident)
        let controls = IncidentFeedbackControls(draft: draft)

        // Initial state (diagnostics ON): review preview and URL both include App version.
        XCTAssertTrue(controls.previewedReviewReportForTesting().contains("9.9.999"))

        // Turn diagnostics OFF: untouched auto-generated notes drop App version immediately.
        controls.setIncludeDiagnosticsForTesting(false)
        let previewOff = controls.previewedReviewReportForTesting()
        XCTAssertFalse(previewOff.contains("9.9.999"), "QS-09: Disabling diagnostics must omit automatic App version from preview")
        let urlOff = draft.incident.feedbackURL(
            includeDiagnostics: draft.includeDiagnostics,
            notes: draft.notes,
            customDiagnostics: draft.customDiagnostics
        )
        let bodyOff = URLComponents(url: urlOff, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertFalse(bodyOff.contains("9.9.999"), "QS-09: Disabling diagnostics must omit automatic App version from decoded URL")

        // User explicitly clears notes to "" in Review Feedback -> choosing Report must NOT re-inject defaults!
        controls.applyReviewedNotesForTesting("")
        draft.prepareDefaultContent()
        XCTAssertEqual(draft.notes, "", "QS-09: Cleared reviewed notes must remain empty")
        let urlEmpty = draft.incident.feedbackURL(
            includeDiagnostics: false,
            notes: draft.notes,
            customDiagnostics: nil
        )
        let bodyEmpty = URLComponents(url: urlEmpty, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertFalse(bodyEmpty.contains("Observed problem:"))
        XCTAssertFalse(bodyEmpty.contains("9.9.999"))
    }

    // MARK: - QS-10 (P3): Failed second preview resets working truncation flag & read limit

    @MainActor
    func testQS10_FailedSecondPreviewResetsWorkingTruncationFlagAndZeroInset() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("qs10-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bigURL = dir.appendingPathComponent("big.md")
        let badURL = dir.appendingPathComponent("missing.md")
        try Data(String(repeating: "A", count: 4096).utf8).write(to: bigURL)

        let (vc, _, _) = makeIsolatedController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)

        // First preview: truncated Markdown document (read with tiny 16-byte limit).
        vc.prepareFileReaderForTesting = { url, _, _ in
            if url == bigURL {
                return try PreviewFileReader.read(url, limit: 16)
            }
            throw CocoaError(.fileReadNoSuchFile)
        }
        var done1 = false
        vc.preparePreviewOfFile(at: bigURL) { _ in done1 = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { done1 })
        XCTAssertTrue(vc.workingPreviewIsTruncatedForTesting)

        // Second preview: unreadable file fails on first read.
        var done2 = false
        vc.preparePreviewOfFile(at: badURL) { _ in done2 = true }
        XCTAssertTrue(waitUntil(timeout: 4.0) { done2 })
        XCTAssertFalse(vc.workingPreviewIsTruncatedForTesting, "QS-10: Working truncation flag must reset on new document")

        // Resize across compact threshold -> must NOT reserve 52pt inset or show truncation banner.
        vc.view.frame = NSRect(x: 0, y: 0, width: 320, height: 400)
        vc.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(vc.truncationBottomInsetForTesting, 0, "QS-10: Failed second preview must have 0 bottom inset")
        XCTAssertFalse(vc.isTruncationLabelVisibleForTesting, "QS-10: Failed second preview must not show stale truncation banner")
    }

    // MARK: - QS-11 (P3): Quick Look fallback messages distinguish GitHub browser vs FluxMarkdown review across all 6 locales

    @MainActor
    func testQS11_FallbackMessagesDistinguishDirectGitHubVsHostReviewAcrossAllSixLocales() {
        let transports: [ErrorFeedback.QuickLookFeedbackTransport] = [.directGitHub, .hostReview]
        for lang in ["ar", "de", "en", "es", "fr", "zh-Hans"] {
            LocalizationManager.bootstrapInProcess(initialPreference: lang)
            var seenMessages = Set<String>()
            for transport in transports {
                for unconfirmed in [false, true] {
                    let key = IncidentNotice.fallbackStatusKey(
                        transport: transport,
                        unconfirmed: unconfirmed,
                        isQuickLookFallback: true
                    )
                    let localized = ErrorFeedback.text(key)
                    XCTAssertFalse(localized.isEmpty)
                    if lang != "en" {
                        XCTAssertNotEqual(localized, key, "QS-11: Missing \(lang) translation for key: \(key)")
                    }
                    seenMessages.insert(localized)
                }
            }
            XCTAssertEqual(seenMessages.count, 4, "QS-11: All 4 (transport x unconfirmed) outcomes must produce distinct localized copy in \(lang)")
        }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")

        // Verify IncidentReportWindow carries directGitHub unconfirmed copy (browser page, not report window).
        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .quicklook, phase: .failed))
        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        win.updateStatus(failed: true, unconfirmed: true, deliveryTransport: .directGitHub)
        XCTAssertTrue(win.statusTextForTesting.contains("browser") || win.statusTextForTesting.contains("GitHub"))
        XCTAssertFalse(win.statusTextForTesting.contains("report window"))

        // And hostReview failure copy references FluxMarkdown review (not feedback page).
        win.updateStatus(failed: true, unconfirmed: false, deliveryTransport: .hostReview)
        XCTAssertTrue(win.statusTextForTesting.contains("FluxMarkdown"))
        XCTAssertFalse(win.statusTextForTesting.contains("feedback page"))
    }

    // MARK: - QS-12 (P3): Correcting plist value type ("18" -> 18) advances SharedPreferenceStore revision

    func testQS12_StringToIntegerPreferenceCorrectionAdvancesRevision() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("qs12-prefs.plist")
        let stringPlist = try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": "18"],
            format: .binary,
            options: 0
        )
        try stringPlist.write(to: plistURL)

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        XCTAssertEqual(AppearancePreference.validatedBaseFontSize(store.object(forKey: "baseFontSize")), 14.0)
        let revBefore = store.currentCacheRevisionForTesting

        // Replace string "18" with integer 18 in the plist (different mtime/inode).
        Thread.sleep(forTimeInterval: 0.02)
        let intPlist = try PropertyListSerialization.data(
            fromPropertyList: ["baseFontSize": 18],
            format: .binary,
            options: 0
        )
        try intPlist.write(to: plistURL, options: .atomic)

        let lock = NSLock()
        var refreshedChanged: Bool?
        store.refreshAsync { changed, _ in
            lock.lock()
            refreshedChanged = changed
            lock.unlock()
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            lock.lock()
            defer { lock.unlock() }
            return refreshedChanged != nil
        })
        lock.lock()
        let changed = refreshedChanged
        lock.unlock()
        let revAfter = store.currentCacheRevisionForTesting

        XCTAssertEqual(changed, true, "QS-12: Correcting string \"18\" -> integer 18 must report changed=true")
        XCTAssertGreaterThan(revAfter, revBefore, "QS-12: Type correction must advance cacheRevision")
        XCTAssertEqual(AppearancePreference.validatedBaseFontSize(store.object(forKey: "baseFontSize")), 18.0)

        // Also verify boolean true vs integer 1 are distinct plist values.
        XCTAssertFalse(SharedPreferenceStore.plistValuesEqual(NSNumber(value: true), NSNumber(value: 1)))
        XCTAssertTrue(SharedPreferenceStore.plistValuesEqual(NSNumber(value: true), NSNumber(value: true)))
    }

    // MARK: - QS-13 (P3): ShortcutProbe monotonic budget ignores wall-clock adjustments

    func testQS13_ShortcutProbeMonotonicBudgetIgnoresWallClockShifts() {
        var monotonicNanos: UInt64 = 1_000_000_000
        var sleepTicks: [TimeInterval] = []

        // Even while elapsed monotonic time advances strictly in 0.05s steps for 0.12s total,
        // waitForFinderFrontmost stops at exact 0.12s budget and bounds the final sleep to 0.02s.
        let found = QuickLookShortcutProbeScanner.waitForFinderFrontmost(
            timeoutSeconds: 0.12,
            pollIntervalSeconds: 0.05,
            now: { monotonicNanos },
            isFinderFrontmost: { false },
            sleepFor: { step in
                sleepTicks.append(step)
                monotonicNanos += UInt64(step * 1_000_000_000.0)
            }
        )
        XCTAssertFalse(found)
        XCTAssertEqual(sleepTicks.count, 3)
        XCTAssertEqual(sleepTicks[0], 0.05, accuracy: 0.001)
        XCTAssertEqual(sleepTicks[1], 0.05, accuracy: 0.001)
        XCTAssertEqual(sleepTicks[2], 0.02, accuracy: 0.001)

        // Scan budget only expires when monotonic clock crosses +1.0s.
        var scanNanos: UInt64 = 50_000_000_000
        let budget = QuickLookShortcutProbeScanner.MonotonicBudget(durationSeconds: 1.0, now: { scanNanos })
        XCTAssertFalse(budget.isExpired)
        scanNanos += 999_999_999
        XCTAssertFalse(budget.isExpired)
        scanNanos += 1
        XCTAssertTrue(budget.isExpired)
    }
}
