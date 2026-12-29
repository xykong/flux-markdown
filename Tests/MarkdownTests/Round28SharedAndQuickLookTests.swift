import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

final class Round28SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r28-shared")
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.replacementConfirmationProviderForTesting = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.detachedSaveFailurePresenterForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        FeedbackAttachmentJob.directoryOverride = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        DestinationPublicationQueue.shared.destinationExpectationProviderForTesting = nil
        IncidentNotice.saveReportDestinationProvider = nil
        IncidentNotice.replacementConfirmationProviderForTesting = nil
        IncidentNotice.saveReportFileWriterForTesting = nil
        IncidentNotice.beforeSaveReportWriteHookForTesting = nil
        IncidentNotice.detachedSaveFailurePresenterForTesting = nil
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.quickLookTrackingRetrySenderForTesting = nil
        ErrorFeedback.quickLookPreferenceTimeoutForTesting = nil
        ErrorFeedback.confirmPrepareMaterialsForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        FeedbackAttachmentJob.directoryOverride = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.xykong.Markdown.tests.r28.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeIsolatedPreviewController(
        store: SharedPreferenceStore? = nil,
        defaults: UserDefaults? = nil
    ) -> PreviewViewController {
        let d = defaults ?? makeIsolatedDefaults()
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let s = store ?? SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        let prefs = AppearancePreference(sharedStore: s, localStore: d, migrateFromAppGroup: false, reportSaveFailures: false)
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.physicalReloadTracker = PreviewViewController.PhysicalReloadSlotTracker()
        vc.physicalPrepareTracker = PreviewViewController.PhysicalReloadSlotTracker()
        return vc
    }

    private func waitUntil(timeout: TimeInterval = 3.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func waitDrained(_ queue: DestinationPublicationQueue, timeout: TimeInterval = 3.0) -> Bool {
        var drained = false
        queue.flushPendingWritesAsync(timeout: timeout) { ok in
            drained = ok
        }
        return waitUntil(timeout: timeout + 0.5) { drained }
    }

    private func makeSparseRevision(name: String, size: UInt64) throws -> PreviewFileRevision {
        let u = isolation.rootDirectory.appendingPathComponent(name)
        FileManager.default.createFile(atPath: u.path, contents: Data())
        let fh = try FileHandle(forWritingTo: u)
        try fh.truncate(atOffset: size)
        try fh.close()
        return try PreviewFileReader.revision(at: u)
    }

    private func pumpMainRunLoop(until seconds: TimeInterval, stopWhen: (() -> Bool)? = nil) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if stopWhen?() == true { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: - Q28-01 (P1): Overlapping exports must not overwrite another app's intervening save

    func testQ28_01_InterveningExternalSaveAfterMoveIsNotGrantedAsSelfPublishedRevision() throws {
        let queue = DestinationPublicationQueue()
        let dest = isolation.rootDirectory.appendingPathComponent("q28-01-diagram.png")
        let externalFile = isolation.rootDirectory.appendingPathComponent("q28-01-external-save.png")
        let externalBytes = Data("EXTERNAL_APP_SAVE_BYTES".utf8)
        try externalBytes.write(to: externalFile)

        // Reserve BOTH overlapping tickets while destination does not exist.
        let ticketA = queue.reserveTicket(for: dest)
        let ticketB = queue.reserveTicket(for: dest)

        // Model an external application replacing `dest` right after A moves its staging file
        // and right before A samples `lstatRevision(at: dest)`.
        var injectedExternalOnce = false
        PrivateFileWriter.lstatRevisionProviderForTesting = { url in
            if url == dest && !injectedExternalOnce {
                injectedExternalOnce = true
                // Replace `dest` on disk with an independent inode containing externalBytes.
                let tmp = externalFile.deletingLastPathComponent().appendingPathComponent("ext-\(UUID().uuidString).tmp")
                try? externalBytes.write(to: tmp)
                _ = tmp.withUnsafeFileSystemRepresentation { src in
                    dest.withUnsafeFileSystemRepresentation { dst in
                        guard let src, let dst else { return Int32(-1) }
                        return Darwin.rename(src, dst)
                    }
                }
            }
            var st = stat()
            let rc = url.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return -1 }
                return Darwin.lstat(p, &st)
            }
            guard rc == 0 else { return nil }
            return BoundedFileReader.FileRevisionSnapshot(st)
        }
        defer { PrivateFileWriter.lstatRevisionProviderForTesting = nil }

        let expA = expectation(description: "ticket A finishes")
        var publishedRevFromA: BoundedFileReader.FileRevisionSnapshot? = nil
        queue.enqueueConfirmedWriteWithExpectation(ticket: ticketA, to: dest) { _, expectation, selfPub, done in
            do {
                let rev = try PrivateFileWriter.writeAtomicWithExpectation(
                    Data("EXPORT_A_BYTES".utf8),
                    to: dest,
                    expectation: expectation,
                    selfPublishedRevision: selfPub
                )
                publishedRevFromA = rev
                done(.succeeded, rev)
            } catch {
                done(.failed, nil)
            }
            expA.fulfill()
        }
        wait(for: [expA], timeout: 3.0)
        XCTAssertTrue(injectedExternalOnce)
        XCTAssertNil(publishedRevFromA, "Q28-01: Must return nil reusable revision when destination no longer matches open staging descriptor")
        XCTAssertEqual(try Data(contentsOf: dest), externalBytes)

        // Ticket B (also reserved as .mustNotExist) MUST NOT silently replace the external app's save!
        let expB = expectation(description: "ticket B refuses external save")
        var errorB: Error?
        queue.enqueueConfirmedWriteWithExpectation(ticket: ticketB, to: dest) { _, expectation, selfPub, done in
            XCTAssertNil(selfPub, "Q28-01: Queue must not grant selfPublishedRevision from unverified path sample")
            do {
                let rev = try PrivateFileWriter.writeAtomicWithExpectation(
                    Data("EXPORT_B_BYTES".utf8),
                    to: dest,
                    expectation: expectation,
                    selfPublishedRevision: selfPub
                )
                done(.succeeded, rev)
            } catch {
                errorB = error
                done(.failed, nil)
            }
            expB.fulfill()
        }
        wait(for: [expB], timeout: 3.0)
        XCTAssertEqual(errorB as? DestinationPublicationError, .destinationAlreadyExists)
        XCTAssertEqual(try Data(contentsOf: dest), externalBytes, "Q28-01: External application's save must survive intact")

        // Positive control: two ordinary overlapping saves with NO intervening external replacement
        // DO prove identity via open staging fd and allow ticket B2 to supersede A2 cleanly.
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        let dest2 = isolation.rootDirectory.appendingPathComponent("q28-01-ordinary.png")
        let ticketA2 = queue.reserveTicket(for: dest2)
        let ticketB2 = queue.reserveTicket(for: dest2)
        let expA2 = expectation(description: "ordinary A2")
        let expB2 = expectation(description: "ordinary B2")
        queue.enqueueConfirmedWriteWithExpectation(ticket: ticketA2, to: dest2) { _, exp, selfPub, done in
            do {
                let rev = try PrivateFileWriter.writeAtomicWithExpectation(Data("ORD_A".utf8), to: dest2, expectation: exp, selfPublishedRevision: selfPub)
                XCTAssertNotNil(rev)
                done(.succeeded, rev)
            } catch {
                XCTFail("Ordinary A2 failed: \(error)")
                done(.failed, nil)
            }
            expA2.fulfill()
        }
        wait(for: [expA2], timeout: 3.0)
        queue.enqueueConfirmedWriteWithExpectation(ticket: ticketB2, to: dest2) { _, exp, selfPub, done in
            XCTAssertNotNil(selfPub)
            do {
                let rev = try PrivateFileWriter.writeAtomicWithExpectation(Data("ORD_B".utf8), to: dest2, expectation: exp, selfPublishedRevision: selfPub)
                done(.succeeded, rev)
            } catch {
                XCTFail("Ordinary B2 failed: \(error)")
                done(.failed, nil)
            }
            expB2.fulfill()
        }
        wait(for: [expB2], timeout: 3.0)
        XCTAssertEqual(try Data(contentsOf: dest2), Data("ORD_B".utf8))
    }

    // MARK: - Q28-02 (P2): Non-overlapping replace succeeds on approval, preserves file on cancel, rejects concurrent change

    @MainActor
    func testQ28_02_ReportAndPDFWritersAllowConfirmedReplaceDistinguishCancelAndRejectConcurrentChange() throws {
        // 1) IncidentReportWindow saveReport: two non-overlapping saves to the same file
        let reportURL = isolation.rootDirectory.appendingPathComponent("q28-02-report.md")
        let queue = DestinationPublicationQueue()
        let draft = IncidentDraft(ErrorFeedback.capture(.renderer, stage: "q28-02"))
        draft.notes = "First snapshot notes"
        let win = IncidentReportWindow(draft: draft)
        openedWindows.append(win)
        win.reportPublicationQueue = queue
        win.saveReportDestinationProviderForTesting = { reportURL }

        // Save #1 (absent destination -> succeeds without confirmation prompt)
        var confirmCalls = 0
        win.replacementConfirmationProviderForTesting = { _, _ in
            confirmCalls += 1
            return true
        }
        win.saveReportForTesting()
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: reportURL.path) } && waitDrained(queue))
        XCTAssertEqual(confirmCalls, 0)
        let firstBytes = try Data(contentsOf: reportURL)
        XCTAssertTrue(String(decoding: firstBytes, as: UTF8.self).contains("First snapshot notes"))

        // Save #2 (existing unchanged destination after queue drained -> Replace approved -> succeeds!)
        win.setNotesForTesting("Second snapshot notes")
        win.saveReportForTesting()
        XCTAssertTrue(waitUntil { confirmCalls == 1 } && waitDrained(queue))
        let secondBytes = try Data(contentsOf: reportURL)
        XCTAssertTrue(String(decoding: secondBytes, as: UTF8.self).contains("Second snapshot notes"))

        // Save #3 (user cancels Replace -> file stays intact, NO failure banner!)
        win.setNotesForTesting("Third cancelled notes")
        win.replacementConfirmationProviderForTesting = { _, _ in
            confirmCalls += 1
            return false
        }
        var detachedFailures = 0
        win.detachedSaveFailurePresenterForTesting = { _, _, _, _, _ in detachedFailures += 1 }
        win.saveReportForTesting()
        XCTAssertTrue(waitUntil { confirmCalls == 2 } && waitDrained(queue))
        XCTAssertEqual(try Data(contentsOf: reportURL), secondBytes, "Cancel must leave existing report intact")
        XCTAssertEqual(detachedFailures, 0, "Cancel must stay distinct from failure")

        // Save #4 (file mutates AFTER Replace consent -> must reject and preserve external edit!)
        let externalReport = Data("CONCURRENT_EXTERNAL_REPORT_EDIT".utf8)
        win.replacementConfirmationProviderForTesting = { _, _ in
            confirmCalls += 1
            try? externalReport.write(to: reportURL, options: .atomic)
            return true
        }
        win.setNotesForTesting("Fourth stale notes")
        win.saveReportForTesting()
        XCTAssertTrue(waitUntil { confirmCalls == 3 } && waitDrained(queue))
        XCTAssertEqual(try Data(contentsOf: reportURL), externalReport, "Changed file after consent must produce conflict")

        // 2) PDFPrintOperationRunner (production PDF writer): non-overlapping replace + cancel + conflict
        let pdfDest = isolation.rootDirectory.appendingPathComponent("q28-02-export.pdf")
        let pdfQueue = DestinationPublicationQueue()
        let firstPDF = Data("%PDF-1.4 FIRST".utf8)
        let secondPDF = Data("%PDF-1.4 SECOND".utf8)
        let thirdPDF = Data("%PDF-1.4 THIRD".utf8)

        func runPDFCommit(
            bytes: Data,
            confirm: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
        ) -> (succeeded: Bool, cancelled: Bool) {
            let staging = isolation.rootDirectory.appendingPathComponent(".flux-pdf-\(UUID().uuidString).pdf")
            try? bytes.write(to: staging)
            let ticket = pdfQueue.reserveTicket(for: pdfDest)
            let arbiter = PDFPublicationArbiter()
            var succeeded = false
            var cancelled = false
            let exp = expectation(description: "pdf commit")
            let runner = PDFPrintOperationRunner(
                stagingURL: staging,
                destinationURL: pdfDest,
                protectedInputURLs: [],
                protectedInputIdentity: nil,
                ioQueue: DispatchQueue(label: "test.q28-02.pdf.\(UUID().uuidString)"),
                arbiter: arbiter,
                destinationTicket: ticket,
                destinationExpectation: nil,
                publicationQueue: pdfQueue,
                hostWindow: nil,
                replaceConfirmationProvider: confirm,
                beginCommit: nil,
                onCancelled: {
                    cancelled = true
                    exp.fulfill()
                },
                completion: { ok in
                    succeeded = ok
                    exp.fulfill()
                }
            )
            runner.printOperationDidRun(NSPrintOperation(), success: true, contextInfo: nil)
            wait(for: [exp], timeout: 3.0)
            _ = waitDrained(pdfQueue)
            return (succeeded, cancelled)
        }

        // First PDF save (absent)
        let r1 = runPDFCommit(bytes: firstPDF, confirm: { _, _ in true })
        XCTAssertTrue(r1.succeeded && !r1.cancelled)
        XCTAssertEqual(try Data(contentsOf: pdfDest), firstPDF)

        // Second non-overlapping PDF save (approved Replace)
        var pdfConfirmCount = 0
        let r2 = runPDFCommit(bytes: secondPDF, confirm: { _, _ in
            pdfConfirmCount += 1
            return true
        })
        XCTAssertEqual(pdfConfirmCount, 1)
        XCTAssertTrue(r2.succeeded && !r2.cancelled)
        XCTAssertEqual(try Data(contentsOf: pdfDest), secondPDF)

        // Third PDF save (user cancels Replace -> distinct cancellation, previous PDF intact)
        let r3 = runPDFCommit(bytes: thirdPDF, confirm: { _, _ in false })
        XCTAssertTrue(!r3.succeeded && r3.cancelled)
        XCTAssertEqual(try Data(contentsOf: pdfDest), secondPDF)

        // Fourth PDF save (file changes after consent -> conflict failure, preserves external PDF)
        let externalPDF = Data("%PDF-1.4 EXTERNAL_CHANGE".utf8)
        let r4 = runPDFCommit(bytes: thirdPDF, confirm: { _, _ in
            try? externalPDF.write(to: pdfDest, options: .atomic)
            return true
        })
        XCTAssertTrue(!r4.succeeded && !r4.cancelled)
        XCTAssertEqual(try Data(contentsOf: pdfDest), externalPDF)
    }

    // MARK: - Q28-03 (P2): Stopping Follow cancels forced Start/Resume tail during image analysis

    func testQ28_03_StoppingFollowCancelsForcedStartTailDuringImageAnalysisAndPreservesHead() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("q28-03.md")
        try "# Head Content\n".write(to: docURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)

        var submittedScripts: [String] = []
        vc.asyncScriptRunnerForTesting = { script, done in
            submittedScripts.append(script)
            DispatchQueue.main.async {
                done(.success(["status": ["status": "completed"]]))
            }
        }

        let prepExp = expectation(description: "initial head prepare")
        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { submittedScripts.count == 1 })
        XCTAssertTrue(submittedScripts[0].contains("Head Content"))

        // Suspend image analysis ONLY on the forced Follow tail render.
        let hookLock = NSLock()
        var tailAnalysisEntered = false
        let releaseTailAnalysis = DispatchSemaphore(value: 0)
        var shouldSuspendAnalysis = false
        vc.beforeImageAnalysisCompleteForTesting = {
            hookLock.lock()
            let suspend = shouldSuspendAnalysis
            if suspend {
                shouldSuspendAnalysis = false
                tailAnalysisEntered = true
            }
            hookLock.unlock()
            if suspend {
                _ = releaseTailAnalysis.wait(timeout: .now() + 5.0)
            }
        }

        // First reload (forced Start Follow tail) returns a tail snapshot; second reload (head after Stop) fails!
        let tailRev = try makeSparseRevision(name: "q28-03-tail-rev.md", size: 3_000_000)
        var readIndex = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
            readIndex += 1
            if following {
                hookLock.lock()
                shouldSuspendAnalysis = true
                hookLock.unlock()
                return PreviewFileReader.Snapshot(
                    content: "# Tail Content\n",
                    isTruncated: false,
                    revision: tailRev,
                    startByte: 1_000_000,
                    startLine: 500,
                    tailCheckpoint: nil,
                    bytesScanned: 0,
                    prefixScanBounded: false,
                    encoding: .utf8
                )
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }

        // Start Follow -> tail read finishes -> enters image analysis and suspends.
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            hookLock.lock()
            let entered = tailAnalysisEntered
            hookLock.unlock()
            return entered
        })

        // User stops Follow while forced tail is still in image analysis; replacement head read fails.
        vc.userStopsFollowingForTesting()
        XCTAssertFalse(vc.isFollowEnabledForTesting)

        // Release the suspended forced tail analysis -> MUST NOT submit or commit tail!
        releaseTailAnalysis.signal()
        pumpMainRunLoop(until: 0.35)

        XCTAssertEqual(submittedScripts.count, 1, "Q28-03: Stopped forced Follow tail must not submit to WebView")
        XCTAssertFalse(submittedScripts.contains(where: { $0.contains("Tail Content") }))
        XCTAssertEqual(vc.displayedWindowStartByteForTesting, 0, "Q28-03: Old head window must survive failed replacement head read")
        XCTAssertEqual(vc.pendingMarkdownForTesting, "# Head Content\n")
    }

    // MARK: - Q28-04 (P2): Paused Follow link handoff rechecks file size and routes oversized growth to Finder

    func testQ28_04_PausedFollowLinkRecoveryRechecksSizeAndRoutesOversizedGrowthToFinder() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("q28-04.md")
        try "# Link Doc\n[local](other.md)\n".write(to: docURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in
            DispatchQueue.main.async {
                done(.success(["status": ["status": "completed"]]))
            }
        }

        let prepExp = expectation(description: "prepare 3 MiB doc")
        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Start Follow and transition into paused + linesWaiting while cached size is still `.stable(3 MiB)`.
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in nil }
        vc.startFollowingForTesting()
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                cb(["active": true, "paused": true, "selected": false, "copying": false], nil)
            } else {
                cb(nil, nil)
            }
        }
        let oversizedRev = try makeSparseRevision(name: "q28-04-oversized-rev.md", size: 33 * 1024 * 1024)
        vc.waitingLinesRevisionProviderForTesting = { _ in oversizedRev }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { vc.isFollowPausedForTesting && vc.isFollowLinesWaitingForTesting })

        // Inject 33 MiB size result on the fresh preflight probe, plus track host open & Finder recovery.
        var hostOpenCount = 0
        vc.readingDocumentOutcomeOpener = { _, completion in
            hostOpenCount += 1
            completion(.confirmed)
        }
        var recheckCount = 0
        vc.readingLimitRecheckForTesting = { _ in
            recheckCount += 1
            return UInt64(33 * 1024 * 1024)
        }

        // Trigger local link click -> link recovery notice -> click Open in FluxMarkdown.
        vc.triggerLinkClickForTesting("other.md")
        XCTAssertTrue(waitUntil {
            vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .link })
        })
        vc.triggerOpenInAppFromLinkFailureForTesting()
        XCTAssertTrue(waitUntil { recheckCount == 1 })
        pumpMainRunLoop(until: 0.2)

        XCTAssertEqual(hostOpenCount, 0, "Q28-04: Oversized paused file must not launch host app")
        XCTAssertTrue(
            vc.currentAllNoticesForTesting().contains(where: {
                $0.primaryRecoveryTitleForTesting == ErrorFeedback.text(PreviewLimitNotice.revealTitle)
            }),
            "Q28-04: Oversized paused link handoff must offer Reveal in Finder recovery"
        )
    }

    // MARK: - Q28-05 (P2): Incomplete trailing UTF-16 high surrogate must not blank the tail

    func testQ28_05_UTF16TrailingUnmatchedHighSurrogatePreservesVisibleLineAndRendersEmojiOnCompletion() throws {
        for (label, encoding, bomBytes, isBigEndian) in [
            ("utf16le", String.Encoding.utf16LittleEndian, Data([0xFF, 0xFE]), false),
            ("utf16be", String.Encoding.utf16BigEndian, Data([0xFE, 0xFF]), true),
        ] {
            func encodeUnits(_ text: String) -> Data {
                var out = Data()
                for u in text.utf16 {
                    if isBigEndian {
                        out.append(UInt8((u >> 8) & 0xFF))
                        out.append(UInt8(u & 0xFF))
                    } else {
                        out.append(UInt8(u & 0xFF))
                        out.append(UInt8((u >> 8) & 0xFF))
                    }
                }
                return out
            }
            func encodeSingleUnit(_ u: UInt16) -> Data {
                isBigEndian ? Data([UInt8((u >> 8) & 0xFF), UInt8(u & 0xFF)]) : Data([UInt8(u & 0xFF), UInt8((u >> 8) & 0xFF)])
            }

            let url = isolation.rootDirectory.appendingPathComponent("q28-05-\(label).md")
            // Long prefix line spanning cut + newline + visible line + blank line + unmatched high surrogate (0xD83D for 😀).
            let prefixLine = String(repeating: "a", count: 200) + "\n"
            let visibleLine = "Visible line survives\n"
            let blankLine = "\n"
            var partialBytes = bomBytes
            partialBytes.append(encodeUnits(prefixLine + visibleLine + blankLine))
            partialBytes.append(encodeSingleUnit(0xD83D))
            try partialBytes.write(to: url, options: .atomic)

            let snap1 = try PreviewFileReader.readTail(url, window: 120)
            XCTAssertEqual(snap1.encoding, encoding)
            XCTAssertTrue(snap1.content.contains("Visible line survives"), "\(label): Visible line must not be blanked by trailing high surrogate")
            XCTAssertEqual(snap1.trimmedTrailingBytes, 2, "\(label): Two trailing bytes must remain pending")
            XCTAssertTrue(snap1.hasIncompleteTrailingSequence)

            // Appending the matching low surrogate (0xDE00) completes 😀 and renders cleanly.
            var fullBytes = partialBytes
            fullBytes.append(encodeSingleUnit(0xDE00))
            try fullBytes.write(to: url, options: .atomic)

            let snap2 = try PreviewFileReader.readTail(url, window: 120)
            XCTAssertTrue(snap2.content.contains("\u{1F600}"), "\(label): Completed emoji must render")
            XCTAssertEqual(snap2.trimmedTrailingBytes, 0)
            XCTAssertFalse(snap2.hasIncompleteTrailingSequence)
        }
    }

    // MARK: - Q28-06 (P2): Image read failure on truncated page does not reopen size notice and surfaces image incident

    func testQ28_06_ImageFailureOnTruncatedPageDoesNotReopenDismissedLimitNoticeAndQueuesBehindActiveLimitNotice() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("q28-06.md")
        try "# Truncated Doc\n![missing](missing.png)\n".write(to: docURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedPreviewController()
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in
            DispatchQueue.main.async {
                done(.success(["status": ["status": "completed"]]))
            }
        }
        let truncRev = try makeSparseRevision(name: "q28-06-trunc-rev.md", size: 3 * 1024 * 1024)
        vc.prepareFileReaderWithPolicyForTesting = { _, _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Truncated Doc\n![missing](missing.png)\n",
                isTruncated: true,
                revision: truncRev,
                startByte: 0,
                startLine: 0,
                tailCheckpoint: nil,
                bytesScanned: 0,
                prefixScanBounded: false,
                encoding: .utf8
            )
        }

        let prepExp = expectation(description: "prepare truncated")
        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting && vc.activeImageResourceGenerationForTesting > 0 })

        // Case 1: Image failure arrives WHILE the size notice is still active -> queued behind size notice,
        // and dismissing size notice reveals exactly one image notice with NO repeated size notice.
        let initialLimits = vc.currentLimitNoticesForTesting()
        XCTAssertEqual(initialLimits.count, 1)
        let activeImgGen = vc.activeImageResourceGenerationForTesting
        vc.simulateImageReadFailureForTesting(generation: activeImgGen)
        XCTAssertEqual(vc.currentLimitNoticesForTesting().count, 1)
        XCTAssertEqual(vc.currentAllNoticesForTesting().filter { $0.failureKind == .images }.count, 0)

        // Dismiss the size notice -> deferred image notice appears immediately!
        initialLimits[0].triggerCloseForTesting()
        XCTAssertTrue(waitUntil {
            vc.currentAllNoticesForTesting().filter { $0.failureKind == .images }.count == 1
        })
        XCTAssertEqual(vc.currentLimitNoticesForTesting().count, 0, "Dismissing limit notice must not reopen it")

        // Case 2: Dismiss image notice, simulate another truncated document where size notice is
        // dismissed FIRST, then image failure arrives -> image notice appears directly, NO size notice reopens!
        let docURL2 = isolation.rootDirectory.appendingPathComponent("q28-06-b.md")
        try "# Truncated Doc B\n![missing](missing2.png)\n".write(to: docURL2, atomically: true, encoding: .utf8)
        let prepExp2 = expectation(description: "prepare truncated 2")
        vc.preparePreviewOfFile(at: docURL2) { err in
            XCTAssertNil(err)
            prepExp2.fulfill()
        }
        wait(for: [prepExp2], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting && vc.activeImageResourceGenerationForTesting > 0 })
        let limits2 = vc.currentLimitNoticesForTesting()
        XCTAssertEqual(limits2.count, 1)
        limits2[0].triggerCloseForTesting()
        XCTAssertEqual(vc.currentLimitNoticesForTesting().count, 0)

        vc.simulateImageReadFailureForTesting(generation: vc.activeImageResourceGenerationForTesting)
        XCTAssertEqual(vc.currentLimitNoticesForTesting().count, 0, "Q28-06: Image failure must not reopen dismissed size notice")
        XCTAssertEqual(vc.currentAllNoticesForTesting().filter { $0.failureKind == .images }.count, 1, "Q28-06: Image failure must present native image notice")
    }

    // MARK: - Q28-07 (P2): Late preference refresh after deadline reconciles once on unchanged polls

    func testQ28_07_LatePreferenceRefreshAfterDeadlineReconcilesCopyButtonsAndFontSizeOnceOnPoll() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("q28-07-prefs.plist")
        let initialData = try PropertyListSerialization.data(
            fromPropertyList: ["showCopyButtons": true, "baseFontSize": 16.0],
            format: .xml,
            options: 0
        )
        try initialData.write(to: plistURL, options: .atomic)

        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true, deferInitialDiskLoad: false)
        let vc = makeIsolatedPreviewController(store: store)
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)

        let docURL = isolation.rootDirectory.appendingPathComponent("q28-07.md")
        try "# Prefs Test\n".write(to: docURL, atomically: true, encoding: .utf8)

        var submissions: [String] = []
        vc.asyncScriptRunnerForTesting = { script, done in
            submissions.append(script)
            DispatchQueue.main.async {
                done(.success(["status": ["status": "completed"]]))
            }
        }
        var fontScripts: [String] = []
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("setFontSize") {
                fontScripts.append(script)
                cb(true, nil)
                return
            }
            cb(nil, nil)
        }
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in nil }

        let prepExp = expectation(description: "initial render")
        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { submissions.count == 1 })
        XCTAssertTrue(submissions[0].contains("\"showCopyButtons\":true"))

        // 1) Update showCopyButtons -> false on disk, hold disk read past refreshAsync timeout, then finish it.
        let updatedCopyOff = try PropertyListSerialization.data(
            fromPropertyList: ["showCopyButtons": false, "baseFontSize": 16.0],
            format: .xml,
            options: 0
        )
        try updatedCopyOff.write(to: plistURL, options: .atomic)

        let readerEntered = DispatchSemaphore(value: 0)
        let allowReader = DispatchSemaphore(value: 0)
        store.diskDataReaderForTesting = { url in
            readerEntered.signal()
            _ = allowReader.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        let timeoutExp = expectation(description: "refresh timed out")
        store.refreshAsyncWithRevision(timeout: 0.06) { _, _, _, timedOut in
            XCTAssertTrue(timedOut)
            timeoutExp.fulfill()
        }
        XCTAssertEqual(readerEntered.wait(timeout: .now() + 2.0), .success)
        wait(for: [timeoutExp], timeout: 2.0)

        let revBefore = store.cachedSnapshotWithRevision().revision
        allowReader.signal()
        XCTAssertTrue(waitUntil { store.cachedSnapshotWithRevision().revision > revBefore })
        store.diskDataReaderForTesting = nil

        // Poll unchanged document TWICE -> new showCopyButtons:false reaches page EXACTLY ONCE!
        vc.triggerPollForChangesForTesting()
        XCTAssertTrue(waitUntil { submissions.count == 2 })
        XCTAssertTrue(submissions[1].contains("\"showCopyButtons\":false"))
        vc.triggerPollForChangesForTesting()
        pumpMainRunLoop(until: 0.15)
        XCTAssertEqual(submissions.count, 2, "Second unchanged poll must not re-render again")

        // 2) Repeat with a font-only change (16 -> 22) settled after timeout!
        let updatedFont = try PropertyListSerialization.data(
            fromPropertyList: ["showCopyButtons": false, "baseFontSize": 22.0],
            format: .xml,
            options: 0
        )
        try updatedFont.write(to: plistURL, options: .atomic)
        let readerEntered2 = DispatchSemaphore(value: 0)
        let allowReader2 = DispatchSemaphore(value: 0)
        store.diskDataReaderForTesting = { url in
            readerEntered2.signal()
            _ = allowReader2.wait(timeout: .now() + 5.0)
            return try Data(contentsOf: url)
        }
        let timeoutExp2 = expectation(description: "font refresh timed out")
        store.refreshAsyncWithRevision(timeout: 0.06) { _, _, _, timedOut in
            XCTAssertTrue(timedOut)
            timeoutExp2.fulfill()
        }
        XCTAssertEqual(readerEntered2.wait(timeout: .now() + 2.0), .success)
        wait(for: [timeoutExp2], timeout: 2.0)
        let revBefore2 = store.cachedSnapshotWithRevision().revision
        allowReader2.signal()
        XCTAssertTrue(waitUntil { store.cachedSnapshotWithRevision().revision > revBefore2 })
        store.diskDataReaderForTesting = nil

        vc.triggerPollForChangesForTesting()
        vc.triggerPollForChangesForTesting()
        pumpMainRunLoop(until: 0.15)
        XCTAssertEqual(fontScripts.count, 1, "Q28-07: Font-only late refresh must invoke setFontSize exactly once")
        XCTAssertTrue(fontScripts[0].contains("22"))
        XCTAssertEqual(submissions.count, 2, "Font-only update must not trigger full re-render")
    }

    // MARK: - Q28-08 (P2): Legacy missing-ZIP staged repair refreshes fingerprint, digest, size, and provenance

    func testQ28_08_LegacyMissingZipStagedRepairUpdatesVerificationMetadataAndPassesReloadVerification() throws {
        let root = isolation.rootDirectory.appendingPathComponent("q28-08-attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FeedbackAttachmentJob.directoryOverride = root

        for (label, initialDigest, initialSize) in [
            ("stale-digest", String(repeating: "a", count: 64) as String?, 12 as Int?),
            ("missing-digest", nil as String?, nil as Int?),
        ] {
            let incident = ErrorFeedback.capture(.renderer, stage: "q28-08-\(label)")
            let jobFolder = root.appendingPathComponent(incident.id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: jobFolder, withIntermediateDirectories: true)

            let originalKey = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
            let docText = "# Legacy Doc \(label)\n"
            let legacyJob = FeedbackAttachmentJob(
                incident: incident,
                notes: "legacy notes",
                includeDiagnostics: false,
                document: docText,
                displayName: "legacy.md",
                fingerprint: "legacy-old-fingerprint-\(label)",
                key: originalKey,
                receipt: nil,
                sharePublic: false,
                created: Date(),
                zipSHA256: initialDigest,
                zipSize: initialSize,
                uploadState: .staged,
                revision: 1,
                resourceCount: 0,
                sourceFormat: .markdown,
                windowScope: nil,
                startLineOffset: nil,
                startLineUnknown: nil,
                provenance: nil
            )
            // Persist legacy metadata + document WITHOUT zip.
            try PrivateFileWriter.writeAtomic(Data(docText.utf8), to: legacyJob.documentFile)
            let encoded = try JSONEncoder().encode(legacyJob)
            try PrivateFileWriter.writeAtomic(encoded, to: legacyJob.metadataFile)
            XCTAssertFalse(FileManager.default.fileExists(atPath: legacyJob.zip.path))

            // Rebuild a real candidate ZIP under restored draft provenance (different fingerprint & digest).
            let draft = IncidentDraft(incident)
            draft.includeDocument = true
            draft.includeDiagnostics = false
            draft.shareAttachment = false
            draft.notes = "legacy notes"
            draft.preparedAttachmentJobKey = originalKey
            draft.materialContext = FeedbackMaterialContext(
                document: docText,
                sample: nil,
                originalURL: nil,
                provenance: "restored-feedback-draft",
                displayName: "legacy.md",
                startLineOffset: 0,
                sourceFormat: .markdown,
                windowScope: .full,
                startLineUnknown: false
            )
            let candidateZipURL = isolation.rootDirectory.appendingPathComponent("q28-08-\(label).zip")
            let candidateZipBytes = Data("PK\u{03}\u{04}REBUILT_ZIP_\(label)".utf8)
            try candidateZipBytes.write(to: candidateZipURL)
            let expectedSHA = FeedbackAttachmentClient.digest(candidateZipBytes)
            let updatedFingerprint = FeedbackAttachmentClient.digest(Data("rebuilt-fp-\(label)".utf8))
            draft.attachmentFingerprint = updatedFingerprint

            let repaired = try FeedbackAttachmentJob.prepare(draft, zip: candidateZipURL, expectedZipSHA256: expectedSHA)
            XCTAssertEqual(repaired.key, originalKey, "\(label): Original key must be preserved")
            XCTAssertEqual(repaired.zipSHA256, expectedSHA, "\(label): Repaired metadata must record new ZIP SHA-256")
            XCTAssertEqual(repaired.zipSize, candidateZipBytes.count, "\(label): Repaired metadata must record new ZIP size")
            XCTAssertEqual(repaired.fingerprint, updatedFingerprint, "\(label): Repaired metadata must record updated fingerprint")
            XCTAssertEqual(repaired.provenance, "restored-feedback-draft")

            // Reload from disk and verify readVerifiedZIP() agrees completely.
            let reloaded = try FeedbackAttachmentJob.load(incident.id)
            XCTAssertEqual(reloaded.zipSHA256, expectedSHA)
            XCTAssertEqual(reloaded.zipSize, candidateZipBytes.count)
            XCTAssertEqual(try reloaded.readVerifiedZIP(), candidateZipBytes)
        }
    }

    // MARK: - Q28-09 (P3): Pausing during image analysis restores reading-time collection for retained preview

    func testQ28_09_PausingDuringImageAnalysisRestoresReadingTimeCollectionWithoutExtraView() throws {
        let docURL = isolation.rootDirectory.appendingPathComponent("q28-09.md")
        try "# Usage Doc\n".write(to: docURL, atomically: true, encoding: .utf8)

        let defaults = makeIsolatedDefaults()
        let plistURL = isolation.rootDirectory.appendingPathComponent("q28-09-prefs.plist")
        let store = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true, deferInitialDiskLoad: false)
        let telemetryDir = isolation.rootDirectory.appendingPathComponent("telemetry-q28-09-\(UUID().uuidString)")
        let telemetry = UsageTelemetry(directory: telemetryDir)
        let countersFile = telemetryDir.appendingPathComponent("counters.json")
        // Mark disclosed/enabled so reading ticks record immediately without needing disclosure banner dismissal.
        var initialState = UsageTelemetryState()
        initialState.enabled = true
        initialState.disclosed = true
        try FileManager.default.createDirectory(at: telemetryDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(initialState).write(to: countersFile, options: .atomic)

        func readTotals() -> (views: Int, seconds: Int) {
            var flushed = false
            telemetry.flush { _ in flushed = true }
            _ = self.waitUntil(timeout: 2.0) { flushed }
            guard let data = try? Data(contentsOf: countersFile),
                  let state = try? JSONDecoder().decode(UsageTelemetryState.self, from: data) else { return (0, 0) }
            let buckets = state.buckets.filter { $0.source == "quicklook" }
            return (
                views: buckets.reduce(0) { $0 + $1.documents_viewed },
                seconds: buckets.reduce(0) { $0 + $1.active_seconds }
            )
        }

        let vc = makeIsolatedPreviewController(store: store, defaults: defaults)
        vc.injectUsageTelemetryForTesting(telemetry)
        _ = vc.view
        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        vc.setWebViewLoadedForTesting(true)
        vc.setUsageHostVisibleForTesting(true)

        var submissions = 0
        vc.asyncScriptRunnerForTesting = { _, done in
            submissions += 1
            DispatchQueue.main.async {
                done(.success(["status": ["status": "completed"]]))
            }
        }

        let prepExp = expectation(description: "prepare initial")
        vc.preparePreviewOfFile(at: docURL) { err in
            XCTAssertNil(err)
            prepExp.fulfill()
        }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { submissions == 1 && vc.isUsageReadyForTesting })

        // Enable Follow (first forced tail commits cleanly).
        let hookLock = NSLock()
        var tailCounter = 0
        var read2Entered = false
        let releaseRead2 = DispatchSemaphore(value: 0)
        var analysisEntered = false
        let releaseAnalysis = DispatchSemaphore(value: 0)
        var holdNextAnalysis = false
        vc.beforeImageAnalysisCompleteForTesting = {
            hookLock.lock()
            let shouldHold = holdNextAnalysis
            if shouldHold {
                holdNextAnalysis = false
                analysisEntered = true
            }
            hookLock.unlock()
            if shouldHold {
                _ = releaseAnalysis.wait(timeout: .now() + 5.0)
            }
        }
        let usageTailRev1 = try makeSparseRevision(name: "q28-09-rev1.md", size: 110)
        let usageTailRev2 = try makeSparseRevision(name: "q28-09-rev2.md", size: 120)
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            hookLock.lock()
            tailCounter += 1
            let currentCount = tailCounter
            if currentCount == 2 {
                read2Entered = true
            }
            hookLock.unlock()
            if currentCount == 2 {
                _ = releaseRead2.wait(timeout: .now() + 5.0)
                hookLock.lock()
                holdNextAnalysis = true
                hookLock.unlock()
            }
            return PreviewFileReader.Snapshot(
                content: "# Usage Doc\nLine \(currentCount)\n",
                isTruncated: false,
                revision: currentCount == 1 ? usageTailRev1 : usageTailRev2,
                startByte: 0,
                startLine: 0,
                tailCheckpoint: nil,
                bytesScanned: 0,
                prefixScanBounded: false,
                encoding: .utf8
            )
        }
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil { submissions == 2 && vc.isUsageReadyForTesting })
        let baseTime = Date()
        vc.simulateUsageTickForTesting(seconds: 1, now: baseTime)
        let before = readTotals()

        // Poll #1 starts automatic Follow read #2; while read #2 is blocked on disk, Poll #2 starts and holds its callback.
        var poll2Callback: ((Any?, Error?) -> Void)?
        var pollCalls = 0
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                pollCalls += 1
                if pollCalls == 1 {
                    cb(["active": true, "paused": false, "selected": false, "copying": false], nil)
                } else {
                    poll2Callback = cb
                }
            } else {
                cb(nil, nil)
            }
        }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            hookLock.lock()
            let entered = read2Entered
            hookLock.unlock()
            return entered
        })

        // Start Poll #2 while read #2 is in flight (isRenderBusy is still false!), capturing delayed status reply.
        vc.triggerFollowPollTickForTesting()
        XCTAssertNotNil(poll2Callback)

        // Finish read #2 -> enters image analysis (sets isRenderBusy = true and clears usageReady) and suspends!
        releaseRead2.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            hookLock.lock()
            let entered = analysisEntered
            hookLock.unlock()
            return entered
        })

        // Deliver delayed Poll #2's paused reply AFTER image analysis started, then release image analysis.
        poll2Callback?(["active": true, "paused": true, "selected": false, "copying": false], nil)
        releaseAnalysis.signal()
        pumpMainRunLoop(until: 0.25)

        XCTAssertEqual(submissions, 2, "Q28-09: Paused automatic tail must not commit")
        XCTAssertTrue(vc.isUsageReadyForTesting, "Q28-09: Retained preview must restore usageReady after pause during image analysis")
        vc.simulateUsageTickForTesting(seconds: 1, now: baseTime.addingTimeInterval(5))
        let after = readTotals()
        XCTAssertEqual(after.seconds, before.seconds + 1, "Q28-09: Reading time must continue collecting on retained preview")
        XCTAssertEqual(after.views, before.views, "Q28-09: Retaining page must not record an extra view")
    }

    // MARK: - Q28-10 (P3): Shortcut probe counts single failed AXUIElementGetPid once

    func testQ28_10_ShortcutProbeCountsFailedProcessLookupOnce() {
        var authCalls = 0
        let candidateIdentifier = QuickLookShortcutIdentity.identifier(for: UUID())
        let reportWithFlag = QuickLookShortcutProbeScanner.scan(
            rootID: 1,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            isFocusUnchanged: { true },
            inspectNode: { _ in
                QuickLookShortcutProbeScanner.NodeResult(
                    role: "AXButton",
                    identifier: candidateIdentifier,
                    hasPressAction: true,
                    pid: nil,
                    children: [],
                    axErrorOccurred: true
                )
            },
            authenticatePID: { _ in
                authCalls += 1
                return (true, "com.xykong.Markdown.QuickLook", true)
            }
        )
        XCTAssertEqual(authCalls, 0)
        XCTAssertEqual(reportWithFlag.axErrorCount, 1, "Q28-10: Single failed AXUIElementGetPid must be counted once, not twice")
        XCTAssertEqual(reportWithFlag.status, "inconclusive-scan")
        XCTAssertEqual(reportWithFlag.exitCode, 5)

        // Fallback control: missing PID without adapter axErrorOccurred still counts as 1 error.
        let reportWithoutFlag = QuickLookShortcutProbeScanner.scan(
            rootID: 1,
            finderPID: 100,
            permissionGranted: true,
            isDeadlineExceeded: { false },
            isFocusUnchanged: { true },
            inspectNode: { _ in
                QuickLookShortcutProbeScanner.NodeResult(
                    role: "AXButton",
                    identifier: candidateIdentifier,
                    hasPressAction: true,
                    pid: nil,
                    children: [],
                    axErrorOccurred: false
                )
            },
            authenticatePID: { _ in
                authCalls += 1
                return (true, "com.xykong.Markdown.QuickLook", true)
            }
        )
        XCTAssertEqual(authCalls, 0)
        XCTAssertEqual(reportWithoutFlag.axErrorCount, 1)
        XCTAssertEqual(reportWithoutFlag.status, "inconclusive-scan")
        XCTAssertEqual(reportWithoutFlag.exitCode, 5)
    }
}
